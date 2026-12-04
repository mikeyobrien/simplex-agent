import json
import os
import pathlib
import select
import signal
import subprocess
import tempfile
import time

BINARY = pathlib.Path("zig-out/bin/simplex-agent").resolve()

def send(server, request):
    server.stdin.write(json.dumps(request) + "\n")
    server.stdin.flush()

def reply(server):
    assert select.select([server.stdout], [], [], 4)[0], "no MCP reply"
    return json.loads(server.stdout.readline())

def spawn(root):
    env = dict(os.environ, SIMPLEX_HOME=root)
    return subprocess.Popen([BINARY, "mcp", "serve"], cwd=root, env=env,
                            stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)

def check_until(predicate, message):
    deadline = time.monotonic() + 4
    while time.monotonic() < deadline:
        if predicate():
            return
        time.sleep(.02)
    raise AssertionError(message)

def processes_exited(pids):
    for pid in pids:
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            continue
        info = subprocess.run(["ps", "-o", "state=", "-p", str(pid)], capture_output=True, text=True).stdout.strip()
        if info and not info.startswith("Z"):
            return False
    return True

def check(mode):
    with tempfile.TemporaryDirectory() as root, spawn(root) as server:
        pids = []
        try:
            shell = 'sleep 30 & child=$!; echo "$$ $child" > children; wait "$child"'
            code = 'return bash(' + json.dumps(shell) + ')'
            send(server, {"jsonrpc": "2.0", "id": 1, "method": "tools/call",
                          "params": {"name": "codemode", "arguments": {"code": code}}})
            children = pathlib.Path(root, "children")
            check_until(lambda: children.exists() and len(children.read_text().split()) == 2, "shell did not start")
            pids = [int(pid) for pid in children.read_text().split()]
            if mode == "cancel":
                send(server, {"jsonrpc": "2.0", "method": "notifications/cancelled", "params": {"requestId": 1}})
                send(server, {"jsonrpc": "2.0", "id": 2, "method": "tools/list"})
                assert reply(server)["id"] == 2, "cancelled request sent a reply or blocked the next request"
                assert server.poll() is None, "cancellation shut down the MCP server"
            elif mode == "eof":
                server.stdin.close()
            else:
                server.send_signal(signal.SIGTERM)
            check_until(lambda: processes_exited(pids), f"{mode}: shell or child survived")
            if mode == "cancel":
                server.stdin.close()
            assert server.wait(timeout=4) == 0, f"{mode}: MCP server exited unsuccessfully"
        finally:
            if server.poll() is None:
                server.kill()
            for pid in pids:
                try:
                    os.kill(pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
        with spawn(root) as fresh:
            try:
                send(fresh, {"jsonrpc": "2.0", "id": 3, "method": "tools/list"})
                assert reply(fresh)["id"] == 3, "fresh MCP client could not call tools/list"
                fresh.stdin.close()
                assert fresh.wait(timeout=4) == 0
            finally:
                if fresh.poll() is None:
                    fresh.kill()

for mode in ("cancel", "eof", "term"):
    check(mode)
    print(f"MCP {mode}: passed")
