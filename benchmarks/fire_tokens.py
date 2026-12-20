#!/usr/bin/env python3
"""Compare model-visible arguments + results, not terminal lines or billed tokens."""
import argparse
import json
from pathlib import Path
import shutil
import tempfile

import tiktoken
from fire_graff import ROOT, ScriptedModel, fixtures, shell, trial


def measure(binary, work, env, server, command, encoder):
    [(output, failed, _)] = trial(binary, work, env, server, [shell(command)])
    messages = server.requests[-1]['messages']
    [result] = [m['content'] for m in messages if m['role'] == 'tool']
    [args] = [c['function']['arguments'] for m in messages for c in m.get('tool_calls', [])]
    if failed or result != output or json.loads(args) != {'command': command}:
        raise ValueError('command failed or Graff changed the input/output')
    return output, len(encoder.encode_ordinary(args)) + len(encoder.encode_ordinary(result))


def compare(binary, work, env, server, encoder):
    data = (work / 'cases.jsonl').read_text().splitlines()[:10]
    (work / 'sample.jsonl').write_text('\n'.join(data) + '\n')
    ids = [json.loads(line)['id'] for line in data]
    hits = [line for line in (work / 'all.zig').read_text().splitlines() if 'ctx.agent_cwd' in line]
    files = sorted(str(f.relative_to(work)) for f in (work / 'src').glob('*_tests.zig'))
    cases = [
        ('count hits', 'grep', 'fgrep', '-F ctx.agent_cwd all.zig', '-c -F ctx.agent_cwd all.zig',
         hits, [str(len(hits))]),
        ('ACP tests', 'fd', 'ffd', "-t f -g '*_tests.zig' src", "-t f -g 'acp*_tests.zig' src",
         files, [f for f in files if f.startswith('src/acp')]),
        ('case IDs', 'jq', 'fjq', "-c '.' sample.jsonl", '-r .id sample.jsonl',
         [json.loads(line) for line in data], ids),
    ]
    print('cl100k_base tokens: shell arguments + result content, one call per session')
    print('task         host full  Fire full  host focused  Fire focused')
    for label, host, fire, broad, narrow, full, focused in cases:
        counts = []
        for options, expected in ((broad, full), (narrow, focused)):
            for tool in (host, '"$GRAFF_FIRE_TOOLS"/' + fire):
                out, tokens = measure(binary, work, env, server, f'{tool} {options}', encoder)
                rows = out.splitlines()
                if host == 'fd':
                    rows.sort()
                if host == 'jq' and options == broad:
                    rows = [json.loads(line) for line in rows]
                if not expected or rows != expected:
                    raise ValueError(f'{label}: wrong or truncated result from {tool}')
                counts.append(tokens)
        print(f'{label:12} {counts[0]:9} {counts[1]:10} {counts[2]:13} {counts[3]:13}', flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('kit', type=Path)
    parser.add_argument('--graff', type=Path, default=ROOT / 'zig-out/bin/graff')
    args = parser.parse_args()
    encoder = tiktoken.get_encoding('cl100k_base')
    with tempfile.TemporaryDirectory(prefix='fire-tokens-') as tmp:
        work = Path(tmp)
        fixtures(work)
        tools = work / 'bin'
        tools.mkdir()
        for tool in ('grep', 'fd', 'jq'):
            (tools / tool).symlink_to(Path(shutil.which(tool)).absolute())
        env = dict(HOME=tmp, PATH=f'{tools}:/usr/bin:/bin', LC_ALL='C', NO_COLOR='1',
                   GRAFF_NO_TELEMETRY='1', GRAFF_FLEET='off', GRAFF_NO_SMOLIFY='1',
                   GRAFF_FIRE_TOOLS=str(args.kit.resolve()), LOCALBENCH_API_KEY='local')
        server = ScriptedModel([])
        port = server.start(0)
        try:
            (work / '.graff').mkdir()
            (work / '.graff/.config.router').write_text(json.dumps({
                'id': 'localbench', 'base_url': f'http://127.0.0.1:{port}/v1',
                'env_key': 'LOCALBENCH_API_KEY', 'default_model': 'mock',
            }))
            compare(args.graff.resolve(), work, env, server, encoder)
        finally:
            server.stop()


if __name__ == '__main__':
    main()
