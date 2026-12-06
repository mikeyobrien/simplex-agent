# Recall Efficiency Research

Evaluates the current `codemode` recall-plus-Bash workflow against structured filters (`session_id`, `git_branch`, `kind`, `after_ms`, `before_ms`), bounded expansion (`readEvent`, `readWindow`, `readTurn`, `readBashOutput`), and a rebuildable in-memory lexical index while keeping `.simplex/sessions/*.jsonl` as the sole source of truth.

## Reproducible Fixture & Command

- **Command:** `zig build bench -Doptimize=ReleaseFast` (benchmark `#7 recall_efficiency` in [src/bench.zig](../src/bench.zig))
- **Environment:** Apple M4 Max (`aarch64-macos`), Zig `0.17.1`, `ReleaseFast`
- **Fixture:** Deterministic 12-session workspace (`1,092` JSONL records total: 12 sessions × 15 turns × 6 records + 12 `session_start` headers), rotating across 3 Git branches (`main`, `feat-auth`, `fix-parser`) with deterministic timestamps, decoy `oauth token refresh` turns across other sessions/branches, and one target failing `bash_result` in `bench-sess-07` (`feat-auth`) whose 40+ KiB stdout is spilled to `.simplex/blobs/<sha256>` ending in `EVIDENCE_TAIL_MARKER`.
- **Expected provenance verified across every alternative:** exact target `(session_id = bench-sess-07, seq, offset)` and `EVIDENCE_TAIL_MARKER` from the linked spilled Bash output.

## Measurements (Two Consecutive Runs)

### 1. Search & Expansion Latency (25 repeats)

| Operation | Run 1 (p50 / p95) | Run 2 (p50 / p95) | Speedup vs Baseline (p50) |
| --- | --- | --- | --- |
| **Search: unfiltered scan** (`recall.search(query)`) | `2,985.7 µs` / `6,159.1 µs` | `2,913.3 µs` / `6,071.5 µs` | `1.0×` (baseline) |
| **Search: structured `branch + kind + time`** | `1,388.9 µs` / `2,641.8 µs` | `1,363.8 µs` / `2,635.6 µs` | **2.14× faster** |
| **Search: structured `session + kind`** | `167.4 µs` / `316.7 µs` | `163.0 µs` / `317.0 µs` | **17.9× faster** |
| **Search: rebuildable lexical index** (in-memory) | `0.13 µs` / `0.38 µs` (build `15.69 ms`, +1 session `0.94 ms`) | `0.17 µs` / `0.38 µs` (build `15.77 ms`, +1 session `0.88 ms`) | **~19,600× faster query** (breaks even after ~6 queries) |
| **Expand: Bash `cat` session JSONL + `cat` blob** | `4,016.6 µs` / `6,843.6 µs` | `3,898.8 µs` / `6,755.3 µs` | `1.0×` (baseline) |
| **Expand: `recall.readEvent(session, offset)`** | `112.8 µs` / `212.9 µs` | `110.0 µs` / `211.8 µs` | **35.5× faster** |
| **Expand: `recall.readWindow(session, seq, ±1)`** | `115.5 µs` / `227.9 µs` | `113.6 µs` / `219.1 µs` | **34.5× faster** |
| **Expand: `recall.readTurn(session, turn_id)`** | `119.3 µs` / `236.5 µs` | `117.3 µs` / `227.0 µs` | **33.4× faster** |
| **Expand: `recall.readBashOutput` (spilled blob)** | `137.0 µs` / `266.6 µs` | `133.8 µs` / `259.0 µs` | **29.2× faster** |

### 2. Scripted-Model End-to-End Evidence Task

Same evidence-gathering prompt (`"Find oauth token refresh root cause on feat-auth"`), verified against the exact same target `(session_id, seq, offset)` and `EVIDENCE_TAIL_MARKER`:

| Workflow | Model Round Trips | Bytes Returned to Model | Reduction |
| --- | --- | --- | --- |
| **Baseline:** current `codemode` `recall(query, 5)` + `bash('cat .simplex/sessions/...')` + `bash('cat .simplex/blobs/...')` | `4` | `57,444 B` | — |
| **Structured + bounded:** `recall` with `branch`/`kind`/`time` filters + `readWindow(±1)` + bounded `readBashOutput` tail | `2` | `334 B` | **2× fewer round trips, 172× fewer bytes** |

## Analysis

1. **Model round trips and returned bytes dominate real-world cost, not JSONL scan CPU time.**
   - At 12 sessions / 1,092 records, even a completely unfiltered JSONL scan finishes in `~2.95 ms` (and `session + kind` filtering finishes in `0.165 ms`). That is three orders of magnitude smaller than a single LLM round trip.
   - Because `codemode` currently exposes only `recall(query, limit)` without structured filters or bounded expansion helpers, the model falls back to `bash()` to dump full session JSONL and full blob files (`57,444 B` across `4` round trips), paying ~`3.96 ms` per Bash expansion pair plus tens of kilobytes of token overhead.
2. **Structured filters and direct bounded readers already exist in [src/journal/recall.zig](../src/journal/recall.zig).**
   - `recall.search` already accepts `session_id`, `git_branch`, `kind`, `after_ms`, and `before_ms`, cutting scan time by `2.14×`–`17.9×` while eliminating cross-branch decoys.
   - `recall.readEvent`, `recall.readWindow`, `recall.readTurn`, and `recall.readBashOutput` execute in `110–137 µs` (`29–35×` faster than spawning `bash('cat ...')`) and return only bounded records/tails (`334 B` vs `57,444 B`).
3. **When does a rebuildable lexical index pay off?**
   - Building an in-memory inverted index over 12 sessions takes `~15.7 ms` (and incrementally indexing one new session takes `~0.9 ms`), after which token lookup drops to `0.15 µs`.
   - Below ~50–100 sessions (cold scan `< 25 ms`), direct JSONL scanning with structured filters is already fast enough and avoids index persistence/invalidation complexity. Once workspaces regularly exceed ~100 sessions, a rebuildable on-disk/in-memory lexical cache keyed by `(session_id, file_size)` — keeping `.simplex/sessions/*.jsonl` as the sole source of truth — becomes worthwhile.

## Recommendation (Smallest Change Supported by Measurements)

Do **not** add a persistent secondary search index yet. The highest-leverage, smallest change is to **surface the existing [src/journal/recall.zig](../src/journal/recall.zig) structured `QueryOptions` filters (`sessionId`, `gitBranch`, `kind`, `afterMs`, `beforeMs`) and bounded expansion helpers (`readEvent`, `readWindow`, `readTurn`, `readBashOutput` with a bounded tail/byte window) on the `codemode` JS host**. That single surface extension immediately delivers the measured **2× reduction in model round trips**, **172× reduction in bytes returned to the model**, and **29–35× faster expansion** while keeping JSONL as the sole source of truth with zero index maintenance overhead.
