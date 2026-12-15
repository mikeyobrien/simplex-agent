---
name: verify-simplex
description: >-
  Verify simplex-agent end-to-end across its CLI, headless CodeMode, interactive
  PTY TUI, Assistant daemon (control.sock), Web PWA HTTP/WebSocket bridge, and
  stdio MCP server using isolated disposable runs and durable proof artifacts.
  Use when proving behavioral changes, reproducing bugs, or validating a PR in
  mikeyobrien/simplex-agent.
---

# Verify Simplex

Drive the real `simplex-agent` binary the way a user does across all five surfaces:

- **Primary surfaces:** CLI & headless CodeMode (`simplex-agent -p`), interactive TUI (`simplex-agent`, `simplex-agent assistant`), Assistant background daemon + `control.sock` NDJSON (`simplex-agent assistant daemon`), and the Web PWA HTTP/WebSocket bridge (`--web`).
- **Secondary surface:** Stdio MCP server (`simplex-agent mcp serve`).

Read [`features/README.md`](features/README.md) before driving a feature. It indexes every mapped journey, its user entry points, and its proof contract.

## Launch

Every verification run builds the binary from the current checkout, seeds a fresh disposable git repository, and boots an isolated Assistant daemon with the Web PWA enabled on ephemeral loopback ports (`127.0.0.1`). Two runs never share state: all mutable files live under `/tmp/simplex-verify-<run_id>/` (`SIMPLEX_HOME`, `SIMPLEX_ASSISTANT_DIR`, `HOME`, and seeded `workspace/`), while proof artifacts live separately under `/tmp/simplex-verify-evidence-<run_id>/`.

```bash
CTRL=".cursor/skills/verify-simplex/scripts/control-simplex"
$CTRL launch --run-id demo
```

What `launch` does before returning exit code `0`:

1. Runs `zig build` (pass `--skip-build` only when reusing a binary you just built) and records `zig-out/bin/simplex-agent --version` and `git rev-parse --short HEAD`.
2. Creates `/tmp/simplex-verify-<run_id>/` (`home/`, `simplex-home/`, `assistant/`, seeded git repo `workspace/` containing `AGENTS.md`, `README.md`, and `notes.txt`).
3. Starts a local programmable OpenAI-compatible fake provider on an ephemeral `127.0.0.1` port (defaulting to a simple fallback reply + `CODEMODE_WRITE:`, or scripted step-by-step via `control-simplex scenario load`, with full request bodies logged; pass `--live-provider` to use your real `OPENAI_API_KEY` / Bedrock / `SIMPLEX_BASE_URL` env vars instead).
4. Starts `simplex-agent assistant daemon --assistant-dir <dir> --model openai/verify-fixture --web --web-bind 127.0.0.1 --web-port <free_port>`, letting the daemon generate an owner-only (`0600`) `<assistant_dir>/web.token`.
5. Waits until **both** readiness gates pass (not just process spawn):
   - `simplex-agent assistant status --assistant-dir <dir> --json` returns `"ok": true` and `"scheduler_owner": true`.
   - `GET http://127.0.0.1:<port>/api/snapshot` with `Authorization: Bearer <token>` returns HTTP `200` with `daemon.pid` matching the spawned PID.

For short-lived CLI or interactive TUI verification, the binary is built once by `launch` and each `control-simplex cli` or `control-simplex tui` invocation runs in its own isolated child process or PTY pointing at the same run's disposable `SIMPLEX_HOME`, `SIMPLEX_ASSISTANT_DIR`, and `workspace/`.

Always tear down with `$CTRL cleanup --run-id <run_id>` (see [Cleanup](#cleanup)). Never drive a user's personal `~/.simplex` or `~/.simplex/assistant` daemon.

## Doctor

Run this read-only check before driving features or whenever anything looks off:

```bash
$CTRL doctor --run-id demo
```

`doctor` exits `0` and prints JSON confirming:

- `zig-out/bin/simplex-agent` exists and matches the launched version.
- `SIMPLEX_HOME` and `SIMPLEX_ASSISTANT_DIR` are isolated under `/tmp/simplex-verify-*`.
- The recorded daemon PID is alive, owns `scheduler.lock`, and answers `control.sock` status.
- The local provider stub PID is alive and answers `GET /health` with `200` (when not using `--live-provider`).
- The Web PWA bridge serves `GET /` (`200` containing `<title>Simplex</title>`), rejects unauthenticated `GET /api/snapshot` (`401`), and answers authenticated `GET /api/snapshot` (`200`) with the expected `daemon.pid`.

If any check fails, stop driving, inspect `/tmp/simplex-verify-<run_id>/logs/daemon.log`, run `cleanup`, and fix the cause before re-launching.

## Drive

Run the repo's fast static/unit gates first when validating code changes:

```bash
zig build lint-check
zig build test
node --test src/assistant/web_assets/app.test.mjs
```

Then drive live user journeys with `control-simplex` (detailed per-feature recipes live under [`features/`](features/README.md)):

- **Agent Loop, Turn Policy & Scripted Scenarios** ([`features/agent-loop.md`](features/agent-loop.md)):
  ```bash
  $CTRL scenario load --run-id demo --clear-requests --steps '[
    {"tool_calls":[{"id":"c1","name":"codemode","arguments":{"code":"return await bash(\"printf step1\");","reasoning":"Run step 1"}}]},
    {"content":"Verified multi-step loop"}
  ]'
  $CTRL cli --run-id demo --evidence agent-loop-demo -- --model openai/verify-fixture -p "Run loop"
  $CTRL scenario requests --run-id demo --evidence agent-loop-reqs
  ```
- **CLI & Headless CodeMode** ([`features/headless-codemode.md`](features/headless-codemode.md)):
  ```bash
  $CTRL cli --run-id demo --evidence headless-codemode -- \
    --model openai/verify-fixture -p "CODEMODE_WRITE:verify-proof.txt=hello-from-codemode"
  ```
- **Interactive TUI in a real PTY** ([`features/interactive-tui.md`](features/interactive-tui.md)):
  ```bash
  $CTRL tui --run-id demo --evidence tui-chat --wait-text "Simplex" \
    --send "/help" --send "<ENTER>" --send "<SLEEP:0.5>" \
    --send "/quit" --send "<ENTER>" -- --model openai/verify-fixture
  ```
- **Assistant Daemon & `control.sock` NDJSON** ([`features/assistant-daemon.md`](features/assistant-daemon.md)):
  ```bash
  $CTRL sock --run-id demo --evidence daemon-sync \
    --send '{"op":"draft_update","text":"Draft synced from control.sock","cursor":30,"client_id":"verify-a"}' \
    --send '{"op":"submit","text":"Ping daemon foreground","client_id":"verify-a"}' \
    --subscribe-seconds 1.2
  ```
- **Web PWA HTTP Auth, CSWSH, `/ws` WebSocket & Headless Browser** ([`features/web-pwa.md`](features/web-pwa.md)):
  ```bash
  $CTRL web get /api/snapshot --run-id demo --auth query --evidence web-query-rejected
  $CTRL web ws-smoke /ws --run-id demo --auth cookie --evidence web-ws-live \
    --send '{"op":"draft_update","text":"Draft from PWA WS","cursor":17,"client_id":"verify-ws"}'
  $CTRL web-browser --run-id demo --evidence web-pwa-browser
  ```
- **Stdio MCP Server** ([`features/mcp-server.md`](features/mcp-server.md)):
  ```bash
  $CTRL mcp --run-id demo --evidence mcp-codemode \
    --request '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}' \
    --request '{"jsonrpc":"2.0","id":2,"method":"tools/list"}' \
    --request '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"codemode","arguments":{"code":"const r = await bash(\"printf mcp-ok\"); return { out: r.stdout, notes: readFile(\"notes.txt\").trim() };"}}}'
  ```

## Evidence

Every `--evidence <name>` flag writes durable JSON + raw text artifacts to:

```text
/tmp/simplex-verify-evidence-<run_id>/<name>.json
/tmp/simplex-verify-evidence-<run_id>/<name>.txt
```

Proof standards:

- Exercise the real user path through `zig-out/bin/simplex-agent`, never internal setters or test-only hooks.
- Capture both the action sent and the observable resulting state (stdout/stderr/exit code, stripped PTY frames, NDJSON/WebSocket event sequences, HTTP status/headers/bodies).
- Verify side effects alongside visible output: files written in `/tmp/simplex-verify-<run_id>/workspace/`, session journals under `.simplex/sessions/`, `delegations.jsonl` / `spaces.json` in `assistant/`, and logged provider requests in `logs/provider-requests.jsonl`.
- Mock only at the external LLM provider boundary (the local OpenAI-compatible HTTP stub on `127.0.0.1`). Use `--live-provider` when proving provider-specific behavior (Bedrock, ChatGPT OAuth, real OpenAI).
- When checking a dry-run flag (such as `assistant gc --dry-run` or `hooks import-claude --dry-run`), observe disk/git state afterward to prove nothing was mutated.

## Cleanup

Always run cleanup at the end of a verification run **and** after any failed iteration:

```bash
$CTRL cleanup --run-id demo
```

What `cleanup` guarantees:

- Stops **only** the `daemon_pid` (gracefully via `simplex-agent assistant stop --assistant-dir <dir>`, falling back to `SIGTERM`/`SIGKILL` strictly on that PID) and `provider_pid` recorded in `/tmp/simplex-verify-<run_id>/state.json`. Never kills by process name (`pkill` / `killall`).
- Deletes `/tmp/simplex-verify-<run_id>/` and clears `/tmp/simplex-verify-current` if it points to `<run_id>`.
- **Never deletes `/tmp/simplex-verify-evidence-<run_id>/`.** The JSON output prints `evidence_preserved: true` and lists every surviving proof artifact path.

## Helpers

| Helper | Path | Purpose |
| --- | --- | --- |
| `control-simplex` | `.cursor/skills/verify-simplex/scripts/control-simplex` | Executable Python 3 (stdlib-only) verification CLI |
| `verify-pwa-browser.mjs` | `.cursor/skills/verify-simplex/scripts/verify-pwa-browser.mjs` | Zero-dependency Node.js (>= 22) headless Chrome/Chromium CDP driver for live PWA DOM, SW, viewport & screenshot proofs (invoked via `control-simplex web-browser`) |

Subcommands:

- `control-simplex launch [--run-id <id>] [--web-port <p>] [--provider-port <p>] [--model <m>] [--skip-build] [--live-provider]`
- `control-simplex doctor [--run-id <id>]`
- `control-simplex scenario (load|reset|status|requests) [--run-id <id>] [--steps <json> | --file <path>] [--append] [--clear-requests] [--evidence <name>]`
- `control-simplex cli [--run-id <id>] [--cwd <dir>] [--evidence <name>] -- <simplex-agent args...>`
- `control-simplex tui [--run-id <id>] [--cwd <dir>] [--rows 30] [--cols 100] [--wait-text <str>] [--send <tok>...] [--evidence <name>] [-- <simplex-agent args...>]`
- `control-simplex sock [--run-id <id>] [--op <json> | --send <json>... --subscribe-seconds <sec>] [--evidence <name>]`
- `control-simplex web (get|post|ws-smoke) <path> [--run-id <id>] [--auth bearer|cookie|none|query] [--origin <url>] [--body <json>] [--send <json>...] [--evidence <name>]`
- `control-simplex web-browser [--run-id <id>] [--suite all|auth,boot,interactive,sync,viewports,pwa] [--browser <path>] [--screenshots-dir <dir>] [--desktop-screenshot <path>] [--mobile-screenshot <path>] [--timeout <sec>] [--evidence <name>]`
- `control-simplex mcp [--run-id <id>] [--cwd <dir>] --request <json>... [--evidence <name>]`
- `control-simplex cleanup [--run-id <id>]`

Run `.cursor/skills/verify-simplex/scripts/control-simplex --help` (or `<subcommand> --help`) for all flags.
