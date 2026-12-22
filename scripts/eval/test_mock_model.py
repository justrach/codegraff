#!/usr/bin/env python3
"""The offline model must start and answer without DNS services."""
import http.client
import json
import unittest
from unittest.mock import patch

from mock_model import ScriptedModel


class LoopbackFixtureTests(unittest.TestCase):
    def test_start_and_request_without_hostname_resolution(self):
        model = ScriptedModel([{'text': 'fixture ready'}])
        with patch('socket.getfqdn', side_effect=AssertionError('DNS unavailable')):
            port = model.start(0)
            self.addCleanup(model.stop)
            connection = http.client.HTTPConnection('127.0.0.1', port, timeout=2)
            self.addCleanup(connection.close)
            connection.request('POST', '/v1/chat/completions',
                               json.dumps({'messages': [], 'stream': False}),
                               {'Content-Type': 'application/json'})
            response = connection.getresponse()
            self.assertEqual(response.status, 200)
            self.assertEqual(json.loads(response.read())['choices'][0]['message']['content'],
                             'fixture ready')
            self.assertEqual(len(model.requests), 1)

    def test_worker_replies_do_not_depend_on_arrival_order(self):
        script = [{'text': 'root 1'}, {'text': 'root 2'},
                  {'worker': 'write alpha', 'text': 'alpha'}, {'worker': 'write beta', 'text': 'beta'}]
        # The root's own history names the workers' briefs once it launched them.
        root = {'messages': [{'role': 'user', 'content': 'split it'},
                             {'role': 'assistant', 'content': 'write alpha, write beta'}]}
        alpha, beta = ({'messages': [{'role': 'user', 'content': f'write {name}'}]} for name in ('alpha', 'beta'))
        for order in ([root, alpha, beta, root], [beta, root, root, alpha], [alpha, beta, root, root]):
            model = ScriptedModel(script)
            answers = {id(body): [] for body in (root, alpha, beta)}
            for body in order:
                answers[id(body)].append(model.next_reply(body)['text'])
            self.assertEqual([['root 1', 'root 2'], ['alpha'], ['beta']], list(answers.values()))
            self.assertEqual(0, model.fillers)
            # A worker that asks again never takes a reply kept for someone else.
            self.assertEqual('done', model.next_reply(alpha)['text'])
            self.assertEqual(1, model.fillers)


if __name__ == '__main__':
    unittest.main()
