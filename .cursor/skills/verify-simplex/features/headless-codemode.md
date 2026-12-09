# Headless CLI & CodeMode

Headless CLI mode lets a user run a single prompt against a repository without opening the TUI, execute sandboxed QuickJS `codemode` tool calls that mutate workspace files and record session journals, and manage project configuration and hooks from the terminal.

## Sub-features

- `headless-reply` runs a one-shot `-p` prompt and prints the assistant response to stdout.
- `headless-codemode-write` executes a real QuickJS `codemode` tool call that writes a file in the workspace and persists a session journal.
- `config-roundtrip` writes a setting to project `.simplex/config.json` and confirms it via `config show`.
- `hooks-inspect` lists effective hooks and evaluates a synthetic hook event via `hooks test --json`.

## How to get to it (user POV)

- Run `simplex-agent --model <provider/model> -p "<prompt>"` in a repository.
- Run `simplex-agent config set --project <key> <value>` and `simplex-agent config show`.
- Run `simplex-agent hooks list --json` and `simplex-agent hooks test <event> --json`.

## Driving it with control-simplex

Preconditions:

- An isolated run `<id>` is live (`$CTRL doctor --run-id <id>` returns `"ok": true`).
- The seeded workspace `/tmp/simplex-verify-<id>/workspace` does not yet contain `verify-proof.txt`.

- **Plain headless turn.** Send a one-shot prompt. Run `$CTRL cli --run-id <id> --evidence headless-reply -- --model openai/verify-fixture -p "Summarize notes"`. Exit code is `0` and stdout contains `Simplex verify stub reply: Summarize notes`.
- **CodeMode file write.** Prompt a `codemode` tool call. Run `$CTRL cli --run-id <id> --evidence headless-codemode -- --model openai/verify-fixture -p "CODEMODE_WRITE:verify-proof.txt=hello-from-codemode"`. Exit code is `0` and stdout contains `CodeMode completed:` with `verify-proof.txt`.
- **Confirm disk & journal side effects.** Inspect the workspace and session journal. Run `cat /tmp/simplex-verify-<id>/workspace/verify-proof.txt` and `ls /tmp/simplex-verify-<id>/workspace/.simplex/sessions`. `verify-proof.txt` reads `hello-from-codemode` and at least one `.jsonl` session journal file exists.
- **Project config round-trip.** Set and read back a project layout setting. Run `$CTRL cli --run-id <id> --evidence config-set -- config set --project layout calm` followed by `$CTRL cli --run-id <id> --evidence config-show -- config show`. Both exit `0`, `config show` outputs `layout = calm`, and `/tmp/simplex-verify-<id>/workspace/.simplex/config.json` contains `"calm"`.
- **Hooks inspection & synthetic test.** Inspect hooks and run a synthetic `before_bash` event. Run `$CTRL cli --run-id <id> --evidence hooks-list -- hooks list --json` and `$CTRL cli --run-id <id> --evidence hooks-test -- hooks test before_bash --command "echo hi" --json`. Both exit `0` and return structured JSON.

## Gotchas

- `simplex-agent -p` requires a model and provider configuration (`--model`, `SIMPLEX_MODEL`, or `.simplex/config.json`). In isolated runs, `control-simplex cli` supplies `SIMPLEX_BASE_URL` and `SIMPLEX_API_KEY` automatically.
- Do not rely on stdout alone for `headless-codemode-write`: always read back `verify-proof.txt` on disk and check `.simplex/sessions/` to confirm real execution and journaling.
- `config set` without `--project` writes to global `SIMPLEX_HOME/config.json`; pass `--project` when verifying repository-scoped config.
