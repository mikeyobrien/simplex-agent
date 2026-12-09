# Simplex verification map

This directory is the maintained source for verifying the user-facing behavior of `simplex-agent`. Read this index before driving the app, then use the matching feature file as the recipe.

## Baseline preconditions

- Build and launch an isolated run with `.cursor/skills/verify-simplex/scripts/control-simplex launch --run-id <id>`.
- Keep all disposable runtime state under `/tmp/simplex-verify-<id>/` (`SIMPLEX_HOME`, `SIMPLEX_ASSISTANT_DIR`, `HOME`, and seeded git repo `workspace/`).
- Seeded `workspace/` is a clean git repo containing `AGENTS.md`, `README.md`, and `notes.txt` (`Quarterly plan\nDraft budget\n`).
- Set `CTRL=".cursor/skills/verify-simplex/scripts/control-simplex"` for all commands below.
- Run `$CTRL doctor --run-id <id>` and require `"ok": true` before driving features.
- Never drive the user's personal `~/.simplex` or `~/.simplex/assistant` instance.

## Driving conventions

- Start every recipe from a healthy isolated run unless its preconditions say otherwise.
- Prefer stable handles (CLI subcommands and `--json` flags, TUI header/slash command names, NDJSON `op`/`type` fields, HTTP paths, ARIA labels/element IDs in `index.html`) over screen coordinates or timing guesses.
- Treat every command as literal. Keep quoted strings and flags unchanged.
- Send `<ENTER>` (carriage return `\r`), not `\n`, to submit input in raw-mode PTY TUI sessions.
- Keep proof artifacts under `/tmp/simplex-verify-evidence-<id>/`; never delete them during cleanup.

## Proof and skip reporting

- Capture the user action and the resulting state, not only the final screen.
- CLI proof includes the command, stdout, stderr, exit code, and any on-disk side effect (files, config, journal).
- TUI proof includes every step's input token and stripped PTY output frame.
- Daemon / `control.sock` and Web PWA proofs include the request/handshake and all resulting NDJSON or WebSocket frames plus a second read-only view where state mutated.
- Record the feature ID and entry point used with every artifact.
- Report an unreachable path with the attempted command and the unmet precondition.
- Do not report a skipped entry point as verified through a different path.

## Feature entry contract

Each feature file starts with an H1 title and one paragraph describing the user-visible behavior. It then uses exactly four H2 sections in this order:

1. `Sub-features` lists short IDs with one line for each behavior.
2. `How to get to it (user POV)` lists every user entry point.
3. `Driving it with control-simplex` starts with `Preconditions:` and uses labeled bullets that pair each user action with an exact command and observable result.
4. `Gotchas` lists traps that can waste or invalidate a verification run.

Keep implementation details out of the map. Name only user paths, stable handles, required state, commands, and observable proof.

## Features

- [Agent Loop & Turn Policy](./agent-loop.md) covers programmable multi-step tool loops, fragmented/paced SSE with `reasoning_content` and mid-stream cancel, provider error/malformed/retry paths, `LoopGuard`/`--max-steps`/batched-call/`park` nudges, live hooks, and delegation lifecycles.
- [Headless CLI & CodeMode](./headless-codemode.md) covers one-shot `-p` turns, QuickJS `codemode` tool execution with file writes and session journal logging, `config` persistence, and `hooks` inspection/testing.
- [Interactive TUI & Slash Commands](./interactive-tui.md) covers standalone chat and Assistant TUI startup in a real PTY, slash commands (`/help`, `/status`, `/layout`), live turn submission, `Ctrl+T` Work overlay, and clean `/quit`.
- [Assistant Daemon, Spaces & `control.sock`](./assistant-daemon.md) covers single-owner daemon status, Space CRUD, delegation `trigger`/`cancel`, multi-surface `control.sock` `subscribe`/`draft_update`/`submit`, and clean `stop`.
- [Web PWA Bridge, Auth & Live WebSocket](./web-pwa.md) covers `assistant web-url`, token-to-cookie auth (`POST /api/auth`), query-token and CSWSH origin rejection, REST snapshot/models/submit endpoints, `/ws` live frames, real headless-browser PWA verification (`control-simplex web-browser` covering boot hygiene, hash pairing, live streaming/tool folding/cancel, Work dashboard `needs_you` approval, `control.sock` sync, manifest/SW/offline failed-queue, and desktop/mobile screenshots), and the PWA client suite.
- [Stdio MCP Server](./mcp-server.md) covers `simplex-agent mcp serve` JSON-RPC 2.0 `initialize`, `tools/list`, QuickJS `codemode` execution, and `recall_search` over workspace journals.
