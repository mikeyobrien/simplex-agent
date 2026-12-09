# Assistant Daemon, Spaces & `control.sock`

The Assistant daemon owns `scheduler.lock`, `delegations.jsonl`, Spaces, and `control.sock` for a state directory so CLI commands and attached surfaces share one live foreground conversation and delegation queue.

## Sub-features

- `daemon-status` reports live daemon PID, `scheduler_owner: true`, delegation counts, and `web_url` over `control.sock`.
- `daemon-single-owner` rejects a second daemon started against the same `--assistant-dir` with exit code `1` without breaking the running owner.
- `space-crud` creates, lists, shows, and removes named Spaces inside the isolated assistant state dir.
- `delegation-lifecycle` triggers a delegation via `assistant trigger --json`, verifies it in `assistant status --json`, and cancels it via `assistant cancel`.
- `control-sock-sync` opens a `subscribe` NDJSON stream, receives an atomic `snapshot`, syncs `draft_update`, and streams a `submit` foreground turn.

## How to get to it (user POV)

- Start the daemon with `simplex-agent assistant daemon [--assistant-dir <dir>] [--web]`.
- Inspect or control it with `simplex-agent assistant status|trigger|approve|cancel|stop [--assistant-dir <dir>] [--json]`.
- Manage named project directories with `simplex-agent space list|show|new|add|rm [--assistant-dir <dir>]`.
- Attach surfaces over `<assistant_dir>/control.sock` using NDJSON (`subscribe`, `draft_update`, `submit`, `cancel_turn`).

## Driving it with control-simplex

Preconditions:

- An isolated run `<id>` is live (`$CTRL doctor --run-id <id>` returns `"ok": true`).

- **Daemon status check.** Query live status via CLI. Run `$CTRL cli --run-id <id> --evidence daemon-status -- assistant status --assistant-dir /tmp/simplex-verify-<id>/assistant --json`. Exit code is `0` and JSON contains `"ok": true`, `"scheduler_owner": true`, and `"pid"` matching the launched daemon.
- **Single-owner lock enforcement.** Attempt to start a second daemon on the same directory. Run `$CTRL cli --run-id <id> --evidence daemon-lock-conflict -- assistant daemon --assistant-dir /tmp/simplex-verify-<id>/assistant`. Exit code is `1` with a diagnostic referencing `assistant status` / `stop`; `$CTRL doctor --run-id <id>` still reports `"ok": true`.
- **Space management.** Register the seeded workspace as a Space, inspect it, then remove it. Run `$CTRL cli --run-id <id> --evidence space-add -- space add /tmp/simplex-verify-<id>/workspace --slug verify-space --assistant-dir /tmp/simplex-verify-<id>/assistant`, then `$CTRL cli --run-id <id> --evidence space-show -- space show verify-space --json --assistant-dir /tmp/simplex-verify-<id>/assistant`, then `$CTRL cli --run-id <id> --evidence space-rm -- space rm verify-space --assistant-dir /tmp/simplex-verify-<id>/assistant`. `space show` returns the slug and workspace path; `space rm` exits `0`.
- **Multi-surface `control.sock` subscribe, draft sync, and submit.** Subscribe over `control.sock`, update the shared draft, and submit a foreground prompt. Run `$CTRL sock --run-id <id> --evidence sock-subscribe-submit --send '{"op":"draft_update","text":"Shared draft v1","cursor":15,"client_id":"verify-sock"}' --send '{"op":"submit","text":"Check daemon turn","client_id":"verify-sock"}' --subscribe-seconds 1.2`. Captured frames begin with `type: "snapshot"` (`daemon.scheduler_owner == true`), followed by `draft_update` (`"Shared draft v1"`), draft-clear `draft_update`, `entry_append` (user prompt), `turn_state`, and assistant reply `entry_append` containing `Simplex verify stub reply: Check daemon turn`.
- **Trigger and cancel a delegation.** Trigger an advisory readonly job on the seeded workspace and cancel it. Run `$CTRL cli --run-id <id> --evidence trigger-job -- assistant trigger --goal "Inspect notes.txt" --title "Verify trigger" --cwd /tmp/simplex-verify-<id>/workspace --isolation readonly --assistant-dir /tmp/simplex-verify-<id>/assistant --json`. Exit code is `0` and stdout includes the created delegation `id` (e.g. `dlg_1`). Confirm with `assistant status --json` and cancel if still active via `$CTRL cli --run-id <id> --evidence cancel-job -- assistant cancel <dlg_id> --assistant-dir /tmp/simplex-verify-<id>/assistant --json`.

## Gotchas

- Never run `assistant stop` mid-suite if subsequent features still need the daemon; leave daemon shutdown for `control-simplex cleanup` (or verify `stop` as the final step).
- `assistant trigger` requires either `--space <slug>` or `--cwd <existing_dir>` (not both). Passing a non-existent `--cwd` fails flag parsing.
- In `draft_update`, omitting `base_rev` uses last-write-wins; passing a stale `base_rev` below the current `draft.rev` intentionally returns `"accepted": false` with the canonical draft.
