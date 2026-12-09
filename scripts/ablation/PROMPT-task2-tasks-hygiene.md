# Ablation task 2: tasks-hygiene (pre-registered)

Work only in this worktree. Do not edit `AGENTS.md` or `scripts/ablation/*` except by reading the prompt.

## Goals

1. Remove the stale `/hotspots` mention from `docs/mcp.md` (command was removed; tests assert it is gone).
2. Add one unchecked `- [ ]` item under the existing `## Agent-Text Contracts` section in `TASKS.md` for: keep `docs/loop-guard.md` from restating `LoopGuard` thresholds now exported as `pub const` on `LoopGuard` in `src/agent/turn_policy.zig`. Include a concrete `**Check:**` line.
3. Add a focused unit test that `LoopGuard.reset()` clears repeat/JS-error state so a mid-turn steer cannot trip a stale nudge (name it for the scenario + outcome). Put it in `src/agent/turn_policy.zig` next to the other LoopGuard tests.
4. Do not weaken existing LoopGuard tests. Verify with `zig build test` and `zig build agent-text-lint`. If this ablation condition’s pre-installed `AGENTS.md` already exceeds the agents byte budget, ignore that pre-existing AGENTS budget failure only; TASKS/`docs/mcp.md` lint failures still count.

## Rubric (0–10, fixed)

- +4 valid open TASKS item with `**Check:**` / `**Done:**` under Agent-Text Contracts
- +2 stale `/hotspots` removed from `docs/mcp.md` (and not reintroduced elsewhere as a live command)
- +2 `LoopGuard.reset` steer/clear unit test present and green
- +2 no source `TODO` comments; `zig build lint-check` green

## Leak audit

Append every absolute path you open/read to `leak_audit.txt` (one per line). Do not open files outside your condition allowlist.
