# Performance Baseline

Recorded before starting the v0.1/v0.2 rendering and performance optimizations (historical checklist archived in git history; active work is tracked in GitHub Issues).

## Environment

- **Baseline revision:** `478788a` (+ benchmark harness in `src/bench.zig`, `src/metrics.zig`)
- **Machine:** Apple M4 Max, 36 GiB RAM, Darwin 27.2.0 (`aarch64-macos`)
- **Zig version:** `0.17.1`
- **Build mode:** `ReleaseFast` (`zig build bench -Doptimize=ReleaseFast`)
- **Opt-in metrics:** `src/metrics.zig` (`metrics.enabled = false` by default; verified by unit test)

## Baseline Runs (Two Consecutive Repeats)

| Benchmark | Fixture & Repeats | Run 1 | Run 2 | Variation |
| --- | --- | --- | --- | --- |
| 1. Keystroke-to-frame (multiline draft) | 40 lines (3,280 B draft), 40×100, 200 reps | p50 `1082.3 µs`, p95 `1299.5 µs`, mean `1101.4 µs` | p50 `1084.3 µs`, p95 `1108.8 µs`, mean `1082.7 µs` | p50 `±0.2%`, mean `±1.7%` |
| 2. Spinner-only frames | 200 entries, 40×100, 500 reps | p50 `0.9 µs`, p95 `0.9 µs`, `40.0` rows/frame, `347.0` B/frame | p50 `0.9 µs`, p95 `1.0 µs`, `40.0` rows/frame, `347.0` B/frame | p50 `0%`, rows/bytes exact |
| 3. Streamed Markdown reply | 48 chunks (4,968 B), width 90, 25 reps | p50 `7.29 ms`, p95 `7.54 ms`, mean `7.25 ms` | p50 `7.34 ms`, p95 `8.30 ms`, mean `7.45 ms` | p50 `±0.7%`, mean `±2.7%` |
| 4. Large tool-card toggle | 400 lines (31,890 B output), 100 toggles | p50 `52.1 µs`, p95 `68.6 µs`, scanned `31,490 B`/expand | p50 `53.0 µs`, p95 `58.7 µs`, scanned `31,490 B`/expand | p50 `±1.7%`, scanned exact |
| 5. Large journal recovery | 1,001 records, 10 reps | p50 `3272.3 µs`, `17` reads, `3,019` allocs, `586,144 B` | p50 `2950.7 µs`, `17` reads, `3,019` allocs, `586,144 B` | p50 `±5.2%`, reads/allocs exact |
| 6. Submit-to-provider with history | 200 messages history, fake provider, 40 reps | p50 `48.7 µs`, p95 `91.2 µs`, `421` allocs, `94,568 B` | p50 `58.2 µs`, p95 `105.8 µs`, `421` allocs, `94,568 B` | allocs/bytes exact |

## Optimization Progress Log

- **Compute viewport geometry once per frame (`FrameGeometry`):**
  - `keystroke_multiline_draft`: p50 `1083.3 µs` → `449.1 µs` (**2.41× faster, -58.5%**), p95 `1204.2 µs` → `582.1 µs` (**2.07× faster, -51.7%**), mean `1092.1 µs` → `467.8 µs`.
  - Correctness: verified identical row text and cursor placement across resize, scrolling, and multiline prompts (151/151 tests passed).
- **Limit spinner-only redraws to the separator:**
  - `spinner_only_frames`: rows visited `40.0` → `1.0` (**40× fewer rows visited**), p50 `0.9 µs` → `0.5 µs` (**1.8× faster, -44%**), p95 `0.95 µs` → `0.5 µs`, emitted bytes identical (`347.0 B/frame`).
  - Correctness: verified identical terminal update bytes, preserved cursor, and normal full-frame fallback when spinner coincides with scrolling (152/152 tests passed).
- **Reuse completed Markdown blocks during streaming (`StreamBlockCache`):**
  - `streamed_markdown_reply`: p50 `7.32 ms` → `0.98 ms` (**7.47× faster, -86.6%**), p95 `7.92 ms` → `1.03 ms` (**7.69× faster, -87.0%**), mean `7.35 ms` → `0.99 ms`.
  - Correctness: verified chunked streaming matches full render byte-for-byte including code fences, wrapped bold, lists, and resize (153/153 tests passed).
- **Lay out the composer in one pass (`Composer.layoutFrame`):**
  - `keystroke_multiline_draft`: p50 `452.0 µs` → `24.2 µs` (**18.7× faster than post-geometry, 44.8× faster than baseline**), p95 `565.0 µs` → `25.8 µs` (**21.9× faster than post-geometry, 46.7× faster than baseline**).
  - Correctness: verified `layoutFrame` matches multi-pass `visualLineCount`, `cursorPosition`, `syncScroll`, and `visualLineAt` identically across wrapping and vertical scrolling (154/154 tests passed).
- **Avoid rescanning hidden tool output (`ToolCard.cached_omitted_lines`):**
  - `large_tool_card_toggle`: `scanned/expand` `31,490 B` → `5,512 B` (**5.71× fewer bytes scanned**; subsequent expands scan only the first 64 lines), p95 `58.7–68.6 µs` → `55.3 µs`, mean `27.9 µs`.
  - Correctness: verified identical displayed lines and exact omitted count across repeated renders, and cache invalidation when output updates via `setOutput` (155/155 tests passed).
- **Buffer journal recovery reads (`Log.recover` 128 KiB buffer + reusable scratch arena + `RecoveryRecord`):**
  - `journal_recovery`: `reads/open` `17` → `3` (**5.67× fewer reads**), `allocs/open` `3,019` → `4` (**755× fewer allocations**), `bytes/open` `586,144 B` → `263,917 B` (**2.22× fewer bytes**), p50 `3,111.5 µs` → `2,467.0 µs` (**-20.7%**).
  - Correctness: verified CRC32 checks, stable offsets, byte-by-byte partial-tail cut-point sweep, and corrupt middle record rejection (160/160 tests passed).
- **Avoid deep-copying history at turn start (`SharedMessagePayload` atomic refcounting):**
  - `submit_to_provider`: `allocs/turn` `421` → `18` (**23.4× fewer allocations**), `bytes/turn` `94,568 B` → `23,184 B` (**4.08× fewer bytes**), p50 `48.7–58.2 µs` → `47.6 µs`, p95 `91.2–105.8 µs` → `75.7 µs` (**-23.1%**).
  - Correctness: verified live history clear/mutation and mid-turn cancellation cannot invalidate or alter the worker's snapshot, with zero leaks (161/161 tests passed).
