## Verify

Run `zig build`, `zig build test`, and `zig build lint-check` (includes `agent-text-lint`).

## Testing

- Test observable behavior at the smallest interface that exposes it. Name tests for scenario and caller-visible outcome.
- Prefer fakes; assert agent responses. Name a plausible bug before adding a test.
- No tautological tests.

## Backlog

`TASKS.md` is the ordered milestone backlog (`#` title, `**Done when:**`, items with `**Check:**` / `**Done:**`). Mark `[x]` only after checks pass; record deferred work there, not as source `TODO`s.

## Coding

Reuse existing logic; skip needless tests; keep code readable; avoid useless indirection.
