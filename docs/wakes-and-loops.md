# Scheduled wakes, handoffs, and completion gates

**Status:** Shipped — timers/barriers, zero-token watch probes, fresh-context handoffs, deterministic completion gates, recurring wakes (`everyMs` / cron), and OS timers (`simplex-agent wake --due` / `install-timer`).

**Removed in v0.3.0 (BL4):** Ralph hat loops (`loop_presets`, `ralph_import`, `/loop`, `delegate.loop` / `emit`), soak ladders, soft-deadline / idle-policy choreography. Legacy `delegations.jsonl` fields still replay safely in `src/assistant/store.zig`.

## Product rules

- **One durable store, zero invisible ghosts.** Armed work lives in `delegations.jsonl` and the Work rail.
- **Advisory wakes, not silent approval.** Scheduled wakes do not widen authority.
- **Gates/probes stay inside the job `ToolContext`.** No silent host fallback.
- **Schema v2+v3 replay.** Additive evolution; no silent data loss.

## Where behavior is defined

| Concern | Code |
| --- | --- |
| Store / schema / caps | `src/assistant/store.zig`, `src/assistant/wake_types.zig` |
| Scheduler / probes / gates | `src/assistant/runner.zig`, `src/assistant/gates.zig` |
| Isolation / ToolContext | `src/assistant/isolation.zig`, `src/assistant/tool_context.zig` |
| Work rail UX | `src/tui/side_rail.zig`, `src/tui/delegation_ui.zig` |
| OS timers / CLI | `src/assistant/os_timer.zig`, `src/cli.zig`, `src/wake_cli_test.zig` |
| Codemode `delegate.*` | `src/agent/tools.zig`, QuickJS bindings |

Trust and role boundaries: [assistant-and-isolation.md](assistant-and-isolation.md). Daemon/multi-surface: [assistant-daemon.md](assistant-daemon.md).

Do not paste Zig struct dumps into this doc; the modules above are authoritative.
