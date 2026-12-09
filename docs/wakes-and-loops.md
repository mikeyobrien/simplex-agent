# Scheduled wakes, handoffs, and completion gates

**Status:** Shipped — timers/barriers, zero-token watch probes, fresh-context handoffs, deterministic completion gates, recurring wakes (`everyMs` / cron), and OS timers (`simplex-agent wake --due` / `install-timer`).

**Removed in v0.3.0 (BL4):** Ralph hat loops (`loop_presets`, `ralph_import`, `/loop`, `delegate.loop` / `emit`), soak ladders, soft-deadline / idle-policy choreography. Legacy `delegations.jsonl` fields still replay safely in `src/assistant/store.zig`.

## Product rules

- **One durable store, zero invisible ghosts.** Armed work lives in `delegations.jsonl` and the Work rail.
- **Advisory wakes, not silent approval.** Scheduled wakes do not widen authority.
- **Gates/probes stay inside the job `ToolContext`.** No silent host fallback.
- **Schema v2–v4 replay.** Stable v0.3.4 cannot read schema 4; check the [offline rollback procedure](assistant-daemon.md#upgrade-and-rollback-across-v034) before stopping the current owner.

- **Explicit one-shot worker handbacks.** `recipient: "main_thread"` requests a report even at the ambient tier; `recipient: "user"` requests Work review without a foreground turn. Implicit or recurring worker schedules keep their normal behavior. An ordinary interrupting handback to main reports even when it carries a packet.
- **Report durability.** The report and its receipt are saved before Work is marked reported. ACP retries only when the prompt was definitely not sent; it does not automatically resend an ambiguous delivery.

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
