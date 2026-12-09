# Interactive TUI & Slash Commands

The interactive TUI gives a user a full-screen terminal chat interface in a single repository or attached to the Assistant daemon, with slash-command autocomplete, live streaming turns, and the `Ctrl+T` Work overlay.

## Sub-features

- `tui-startup` renders the standalone `Simplex` header and composer in a real PTY.
- `tui-slash-commands` executes `/help`, `/status`, and `/layout` and displays their output in the transcript.
- `tui-prompt-turn` submits a user prompt over the PTY and renders the streamed assistant reply.
- `tui-assistant-attach` launches `simplex-agent assistant` attached to the running daemon, renders `Simplex Assistant`, and opens/closes the Work overlay via `Ctrl+T` and `Esc`.
- `tui-clean-quit` exits cleanly with status `0` via `/quit`.

## How to get to it (user POV)

- Run `simplex-agent` in a repository terminal for standalone repository chat.
- Run `simplex-agent assistant` in a terminal to attach a TUI surface to the background Assistant daemon.
- Type `/help`, `/status`, `/layout <mode>`, or `/quit` in the composer and press `Enter`.
- Press `Ctrl+T` inside Assistant mode to open the Work list overlay and `Esc` to close it.

## Driving it with control-simplex

Preconditions:

- An isolated run `<id>` is live (`$CTRL doctor --run-id <id>` returns `"ok": true`).
- The terminal PTY uses `rows=30, cols=100` (defaults in `control-simplex tui`).

- **Standalone TUI startup, slash commands, and clean quit.** Launch standalone chat, run `/help` and `/status`, then `/quit`. Run `$CTRL tui --run-id <id> --evidence tui-standalone --wait-text "Simplex" --send "/help" --send "<ENTER>" --send "<SLEEP:0.4>" --send "/status" --send "<ENTER>" --send "<SLEEP:0.4>" --send "/quit" --send "<ENTER>" -- --model openai/verify-fixture`. Exit code is `0`; the captured transcript contains `Simplex`, slash command help output, model/provider status, and exits without hanging.
- **Standalone live prompt turn.** Send a real message and wait for the streamed reply. Run `$CTRL tui --run-id <id> --evidence tui-turn --wait-text "Simplex" --send "Hello from PTY" --send "<ENTER>" --send "<SLEEP:1.0>" --send "/quit" --send "<ENTER>" -- --model openai/verify-fixture`. Exit code is `0` and the transcript includes `Simplex verify stub reply: Hello from PTY`.
- **Assistant TUI attach and Work overlay.** Attach to the running daemon, open Work with `Ctrl+T`, close it with `Esc`, and detach with `/quit`. Run `$CTRL tui --run-id <id> --evidence tui-assistant --wait-text "Assistant" --send "<CTRL-T>" --send "<SLEEP:0.4>" --send "<ESC>" --send "<SLEEP:0.3>" --send "/quit" --send "<ENTER>" -- assistant --assistant-dir /tmp/simplex-verify-<id>/assistant --model openai/verify-fixture`. Exit code is `0`; the transcript shows the Assistant header and Work overlay (`Now` / `Recent`).
- **Confirm daemon survived detach.** Verify `/quit` detached only the TUI surface and left the daemon alive. Run `$CTRL doctor --run-id <id>`. Doctor still reports `"ok": true` with the same `daemon_pid`.

## Gotchas

- In raw PTY mode, `simplex-agent` treats `\r` (`<ENTER>`) as submit and `\n` (`<LF>`) as a literal newline inside the composer. Always send `<ENTER>`, never `\n`, to submit prompts or slash commands.
- `/quit` in an attached Assistant TUI detaches the surface without stopping the daemon; `/shutdown` stops the daemon itself. Never send `/shutdown` unless testing daemon teardown.
- Narrow PTY widths (`cols < 20`) collapse headers (`Simplex Assistant` shortens to `Assistant`). Keep `cols >= 80` for stable header assertions.
