## Verify

Run `zig build`, `zig build test`, and `zig build lint-check` (includes `agent-text-lint`). Prefer these over restating build steps in chat.

## Testing

- Test observable behavior at the smallest interface that exposes it. Name tests for the scenario and the outcome a caller relies on.
- Prefer fakes for inputs/failures. Assert what the agent does in response. Before adding a test, name a plausible bug that would make the assertion fail.
- Do not write tautological tests (value vs itself, expectation computed with the code under test, or mocks that only echo their setup).

## Backlog

`TASKS.md` is the ordered milestone backlog (`#` title, `**Done when:**`, checklist items with `**Check:**` / `**Done:**`). Read it before milestone work, mark `[x]` only after the stated check passes, and record deferred work there instead of `TODO` comments in source. Structure is enforced by `agent-text-lint`.

## Preview / UX

After `simplex-agent` binary changes, restart the live preview (Rex sibling pane when `$REX_BLOCK` is set; otherwise Omarchy `org.omarchy.simplex-preview`). Exercise user-visible behavior with a real prompt. For UI/UX proposals, show a side-by-side HTML or Markdown preview rather than chat-only.

## Behavior

Bias to action inside authorized scope. Do not stop on routine next steps, plans, or handoffs you can execute. Clarify only for scope changes, hard blockers, user decisions, or irreversible actions. State assumptions when you make them.

## Coding

(a) Reuse existing repo logic when it preserves caller behavior.  
(b) Skip new tests unless requested, required, or needed for a concrete regression.  
(c) Prefer readable names and structure over dense one-liners.  
(d) Avoid unnecessary indirection or helpers that add no branches of meaning.
