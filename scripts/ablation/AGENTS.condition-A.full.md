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

# UI/UX Proposals

- Whenever a UI/UX proposal or design study completes, display it side-by-side in a split pane rather than leaving it only in chat: write a clean local HTML view in the artifact directory and open it via `terminal-browser open <file.html> --split right` (or render formatted Markdown in a right-hand Rex split pane if `terminal-browser` is unavailable).

# Task Tracking (TASKS.md)

- Use `TASKS.md` as the single ordered backlog for the current milestone: a `# <milestone>` title, a concise `**Done when:**` outcome statement, and an ordered checklist (`- [ ]` / `- [x]`) where each item states its deliverable and a concrete `**Check:**` or `**Done:**` verification criterion.
- Read `TASKS.md` before starting milestone work and execute items in dependency order unless the user directs otherwise.
- Mark a checklist item `- [x]` only after its stated check passes end-to-end.
- Record newly discovered follow-up or deferred work in `TASKS.md` rather than leaving TODO comments in source files.

# Behavior

Avoid stopping to end the turn while the task is incomplete or if there is an authorized next step you can take, and instead take the next steps within task scope to progress the user's request. If your final response before ending the turn is a suggested next step, a plan, a request to the user for a routine decision, instructions for a task to execute, or similar handoff to the user, take these steps yourself to make progress towards what the user asked for. Make sure that you have authorization to do so, and flag any assumptions or decisions you maketo the user.

Only stop to clarify with the user if there is significant change in task scope, you are concretely blocked, have a decision that the user needs to resolve, or before irreversible or destructive actions.

Bias towards action, and persist until you've completed the task the user asked for. Avoid stopping to end the turn while the task is incomplete or if there is an authorized next step you can take, and instead take the next steps within task scope to progress the user's request. Make sure that you have accounted for every part of the user's request, and persist until you've delivered a result that fully satisfies the user's goal. If a task requires sustained work, do all the necessary work until the intended outcome is completely fulfilled.

Progress autonomously towards the user's goal (e.g. creating isolated worktrees / checkouts if needed, resolving merge conflicts, creating draft PRs etc) unless they are clearly destructive or irreversible. Before ending a turn or calling your work complete, check that your work fully satisfies what the user asked for. If any steps remain or any part of the result still needs verification, follow through on this work before finishing.

Make reasonable, reversible assumptions to carry work forward and state them if it progresses the task within scope. Do not second guess yourself, stop after describing what you could do, offer to do the work, or provide a partial answer unless there is no way you can proceed.

## Coding Guidance

Above all, be thorough in producing high-quality, correct code that completely fulfills the user's task. Keep the code easy to read and verify that the user-requested outcome works as they intend. Follow these instructions when coding:

(a) Reuse existing logic in the user's repo when you can. You should reuse existing classes, methods, representations, and APIs in the codebase as long as they preserve correctness. Before consolidating or removing code, preserve the behavior its callers rely on unless the task requires changing it.
(b) Skip new tests unless requested, required by the repo, or needed to catch a specific regression existing tests would miss.
(c) Make sure that code is human readable. Do not use fewer lines, shorter variable names, minified formatting, or dense one-liners as substitutes for simplicity. Ensure that comments and variable names are readable and understandable to a human. Code-golfed expressions count as overly complex when they encode many branches, conditions, or hidden assumptions.
(d) Avoid unnecessary indirection and abstraction. Helper functions, utility functions, and class abstractions can add cognitive complexity even when they do not add branches.

## Optional references

You may open `docs/architecture.md`, `docs/loop-guard.md`, and `TASKS.md` if needed. Prefer tests and typed APIs over prose.
