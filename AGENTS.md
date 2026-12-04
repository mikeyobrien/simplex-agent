## Tools

- Use `zig build` to build the agent, `zig build test` to run the tests, and `zig build lint-check` to check formatting and lint. See Live Preview Pane below for Rex commands.

# Testing

- Test observable behavior through the smallest interface that exposes it. Name each test for the scenario and the outcome a caller relies on. A refactor that preserves that behavior should keep the test green.
- Base expected results on the documented behavior. Avoid tautological tests that compare a value with itself, compute the expectation with the production logic under test, or only confirm that a mock returns its configured value.
- Use fakes to control inputs and failures. Assert what the agent does in response. For example, have a scripted model answer with a Markdown Bash example, then verify the terminal displays it verbatim and the command never runs.
- Before adding a test, identify a plausible bug that would make its assertion fail. For crash recovery, interrupt a final append, reopen the log, and verify that previously acknowledged events retain their original offsets and order.

# Live Preview Pane

- After building changes to `simplex-agent`, always launch/restart a live preview instance of `./zig-out/bin/simplex-agent` unconditionally rather than leaving an older binary running:
  - **In Rex (`$REX_BLOCK` set):** replace the right-hand sibling Rex pane beside `$REX_BLOCK` (locate via `rex block ls --json` or `rex session inspect --json`; if none exists, split right with `rex split -b "$REX_BLOCK" --split=right --focus=false`), send `$'\x03'` to exit any previous run, then launch `./zig-out/bin/simplex-agent`.
  - **In Omarchy / Hyprland (`$REX_BLOCK` unset):** close any existing `org.omarchy.simplex-preview` window (`hyprctl clients -j` → `hyprctl dispatch "hl.dsp.window.close({ window = \"address:$addr\" })"`), then launch a fresh window natively via `omarchy launch tui --app-id=org.omarchy.simplex-preview env -C "$PWD" ./zig-out/bin/simplex-agent` (it inherits Omarchy's `+terminal` tag/styling).
- When the change has user-visible TUI or agent behavior, send a prompt into the restarted preview that exercises the new behavior so the user can immediately see it live:
  - **In Rex:** `rex send -b <block_id> ...` and inspect with `rex capture -b <block_id> --trim`.
  - **In Omarchy / Hyprland:** focus with `omarchy hyprland focus app org.omarchy.simplex-preview`, verify `hyprctl activewindow -j` matches `org.omarchy.simplex-preview`, send the prompt with `wtype` + `wtype -k Return`, and verify the session output.

# Task Tracking (TASKS.md)

- Use `TASKS.md` as the single ordered backlog for the current milestone: a `# <milestone>` title, a concise `**Done when:**` outcome statement, and an ordered checklist (`- [ ]` / `- [x]`) where each item states its deliverable and a concrete `**Check:**` or `**Done:**` verification criterion.
- Read `TASKS.md` before starting milestone work and execute items in dependency order unless the user directs otherwise.
- Mark a checklist item `- [x]` only after its stated check passes end-to-end.
- Record newly discovered follow-up or deferred work in `TASKS.md` rather than leaving TODO comments in source files.
