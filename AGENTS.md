## Tools

- Use `zig build` to build the agent, `zig build test` to run the tests, and `zig build lint-check` to check formatting and lint. See Live Preview Pane below for Rex commands.

# Testing

- Test observable behavior through the smallest interface that exposes it. Name each test for the scenario and the outcome a caller relies on. A refactor that preserves that behavior should keep the test green.
- Base expected results on the documented behavior. Avoid tautological tests that compare a value with itself, compute the expectation with the production logic under test, or only confirm that a mock returns its configured value.
- Use fakes to control inputs and failures. Assert what the agent does in response. For example, have a scripted model answer with a Markdown Bash example, then verify the terminal displays it verbatim and the command never runs.
- Before adding a test, identify a plausible bug that would make its assertion fail. For crash recovery, interrupt a final append, reopen the log, and verify that previously acknowledged events retain their original offsets and order.

# Live Preview Pane

- After building changes to `simplex-agent`, always replace the right-hand sibling Rex pane beside `$REX_BLOCK` with a fresh `./zig-out/bin/simplex-agent` instance (locate the sibling pane in the same window via `rex block ls --json` or `rex session inspect --json`; if none exists, split right with `rex split -b "$REX_BLOCK" --split=right --focus=false`).
- Always restart it unconditionally (send `$'\x03'` to exit the previous run, then launch `./zig-out/bin/simplex-agent`, or close and re-split in the same location) rather than leaving an older binary running.
- When the change has user-visible TUI or agent behavior, send a prompt into that restarted pane (`rex send -b <block_id> ...`) that exercises the new behavior and inspect the pane (`rex capture -b <block_id> --trim`) so the user can immediately see what changed working live.

# Task Tracking (TASKS.md)

- Use `TASKS.md` as the single ordered backlog for the current milestone: a `# <milestone>` title, a concise `**Done when:**` outcome statement, and an ordered checklist (`- [ ]` / `- [x]`) where each item states its deliverable and a concrete `**Check:**` or `**Done:**` verification criterion.
- Read `TASKS.md` before starting milestone work and execute items in dependency order unless the user directs otherwise.
- Mark a checklist item `- [x]` only after its stated check passes end-to-end.
- Record newly discovered follow-up or deferred work in `TASKS.md` rather than leaving TODO comments in source files.
