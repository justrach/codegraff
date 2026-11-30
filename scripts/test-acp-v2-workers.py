#!/usr/bin/env python3
"""Offline ACP v2 worker/batch integration through real Graff subprocesses.

Uses the pinned ACP v2 schema/stdio fixture and the loopback scripted provider.
No vendor capability, external inference, marker files, or timing sleeps are
needed. Run: python3 scripts/test-acp-v2-workers.py /path/to/graff
"""
import argparse
import json
import os
import re
import threading
import traceback
from pathlib import Path
from unittest.mock import patch

import acp_v2_fixture as wire
from acp_v2_fixture import Acp, Model, result, sandbox, session_update, updates

TIMEOUT = 30
ROOT_PROMPT = "Delegate the local inspection fixture."
ROOT_REPLY = "The parent finished its independent work."
FINDING = "Alpha found an actionable early observation."
FEEDBACK = "Please include the revised scope in the alpha report."
CHILDREN = {
    "alpha": {"prompt": "Inspect alpha.txt and report the alpha fixture.",
              "contents": "Alpha synthetic file content.\n",
              "progress": "Alpha is inspecting its file.",
              "report": "Alpha completed its inspection."},
    "beta": {"prompt": "Inspect beta.txt and report the beta fixture.",
             "contents": "Beta synthetic file content.\n",
             "progress": "Beta is inspecting its file.",
             "report": "Beta completed its inspection."},
}


def command(binary, root, port, gate):
    argv, env = wire_command(binary, root, port, gate)
    # Inherit the fixture provider's catalogued root model. Do not pin a
    # made-up worker model: it would fail before reaching the mock transport.
    argv += ["--no-subagent-tier", "--no-lean"]
    env["GRAFF_NO_UPDATE_CHECK"] = "1"
    env["GRAFF_SERVER_COMPACT"] = "0"
    return argv, env


wire_command = wire.agent_command


class Workers(Model):
    """Route by the actual task and hold each child at its final response."""

    def __init__(self, detached):
        super().__init__()
        self.detached = detached
        self.labels = tuple(CHILDREN) if detached else ("alpha",)
        self.ready = {label: threading.Event() for label in self.labels}
        self.release = {label: threading.Event() for label in self.labels}
        self.calls_lock = threading.Lock()
        self.child_calls = {label: 0 for label in self.labels}
        self.root_calls = 0
        self.errors = []
        self.routed_models = []

    def next_reply(self, body):
        with self._lock:
            self.requests.append(body)
        if not body.get("tools"):
            return {"text": "Local fixture"}  # Auxiliary title request.
        try:
            users = [m.get("content", "") for m in body["messages"] if m.get("role") == "user"]
            assert users, body
            content = json.dumps(users)
            matching = [label for label in self.labels if CHILDREN[label]["prompt"] in content]
            assert len(matching) <= 1, content
            with self.calls_lock:
                self.routed_models.append(body.get("model"))
                if matching:
                    label = matching[0]
                    self.child_calls[label] += 1
                    step = self.child_calls[label]
                else:
                    label = None
                    self.root_calls += 1
                    step = self.root_calls
            if label is not None:
                data = CHILDREN[label]
                if step == 1:
                    return {"tool": "read_file", "arguments": {"path": label + ".txt"},
                            "text": data["progress"]}
                outputs = [m.get("content") for m in body["messages"] if m.get("role") == "tool"]
                assert data["contents"].strip() in json.dumps(outputs), (label, outputs)
                if self.detached and label == "alpha" and step == 2:
                    names = [t.get("function", t).get("name") for t in body["tools"]]
                    assert "report_finding" in names, names
                    return {"tool": "report_finding", "arguments": {
                        "to": "parent", "kind": "finding", "message": FINDING}}
                if self.detached and label == "alpha" and step == 4:
                    assert FEEDBACK in json.dumps(users[-1]) and "Parent task feedback" in json.dumps(users[-1]), users
                    return {"text": data["report"]}
                assert step == (3 if self.detached and label == "alpha" else 2), (label, step)
                if self.detached and label == "alpha":
                    assert "queued" in str(outputs[-1]).lower(), outputs
                self.ready[label].set()
                if self.detached:
                    assert self.release[label].wait(TIMEOUT), f"{label} was not released"
                return {"text": "Alpha preliminary response." if self.detached and label == "alpha" else data["report"]}
            if step == 1:
                if self.detached:
                    return {"tool": "subagent", "arguments": {
                        "tasks": [{"description": "Inspect " + name, "prompt": CHILDREN[name]["prompt"],
                                   "early_findings": name == "alpha"} for name in self.labels],
                        "isolation": "shared_cwd", "run_in_background": True}}
                return {"tool": "subagent", "arguments": {
                    "description": "Inspect alpha", "prompt": CHILDREN["alpha"]["prompt"],
                    "isolation": "shared_cwd", "run_in_background": False}}
            if self.detached and step == 2:
                for name in self.labels:
                    assert self.ready[name].wait(TIMEOUT), f"{name} never reached its held response"
                receipt = str(next(m.get("content", "") for m in reversed(body["messages"])
                                   if m.get("role") == "tool"))
                # Resolve the actual numeric handle from Graff's launch receipt.
                found = re.findall(r"\[agent (\d+) started: Inspect alpha\]", receipt)
                assert len(found) == 1, receipt
                return {"tool": "agent_message", "arguments": {"id": int(found[0]), "message": FEEDBACK}}
            if self.detached and step == 3:
                output = str(next(m.get("content", "") for m in reversed(body["messages"])
                                  if m.get("role") == "tool"))
                assert "feedback queued" in output.lower() and not output.startswith("[error]"), output
            # ACP may wake the parent after a detached child completes. Those
            # optional follow-up turns must not interfere with the other child.
            return {"text": ROOT_REPLY}
        except Exception:
            with self.calls_lock:
                self.errors.append(traceback.format_exc())
            self.release_all()
            return {"text": "Scripted worker fixture failed."}

    def release_all(self):
        for event in self.release.values():
            event.set()

    def check(self):
        assert not self.errors, "\n".join(self.errors)
        assert self.root_calls >= (3 if self.detached else 2), self.root_calls
        expected = {label: 4 if self.detached and label == "alpha" else 2 for label in self.labels}
        assert self.child_calls == expected, (self.child_calls, expected)
        assert all(isinstance(name, str) and name for name in self.routed_models), self.routed_models
        assert len(set(self.routed_models)) == 1, self.routed_models


def write_files(work, labels):
    for label in labels:
        (work / (label + ".txt")).write_text(CHILDREN[label]["contents"], encoding="utf-8")


def wait_parent(acp, parent, predicate, start=0):
    def match(row):
        update = session_update(row, parent, "state_update")
        return update is not None and predicate(update)
    return next((row for row in acp.seen[start:] if match(row)), None) or acp.until(match, timeout=TIMEOUT)


def background_ids(update):
    background = update.get("background")
    assert isinstance(background, list), update
    ids = [entry["sessionId"] for entry in background if entry.get("type") == "subagent"]
    assert len(ids) == len(set(ids)), update
    return set(ids)


def linked_message(rows, sender, recipient, expected):
    def view(owner):
        matching = [u for u in updates(rows, owner, "session_message")
                    if u.get("senderSessionId") == sender and u.get("recipientSessionId") == recipient
                    and expected in json.dumps(u.get("content"))]
        assert len(matching) == 1, (owner, sender, recipient, matching)
        return matching[0]
    sent, received = view(sender), view(recipient)
    assert sent["messageId"] and received["messageId"] and sent["messageId"] != received["messageId"]
    assert sent.get("recipientMessageId") == received["messageId"], (sent, received)
    assert received.get("senderMessageId") == sent["messageId"], (sent, received)
    assert sent.get("content") == received.get("content"), (sent, received)
    return {sent["messageId"], received["messageId"]}


def associations(rows, parent):
    found = {}
    for index, row in enumerate(rows):
        update = session_update(row, parent, "subagent_update")
        if update is None:
            continue
        for label, data in CHILDREN.items():
            if data["prompt"] in (update.get("description") or ""):
                child = update["sessionId"]
                assert label not in found, (label, update)
                assert child and child != parent, update
                found[label] = (child, index)
    assert set(found) == set(CHILDREN), found
    assert len({item[0] for item in found.values()}) == len(CHILDREN), found
    return found


def assert_announce_order(rows, parent, found):
    for child, announced_at in found.values():
        for index, row in enumerate(rows):
            update = session_update(row)
            if update is None:
                continue
            owner = row["params"]["sessionId"]
            mentions = owner == child or (update.get("sessionUpdate") == "session_message" and
                       child in (update.get("senderSessionId"), update.get("recipientSessionId")))
            mentions |= (owner == parent and update.get("sessionUpdate") == "state_update" and
                         any(item.get("type") == "subagent" and item.get("sessionId") == child
                             for item in (update.get("background") or [])))
            if mentions:
                assert announced_at < index, (child, announced_at, index, row)


def detached_batch(binary):
    model = Workers(detached=True)
    with sandbox(model) as (root, work, _, port):
        write_files(work, model.labels)
        with patch("acp_v2_fixture.agent_command", command), Acp(binary, root, work, port) as acp:
            try:
                # initialize() sends no subagent capability or vendor extension.
                assert acp.initialize(2)["protocolVersion"] == 2
                parent = result(acp.setup())["sessionId"]
                ack = result(acp.response(acp.prompt(parent, ROOT_PROMPT), timeout=TIMEOUT))
                assert ack.get("messageId"), ack
                initial = wait_parent(acp, parent, lambda u: u.get("state") == "idle" and
                                      u.get("stopReason") == "end_turn")
                assert all(event.is_set() for event in model.ready.values()), model.child_calls
                assert not any(event.is_set() for event in model.release.values())
                found = associations(acp.seen, parent)
                children = {label: entry[0] for label, entry in found.items()}
                assert background_ids(initial["params"]["update"]) == set(children.values()), initial
                assert_announce_order(acp.seen, parent, found)
                finding_ids = linked_message(acp.seen, children["alpha"], parent, FINDING)
                # Enqueue is not delivery: feedback must not appear until the
                # held child has resumed and inserted it into its own history.
                assert not any(FEEDBACK in json.dumps(u.get("content")) for u in
                               updates(acp.seen, children["alpha"], "session_message"))
                for label, child in children.items():
                    linked_message(acp.seen, parent, child, CHILDREN[label]["prompt"])
                    child_updates = updates(acp.seen, child)
                    assert any(u.get("state") == "running" for u in child_updates), child_updates
                    assert any(u.get("name") == "read_file" and label + ".txt" in json.dumps(u)
                               for u in child_updates), child_updates
                    assert CHILDREN[label]["progress"] in json.dumps(child_updates), child_updates
                    assert not any(u.get("state") == "idle" for u in child_updates), child_updates

                # The client can start and finish another foreground turn without
                # releasing either worker. Acknowledging the prompt alone is not enough.
                start = len(acp.seen)
                again = result(acp.response(acp.prompt(parent, "Answer an independent follow-up."), timeout=TIMEOUT))
                assert again['messageId'] != ack['messageId']
                wait_parent(acp, parent, lambda u: u.get('stopReason') == 'end_turn', start=start)
                assert ROOT_REPLY in json.dumps(updates(acp.seen[start:], parent, 'agent_message_chunk'))
                assert all(background_ids(u) == set(children.values()) for u in
                           updates(acp.seen[start:], parent, 'state_update'))
                assert not any(event.is_set() for event in model.release.values())
                # Release just alpha; wait for its terminal frame and a parent
                # snapshot still listing beta before releasing beta.
                model.release["alpha"].set()
                split = len(acp.seen)
                remaining = wait_parent(acp, parent, lambda u: "background" in u and
                                        background_ids(u) == {children["beta"]}, start=split)
                assert not model.release["beta"].is_set()
                assert not any(u.get("state") == "idle" for u in
                               updates(acp.seen, children["beta"], "state_update"))
                assert any(u.get("state") == "idle" and u.get("stopReason") == "end_turn" for u in
                           updates(acp.seen, children["alpha"], "state_update")), acp.seen
                assert acp.seen.index(remaining) > next(i for i, row in enumerate(acp.seen)
                    if (u := session_update(row, children["alpha"], "state_update")) is not None
                    and u.get("state") == "idle")

                # Let alpha's notification actually wake the idle root before
                # beta exits. Every frame up to and including that autonomous
                # turn must be valid JSONL, not line-REPL status text.
                wake_start = acp.seen.index(remaining) + 1
                wait_parent(acp, parent, lambda u: u.get("state") == "idle" and
                            u.get("stopReason") == "end_turn", start=wake_start)
                wake_rows = acp.seen[wake_start:]
                assert ROOT_REPLY in json.dumps(updates(wake_rows, parent, "agent_message_chunk"))
                assert any(u.get("severity") == "info" and "continuing" in u.get("title", "")
                           for u in updates(wake_rows, parent, "notice")), wake_rows
                split = len(acp.seen)
                model.release["beta"].set()
                cleared = wait_parent(acp, parent, lambda u: "background" in u and
                                      background_ids(u) == set(), start=split)
                assert acp.seen.index(cleared) > next(i for i, row in enumerate(acp.seen)
                    if (u := session_update(row, children["beta"], "state_update")) is not None
                    and u.get("state") == "idle" and u.get("stopReason") == "end_turn")
                feedback_ids = linked_message(acp.seen, parent, children["alpha"], FEEDBACK)
                assert not finding_ids.intersection(feedback_ids), (finding_ids, feedback_ids)
                ids = finding_ids | feedback_ids
                for label, child in children.items():
                    data = CHILDREN[label]
                    other = CHILDREN["beta" if label == "alpha" else "alpha"]
                    for sender, recipient, text in ((parent, child, data["prompt"]),
                                                    (child, parent, data["report"])):
                        pair = linked_message(acp.seen, sender, recipient, text)
                        assert not ids.intersection(pair), (ids, pair)
                        ids.update(pair)
                    child_text = json.dumps(updates(acp.seen, child))
                    assert data["report"] in child_text and data["progress"] in child_text, child_text
                    assert other["report"] not in child_text and other["progress"] not in child_text, child_text
                    mirror = [u for u in updates(acp.seen, parent, "subagent_update")
                              if u.get("sessionId") == child and (u.get("state") or {}).get("state") == "idle"]
                    assert mirror and mirror[-1]["state"].get("stopReason") == "end_turn", mirror
                assert_announce_order(acp.seen, parent, found)
                # The early note was visible while the child was live; the
                # applied feedback arrived only after the root's idle update.
                finding_at = next(i for i, row in enumerate(acp.seen)
                                  if (u := session_update(row, parent, "session_message")) is not None
                                  and FINDING in json.dumps(u.get("content")))
                feedback_at = next(i for i, row in enumerate(acp.seen)
                                   if (u := session_update(row, children["alpha"], "session_message")) is not None
                                   and FEEDBACK in json.dumps(u.get("content")))
                assert finding_at < acp.seen.index(initial) < feedback_at, (finding_at, feedback_at)
                model.check()
            except Exception as exc:
                raise AssertionError("detached v2 batch failed; fixture errors:\n" + "\n".join(model.errors)) from exc
            finally:
                model.release_all()


def cancel_one_child(binary):
    model = Workers(detached=True)
    with sandbox(model) as (root, work, _, port):
        # Cancelling a held stream may disconnect the local HTTP response.
        model._server.handle_error = lambda *_: None
        write_files(work, model.labels)
        with patch("acp_v2_fixture.agent_command", command), Acp(binary, root, work, port) as acp:
            try:
                acp.initialize(2)
                parent = result(acp.setup())["sessionId"]
                result(acp.response(acp.prompt(parent, ROOT_PROMPT), timeout=TIMEOUT))
                initial = wait_parent(acp, parent, lambda u: u.get("state") == "idle" and
                                      u.get("stopReason") == "end_turn")
                found = associations(acp.seen, parent)
                children = {label: entry[0] for label, entry in found.items()}
                assert background_ids(initial["params"]["update"]) == set(children.values()), initial
                announced = updates(acp.seen, parent, "subagent_update")
                target = next(u for u in announced if u.get("sessionId") == children["alpha"] and
                              CHILDREN["alpha"]["prompt"] in (u.get("description") or ""))
                assert isinstance((target.get("capabilities") or {}).get("cancel"), dict), target
                linked_message(acp.seen, children["alpha"], parent, FINDING)
                assert not any(event.is_set() for event in model.release.values())

                split = len(acp.seen)
                acp.send("session/cancel", {"sessionId": children["alpha"]}, notification=True)
                acp.until(lambda row: (u := session_update(row, children["alpha"], "state_update")) is not None
                          and u.get("state") == "idle" and u.get("stopReason") == "cancelled", timeout=TIMEOUT)
                remaining = wait_parent(acp, parent, lambda u: "background" in u and
                                        background_ids(u) == {children["beta"]}, start=split)
                assert not model.release["alpha"].is_set() and not model.release["beta"].is_set()
                assert not any(u.get("state") == "idle" for u in
                               updates(acp.seen, children["beta"], "state_update")), remaining
                mirrored = [u for u in updates(acp.seen, parent, "subagent_update")
                            if u.get("sessionId") == children["alpha"] and
                            (u.get("state") or {}).get("state") == "idle"]
                assert mirrored and mirrored[-1]["state"].get("stopReason") == "cancelled", mirrored
                # The held reply may now be returned to a disconnected client;
                # it must not revive the cancelled association or reach beta.
                model.release["alpha"].set()
                split = len(acp.seen)
                model.release["beta"].set()
                cleared = wait_parent(acp, parent, lambda u: "background" in u and
                                      background_ids(u) == set(), start=split)
                assert any(u.get("state") == "idle" and u.get("stopReason") == "end_turn" for u in
                           updates(acp.seen, children["beta"], "state_update")), cleared
                linked_message(acp.seen, children["beta"], parent, CHILDREN["beta"]["report"])
                alpha_messages = updates(acp.seen, children["alpha"], "session_message")
                assert not any(FEEDBACK in json.dumps(u.get("content")) or
                               CHILDREN["alpha"]["report"] in json.dumps(u.get("content"))
                               for u in alpha_messages), alpha_messages
                beta_text = json.dumps(updates(acp.seen, children["beta"]))
                assert FINDING not in beta_text and FEEDBACK not in beta_text, beta_text
                assert_announce_order(acp.seen, parent, found)
                assert not model.errors, "\n".join(model.errors)
                assert model.child_calls == {"alpha": 3, "beta": 2}, model.child_calls
            except Exception as exc:
                raise AssertionError("scoped v2 cancellation failed; fixture errors:\n" + "\n".join(model.errors)) from exc
            finally:
                model.release_all()


def v1_worker(binary):
    model = Workers(detached=False)
    with sandbox(model) as (root, work, _, port):
        write_files(work, model.labels)
        with patch("acp_v2_fixture.agent_command", command), Acp(binary, root, work, port, gate=False) as acp:
            try:
                init = acp.initialize(2, expected=1)  # Default gate stays closed.
                assert "agentCapabilities" in init, init
                parent = result(acp.setup())["sessionId"]
                reply = acp.response(acp.prompt(parent, ROOT_PROMPT), timeout=TIMEOUT)
                assert result(reply) == {"stopReason": "end_turn"}, reply
                rows = [row for row in acp.seen if session_update(row) is not None]
                assert rows and all(row["params"]["sessionId"] == parent for row in rows), rows
                kinds = {session_update(row)["sessionUpdate"] for row in rows}
                assert not kinds.intersection({"state_update", "user_message", "user_message_chunk",
                                               "subagent_update", "session_message", "session_message_chunk",
                                               "terminal_update", "terminal_output_chunk", "replay_complete"}), kinds
                chunks = updates(acp.seen, parent, "agent_message_chunk")
                assert chunks and all("messageId" not in u for u in chunks), chunks
                # Default v1 progress stays on the parent tool call.
                assert any("read_file: alpha.txt" in json.dumps(u.get("content")) for u in
                           updates(acp.seen, parent, "tool_call_update")), rows
                model.check()
            except Exception as exc:
                raise AssertionError("v1 worker control failed; fixture errors:\n" + "\n".join(model.errors)) from exc
            finally:
                model.release_all()


def fixture_assertions():
    """Check link and announcement assertions against the frozen wire schema."""
    def row(owner, update):
        event = {"jsonrpc": "2.0", "method": "session/update",
                 "params": {"sessionId": owner, "update": update}}
        wire.SCHEMA.check(event["params"], "UpdateSessionNotification", "synthetic update")
        return event
    parent, alpha, beta = "fixture-parent", "fixture-alpha", "fixture-beta"
    content = [{"type": "text", "text": FINDING}]
    rows = [row(parent, {"sessionUpdate": "subagent_update", "sessionId": child,
                         "description": CHILDREN[label]["prompt"]})
            for label, child in (("alpha", alpha), ("beta", beta))]
    rows += [row(parent, {"sessionUpdate": "state_update", "state": "idle", "background": [
        {"type": "subagent", "sessionId": alpha}, {"type": "subagent", "sessionId": beta}]}),
        row(alpha, {"sessionUpdate": "session_message", "messageId": "sent", "senderSessionId": alpha,
                    "recipientSessionId": parent, "recipientMessageId": "received", "content": content}),
        row(parent, {"sessionUpdate": "session_message", "messageId": "received", "senderSessionId": alpha,
                     "recipientSessionId": parent, "senderMessageId": "sent", "content": content})]
    assert background_ids(rows[2]["params"]["update"]) == {alpha, beta}
    assert_announce_order(rows, parent, associations(rows, parent))
    assert linked_message(rows, alpha, parent, FINDING) == {"sent", "received"}
    rows[-1]["params"]["update"]["senderMessageId"] = "wrong"
    try:
        linked_message(rows, alpha, parent, FINDING)
    except AssertionError:
        pass
    else:
        raise AssertionError("a mismatched linked message ID passed")


def fixture_check():
    """Exercise the gates and route logic without a server or Graff process."""
    fixture_assertions()
    model = Workers(detached=True)
    def body(text, output=None):
        messages = [{"role": "user", "content": text}]
        if output is not None:
            messages.append({"role": "tool", "content": output})
        return {"model": "fixture-route", "tools": [{}], "messages": messages}
    spawn = model.next_reply(body(ROOT_PROMPT))
    assert len(spawn["arguments"]["tasks"]) == 2
    answers = {}
    threads = []
    for label in model.labels:
        data = CHILDREN[label]
        assert model.next_reply(body(data["prompt"]))["arguments"]["path"] == label + ".txt"
        if label == "alpha":
            finding = body(data["prompt"], data["contents"])
            finding["tools"] = [{"function": {"name": "report_finding"}}]
            assert model.next_reply(finding)["arguments"]["message"] == FINDING
        def held(name=label):
            contents = CHILDREN[name]["contents"]
            request = body(CHILDREN[name]["prompt"], contents)
            if name == "alpha":
                request["messages"].append({"role": "tool", "content": "queued for parent"})
            answers[name] = model.next_reply(request)
            if name == "alpha":
                request["messages"].append({"role": "user", "content": "[Parent task feedback]\n" + FEEDBACK})
                answers["alpha_final"] = model.next_reply(request)
        thread = threading.Thread(target=held, daemon=True)
        thread.start()
        threads.append(thread)
    try:
        assert all(event.wait(TIMEOUT) for event in model.ready.values())
        receipt = "[agent 11 started: Inspect alpha] [agent 12 started: Inspect beta]"
        feedback = model.next_reply(body(ROOT_PROMPT, receipt))
        assert feedback["arguments"] == {"id": 11, "message": FEEDBACK}, feedback
        assert model.next_reply(body(ROOT_PROMPT, "feedback queued"))["text"] == ROOT_REPLY
        model.release["alpha"].set()
        threads[0].join(TIMEOUT)
        assert not threads[0].is_alive() and threads[1].is_alive(), answers
        assert answers["alpha_final"]["text"] == CHILDREN["alpha"]["report"]
        model.release["beta"].set()
        threads[1].join(TIMEOUT)
        assert not threads[1].is_alive() and answers["beta"]["text"] == CHILDREN["beta"]["report"]
        model.check()
    finally:
        model.release_all()
        for thread in threads:
            thread.join(TIMEOUT)
    print("PASS fixture: schema, linked IDs, announcement order, routing and release gates")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("binary", nargs="?", default="zig-out/bin/graff")
    parser.add_argument("--case", choices=("detached_batch", "cancel_one_child", "v1_worker"), action="append")
    parser.add_argument("--fixture-check", action="store_true")
    args = parser.parse_args()
    if args.fixture_check:
        fixture_check()
        return 0
    if os.name != "posix":
        print("ACP v2 worker integration: POSIX only")
        return 0
    binary = Path(args.binary).resolve(strict=True)
    cases = {"detached_batch": detached_batch, "cancel_one_child": cancel_one_child, "v1_worker": v1_worker}
    failures = 0
    for name in args.case or cases:
        try:
            cases[name](binary)
        except Exception:
            failures += 1
            print("FAIL " + name, flush=True)
            traceback.print_exc()
        else:
            print("PASS " + name, flush=True)
    return int(bool(failures))


if __name__ == "__main__":
    raise SystemExit(main())
