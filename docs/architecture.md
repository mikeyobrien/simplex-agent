# simplex architecture

Simplex is one Zig process: TUI, agent loop, embedded QuickJS `codemode`, lazy MCP, Assistant orchestration, and an append-only CRC32 JSONL journal. Models drive the loop through structured tools only (`codemode`, `park`); assistant prose never executes. See [VISION.md](../VISION.md).

## Invariants (enforced in code/tests)

These are load-bearing product rules. Prefer the cited modules/tests over prose:

- **Structured tools only.** Prose and fenced examples do not run. (`src/agent/turn_worker.zig`, `src/agent/tools.zig`)
- **Acknowledged appends are durable; recovery preserves offsets.** Interrupted final lines truncate; corrupt middle records error. (`src/journal/event_log.zig`, `src/journal/record_codec.zig`)
- **Calls bracket results; large/binary output spills to `.simplex/blobs/<sha256>`.** Unresolved calls surface without auto-retry. (`src/agent/bash.zig`, journal recovery tests)
- **Raw JSONL + blobs are source of truth.** Indexes are rebuildable; no write-time summarization. (`src/journal/recall.zig`)

Run `zig build test` for the journal/agent suites that lock these down.

## Why `readFile` / `writeFile` are host helpers

They stay inside `codemode` (not separate LLM tools) so multiline writes avoid shell/JSON triple-escaping failures seen on Terminal-Bench 2.1. Prefer them over `bash` heredocs for file edits.

## Where to look

| Concern | Code |
| --- | --- |
| CLI / config / entry | `src/main.zig`, `src/cli.zig`, `src/config.zig` |
| Turn loop / LoopGuard / compaction | `src/agent/turn_worker.zig`, `src/agent/turn_policy.zig` |
| Codemode + host APIs | `src/agent/codemode.zig`, `src/quickjs/` |
| Journal / recall | `src/journal/` |
| Assistant / wakes / gates / daemon | `src/assistant/` |
| Providers / ACP / MCP | `src/providers/`, `src/acp/`, `src/mcp/` |
| TUI / CodeShape | `src/tui/`, `src/codeshape/` |

## Related docs

- [Assistant Mode](assistant-mode.md) · [Isolation](assistant-and-isolation.md) · [Wakes & gates](wakes-and-loops.md)
- [MCP](mcp.md) · [Loop Guard](loop-guard.md) · [Rex](rex-integration.md)
