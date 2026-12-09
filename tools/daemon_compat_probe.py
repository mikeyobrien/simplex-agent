#!/usr/bin/env python3
"""Exercise the published Stable and fixed Candidate with disposable daemon state."""

import argparse
import contextlib
import fcntl
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import threading
import time
import urllib.request
import zlib


def frame(**row):
    data = json.dumps(row, separators=(",", ":")).encode()
    return b'{"crc32":"%08x",' % zlib.crc32(data) + data[1:] + bytes([10])


def job(num, title, **fields):
    return dict(schema=3, id=f"dlg_{num}", numeric_id=num, title=title,
                goal="Synthetic fixture", recipient_kind="main_thread", location="local",
                target=None, boundary={"kind": "readonly", "profile": None}, **fields)


def wake(num, title, due, every=None, missed="ask"):
    return frame(**job(num, title, record="wake_scheduled", created_at_ms=due-100_000,
                       workflow={"wake": {"target": "worker", "missed_policy": missed,
                                          "trigger": {"run_after_ms": due, "every_ms": every}}}))


class Fixture:
    def __init__(self, root):
        self.root = root
        self.state = root / "state"
        self.state.mkdir()
        self.sock = self.state / "control.sock"
        self.journal = self.state / "delegations.jsonl"
        self.log = root / "daemon.log"
        self.processes = []
        self.env = {"HOME": str(root / "home"), "PATH": os.defpath,
                    "SIMPLEX_BASE_URL": "http://127.0.0.1:1/v1",
                    "SIMPLEX_WEB_TOKEN": "disposable-token"}

    def args(self, binary, action, *args):
        return [binary, "assistant", action, "--assistant-dir", self.state, *args]

    def start(self, binary, *args):
        with self.log.open("ab") as output:
            proc = subprocess.Popen(self.args(binary, "daemon", *args), cwd=self.root,
                                    env=self.env, stdin=subprocess.DEVNULL,
                                    stdout=output, stderr=output)
        self.processes.append(proc)
        return proc

    def request(self, op, *, socket_path=None, **fields):
        with socket.socket(socket.AF_UNIX) as client:
            client.settimeout(3)
            client.connect(str(socket_path or self.sock))
            client.sendall(json.dumps({"op": op, **fields}).encode() + bytes([10]))
            with client.makefile("rb") as wire:
                return json.loads(wire.readline())

    def ready(self, proc):
        deadline = time.monotonic() + 8
        while time.monotonic() < deadline and proc.poll() is None:
            try:
                status = self.request("status")
            except (ConnectionError, FileNotFoundError):
                time.sleep(.025)
                continue
            assert status["ok"] and status["scheduler_owner"], status
            assert status.get("pid", proc.pid) == proc.pid, status
            return status
        raise AssertionError(self.log.read_text())

    def lock_held(self):
        with (self.state / "scheduler.lock").open("rb") as lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                return True
        return False

    def stop(self, proc=None):
        assert self.request("shutdown")["ok"]
        if proc is not None:
            assert proc.wait(timeout=8) == 0, self.log.read_text()
        deadline = time.monotonic() + 8
        while time.monotonic() < deadline:
            if not self.sock.exists() and not self.lock_held():
                return
            time.sleep(.025)
        raise AssertionError("socket or scheduler lock was not released")

    def upgrade(self, cli, target, *flags):
        result = subprocess.run(self.args(cli, "upgrade", "--bin", target, "--json", *flags),
                                cwd=self.root, env=self.env, capture_output=True, timeout=22)
        return result.returncode, json.loads(result.stdout)

    def assert_refused(self, proc, cli, target, code):
        before = self.request("status")
        inode = self.sock.stat().st_ino
        original = self.journal.read_bytes()
        rc, reply = self.upgrade(cli, target, "--wait-idle-ms", "0", "--force")
        assert rc == 1 and reply["error"] == code, reply
        assert proc.poll() is None and self.sock.stat().st_ino == inode and self.lock_held()
        assert self.request("status") == before and not before.get("upgrading")
        assert self.journal.read_bytes() == original

    def close(self):
        if self.sock.exists():
            with contextlib.suppress(OSError, AssertionError):
                self.stop()
        for proc in self.processes:
            if proc.poll() is None:
                proc.kill()
                proc.wait(timeout=5)


def check_work(status, num, title, state):
    entry = next(row for row in status["jobs"] if row["id"] == f"dlg_{num}")
    assert entry["title"] == title and entry.get("own_state", entry["state"]) == state, entry


def check_web(url):
    request = urllib.request.Request(url + "/api/status",
                                     headers={"Authorization": "Bearer disposable-token"})
    with urllib.request.urlopen(request, timeout=4) as response:
        assert response.status == 200 and isinstance(json.load(response), dict)


def roundtrip(f, stable, candidate):
    due = time.time_ns() // 1_000_000 + 3_600_000
    f.journal.write_bytes(wake(1, "Stable wake", due))
    flags = ("--max-workers", "1", "--model", "openai/compat-fixture",
             "--effort", "low", "--region", "us-east-1")
    old = f.start(stable, *flags)
    status = f.ready(old)
    assert "pid" not in status and "epoch" not in status
    check_work(status, 1, "Stable wake", "scheduled")
    f.assert_refused(old, candidate, candidate, "offline_required")
    assert f.request("upgrade_v1")["error"] == "unsupported_op"
    f.stop(old)

    snapshot = f.journal.read_bytes()
    new = f.start(candidate, *flags, "--web", "--web-bind", "127.0.0.1",
                  "--web-port", "0", "--web-tailscale-auth")
    status = f.ready(new)
    check_work(status, 1, "Stable wake", "scheduled")
    url = status["web_url"]
    check_web(url)
    added = f.request("wake_control", id="dlg_1", action="snooze", snooze_ms=3_000_000)
    assert added["ok"], added
    snooze = json.loads(f.journal.read_bytes().splitlines()[-1])
    assert snooze["record"] == "wake_snoozed" and snooze["schema"] == 3, snooze
    f.assert_refused(new, candidate, stable, "offline_required")
    f.assert_refused(new, candidate, candidate, "offline_required")
    for op in ("upgrade_v1", "upgrade", "restart", "reload"):
        assert f.request(op, bin=str(stable), force=True)["error"] == "offline_required"
    assert f.request("status")["pid"] == new.pid and f.lock_held()
    check_web(url)
    assert f.journal.read_bytes().startswith(snapshot)
    f.stop(new)

    preserved = f.journal.read_bytes()
    rollback = f.start(stable, *flags)
    status = f.ready(rollback)
    check_work(status, 1, "Stable wake", "scheduled")
    assert status["jobs"][0]["rev"] == 1, status
    assert f.lock_held() and f.journal.read_bytes() == preserved
    f.stop(rollback)
    print("PASS live refusal, offline stable bootstrap with web, and offline Stable replay of candidate-written Work")


def old_client(f, original, candidate):
    due = time.time_ns() // 1_000_000 + 3_600_000
    f.journal.write_bytes(wake(1, "Legacy client fixture", due))
    proc = f.start(candidate, "--max-workers", "1")
    check_work(f.ready(proc), 1, "Legacy client fixture", "scheduled")
    f.assert_refused(proc, original, candidate, "offline_required")
    for alias in ("restart", "reload"):
        reply = f.request(alias, bin=str(candidate))
        assert not reply["ok"] and reply["error"] == "offline_required", reply
    f.stop(proc)
    print("PASS fixed owner explicitly refuses the original candidate CLI")


def recurring(f, stable, candidate, original):
    now = time.time_ns() // 1_000_000
    fixture = (wake(1, "Missed", now-90_000, 600_000, "drop")
               + wake(2, "Overlap", now-1_000, 600_000, "fire_once")
               + frame(**job(3, "Pending child", record="job_created", parent_id="dlg_2",
                             lineage_root_id="dlg_3", chain_depth=1))
               + frame(schema=3, record="job_state", id="dlg_3", state="needs_you",
                       rev=0, authorized=True, blocker_text="Fixture decision"))
    f.journal.write_bytes(fixture)
    proc = f.start(original or candidate, "--max-workers", "1")
    f.ready(proc)
    deadline = time.monotonic() + 5
    while time.monotonic() < deadline:
        if b'"skip_missed"' in f.journal.read_bytes() and b'"skip_overlap"' in f.journal.read_bytes():
            break
        time.sleep(.025)
    else:
        raise AssertionError((f.log.read_text(), f.journal.read_bytes()))
    records = [row for row in map(json.loads, f.journal.read_bytes().splitlines())
               if row["record"] == "wake_disposition"]
    schema = 3 if original else 4
    assert {(r["schema"], r["payload"]["action"]) for r in records} == {
        (schema, "skip_missed"), (schema, "skip_overlap")}, records
    if original:
        f.assert_refused(proc, candidate, candidate, "offline_required")
    else:
        f.assert_refused(proc, candidate, stable, "offline_required")
    snapshot = f.journal.read_bytes()
    assert snapshot.startswith(fixture)
    with tempfile.TemporaryDirectory(prefix="sx-copy-") as scratch:
        copied = Fixture(Path(scratch).resolve())
        copied.journal.write_bytes(snapshot)
        reject = copied.start(stable, "--max-workers", "1")
        try:
            assert reject.wait(timeout=8) != 0
            assert not copied.sock.exists() and copied.journal.read_bytes() == snapshot
        finally:
            copied.close()
    assert proc.poll() is None and f.lock_held() and f.journal.read_bytes() == snapshot
    check_work(f.request("status"), 1, "Missed", "scheduled")
    f.stop(proc)
    retained = f.journal.read_bytes()
    assert retained.startswith(snapshot)
    recover = f.start(candidate, "--max-workers", "1")
    status = f.ready(recover)
    check_work(status, 1, "Missed", "scheduled")
    check_work(status, 2, "Overlap", "scheduled")
    parent = next(row for row in status["jobs"] if row["id"] == "dlg_2")
    assert parent["children_total"] == parent["children_needs_you"] == 1, parent
    assert f.lock_held()
    f.stop(recover)
    recovered_bytes = f.journal.read_bytes()
    assert recovered_bytes.startswith(retained)
    appended = [json.loads(line)["record"] for line in recovered_bytes[len(retained):].splitlines()]
    assert appended == (["extended_work", "shutdown_clean"] if original else ["shutdown_clean"]), appended
    print(f"PASS schema-{schema} missed/overlap refused by Stable; all Work preserved and replayed")


def legacy_future(f, stable, candidate):
    due = time.time_ns() // 1_000_000 + 3_600_000
    original = wake(1, "Legacy recurring without skips", due, 600_000)
    f.journal.write_bytes(original)
    proc = f.start(candidate, "--max-workers", "1")
    check_work(f.ready(proc), 1, "Legacy recurring without skips", "scheduled")
    adopted = f.journal.read_bytes()
    assert adopted.startswith(original) and b'"record":"extended_work"' in adopted
    f.stop(proc)
    retained = f.journal.read_bytes()
    reject = f.start(stable, "--max-workers", "1")
    assert reject.wait(timeout=8) != 0
    assert not f.sock.exists() and f.journal.read_bytes() == retained
    print("PASS legacy schema-3 recurring schedule fenced before its first tick")


def wait_for(predicate):
    deadline = time.monotonic() + 8
    while time.monotonic() < deadline:
        if result := predicate():
            return result
        time.sleep(.025)
    raise AssertionError("fixture operation timed out")


def records(f):
    data = f.journal.read_bytes() if f.journal.exists() else b""
    return [json.loads(line) for line in data.splitlines(keepends=True) if line.endswith(b"\n")]


def stable_preflight_refuses(f, owner, cli, stable, expected=b"UnsupportedDelegationSchema"):
    # Stable runs only against a byte-for-byte copy of synthetic Work. In particular,
    # an unsuccessful preflight is never followed by shutdown of the healthy owner.
    status = f.request("status")
    inode = f.sock.stat().st_ino
    snapshot = f.journal.read_bytes()
    with tempfile.TemporaryDirectory(prefix="sx-copy-") as scratch:
        copied = Fixture(Path(scratch).resolve())
        copied.journal.write_bytes(snapshot)
        try:
            reject = copied.start(stable, "--max-workers", "1")
            assert reject.wait(timeout=8) != 0 and expected in copied.log.read_bytes(), copied.log.read_text()
            assert not copied.sock.exists() and not copied.lock_held()
            assert copied.journal.read_bytes() == snapshot
        finally:
            copied.close()
    assert owner.poll() is None and f.sock.stat().st_ino == inode and f.lock_held()
    assert f.request("status") == status and f.journal.read_bytes() == snapshot
    f.assert_refused(owner, cli, stable, "offline_required")
    return snapshot


@contextlib.contextmanager
def scheduling_provider(f):
    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *_args):
            pass

        def do_POST(self):
            assert self.path == "/v1/chat/completions"
            request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            last = request["messages"][-1]
            if last["role"] == "user" and last["content"] == "Schedule fixture":
                code = ('return delegate.wake({title: "Directed worker wake", goal: "Fixture",'
                        ' inMs: 3600000, target: "worker", recipient: "main_thread",'
                        ' isolation: "readonly"});')
                delta = {"tool_calls": [{"index": 0, "id": "fixture", "type": "function",
                                        "function": {"name": "codemode",
                                                     "arguments": json.dumps({"code": code})}}]}
                reason = "tool_calls"
            elif last["role"] == "tool" and "[[delegation:dlg_1]]" in last["content"]:
                delta, reason = {"content": "Fixture report [[delegation:dlg_1]]."}, "stop"
            else:
                delta, reason = {"content": "Fixture reply."}, "stop"
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.end_headers()
            for fields, finish in ((delta, None), ({}, reason)):
                row = {"id": "fixture", "model": "compat-fixture",
                       "choices": [{"index": 0, "delta": fields, "finish_reason": finish}]}
                self.wfile.write(b"data: " + json.dumps(row).encode() + b"\n\n")
            self.wfile.write(b"data: [DONE]\n\n")

    with ThreadingHTTPServer(("127.0.0.1", 0), Handler) as server:
        f.env.update(SIMPLEX_BASE_URL=f"http://127.0.0.1:{server.server_port}/v1",
                     SIMPLEX_API_KEY="fixture-only")
        thread = threading.Thread(target=server.serve_forever)
        thread.start()
        try:
            yield
        finally:
            server.shutdown()
            thread.join()


def directed_worker(f, stable, candidate, legacy=None):
    flags = ("--max-workers", "1", "--model", "openai/compat-fixture")
    with scheduling_provider(f):
        owner = f.start(legacy or candidate, *flags)
        f.ready(owner)
        assert f.request("submit", text="Schedule fixture")["ok"]
        row = wait_for(lambda: next((r for r in records(f) if r["record"] == "wake_scheduled"), None))
        assert row["schema"] == (3 if legacy else 4), row
        assert row["workflow"]["report_to_main"] and row["recipient_kind"] == "main_thread", row
        check_work(f.request("status"), 1, "Directed worker wake", "scheduled")
        if not legacy:
            stable_preflight_refuses(f, owner, candidate, stable)
            print("PASS new directed worker wake fenced before its first tick")
            return
        f.stop(owner)

        saved = f.journal.read_bytes()
        adopted = f.start(candidate, *flags)
        check_work(f.ready(adopted), 1, "Directed worker wake", "scheduled")
        assert f.journal.read_bytes() == saved + frame(schema=4, record="extended_work")
        stable_preflight_refuses(f, adopted, candidate, stable)
        assert f.request("wake_control", id="dlg_1", action="run_now")["ok"]
        wait_for(lambda: any(r["record"] == "work_disposition" and r["kind"] == "reported"
                             for r in records(f)))
        f.stop(adopted)
        assert f.journal.read_bytes().startswith(saved)
        dispositions = [r for r in records(f) if r["record"] == "work_disposition"]
        assert [(r["id"], r["kind"], r["state"]) for r in dispositions] == [("dlg_1", "reported", "handled")], dispositions
    print("PASS earlier schema-3 directed worker wake adopted intact, fenced, and reported on completion")


ACP_FIXTURE = '''
import json, pathlib, sys
for line in sys.stdin:
    request = json.loads(line)
    method = request["method"]
    if method == "initialize":
        result = {"protocolVersion": 1}
    elif method in ("session/new", "session/set_config_option"):
        result = {"sessionId": "compat", "configOptions": [
            {"id": "model", "currentValue": "compat-fixture", "options": [{"value": "compat-fixture"}]}
        ]}
    elif method == "session/prompt":
        prompt = request["params"]["prompt"][0]["text"]
        assert "[[delegation:dlg_1]]" in prompt, prompt
        with pathlib.Path("prompts.jsonl").open("a") as log:
            print(json.dumps(prompt), file=log)
        # The prompt arrived, but no report was committed. Never retry it on replay.
        sys.exit(0)
    else:
        raise AssertionError(method)
    print(json.dumps({"jsonrpc": "2.0", "id": request["id"], "result": result}), flush=True)
'''


def acp_prompt_fence(f, stable, candidate, legacy=None):
    stamp = time.time_ns() // 1_000_000
    f.journal.write_bytes(frame(**job(1, "Ordinary ACP handback", record="job_created"))
                          + frame(schema=3, record="job_state", id="dlg_1", state="running",
                                  rev=0, authorized=True)
                          + frame(schema=3, record="job_result", id="dlg_1", timestamp_ms=stamp,
                                  result={"rev": 0, "generation": 0, "summary": "Fixture", "evidence": []}))
    agy = f.root / "fake-agy"
    agy.write_text(f"#!{sys.executable}\n" + ACP_FIXTURE)
    agy.chmod(0o700)
    f.env["SIMPLEX_AGY_BIN"] = str(agy)
    flags = ("--max-workers", "1", "--model", "agy/compat-fixture")
    owner = f.start(legacy or candidate, *flags)
    f.ready(owner)
    path = f.root / "prompts.jsonl"
    wait_for(lambda: path.exists() and path.stat().st_size > 0)
    check_work(f.request("status"), 1, "Ordinary ACP handback", "ready")
    prompts = path.read_bytes()
    assert len(prompts.splitlines()) == 1
    fences = [r for r in records(f) if r["record"] == "acp_handback_prompt_fence"]
    assert len(fences) == 1 and fences[0]["schema"] == (3 if legacy else 4) and fences[0]["fenced"], fences
    if not legacy:
        stable_preflight_refuses(f, owner, candidate, stable)
    f.stop(owner)

    saved = f.journal.read_bytes()
    recovered = f.start(candidate, *flags)
    check_work(f.ready(recovered), 1, "Ordinary ACP handback", "ready")
    expected = frame(schema=4, record="extended_work") if legacy else b""
    assert f.journal.read_bytes() == saved + expected
    stable_preflight_refuses(f, recovered, candidate, stable, b"CorruptDelegationStore" if legacy else b"UnsupportedDelegationSchema")
    f.stop(recovered)
    assert path.read_bytes() == prompts
    assert not [r for r in records(f) if r["record"] == "work_disposition"]
    print(f"PASS schema-{3 if legacy else 4} ACP fence preserved; no duplicate prompt or report after recovery")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("stable", type=Path)
    parser.add_argument("candidate", type=Path)
    parser.add_argument("--original-candidate", type=Path)
    parser.add_argument("--unfenced-integration", type=Path, help="d96787e binary for legacy handback writers")
    args = parser.parse_args()
    stable = args.stable.resolve(strict=True)
    candidate = args.candidate.resolve(strict=True)
    cases = [(roundtrip, (stable, candidate)), (recurring, (stable, candidate, None)),
             (legacy_future, (stable, candidate)), (directed_worker, (stable, candidate)),
             (acp_prompt_fence, (stable, candidate))]
    if args.original_candidate:
        original = args.original_candidate.resolve(strict=True)
        cases.extend([(recurring, (stable, candidate, original)), (old_client, (original, candidate))])
    if args.unfenced_integration:
        legacy = args.unfenced_integration.resolve(strict=True)
        cases.extend((test, (stable, candidate, legacy)) for test in (directed_worker, acp_prompt_fence))
    for test, binaries in cases:
        with tempfile.TemporaryDirectory(prefix="sx-compat-") as scratch:
            fixture = Fixture(Path(scratch).resolve())
            try:
                test(fixture, *binaries)
            finally:
                fixture.close()


if __name__ == "__main__":
    main()
