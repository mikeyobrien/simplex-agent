# Performance Baselines

Dated performance measurements and recorded optimizations for `simplex-agent`.

## How to run and record

Run the full `ReleaseFast` suite (CLI cold start, release binary size, and two consecutive `zig build bench` runs) without modifying git:

```sh
python3 tools/bench_record.py
```

Record a new dated entry into this file (automatically computing deltas against the previous entry on the same platform):

```sh
python3 tools/bench_record.py --record --note "Short description of change"
```

Run only the in-process Zig benchmark binary directly:

```sh
zig build bench -Doptimize=ReleaseFast
```

## Recorded Improvements

| Date | Area | Metric | Before | After | Gain |
| --- | --- | --- | --- | --- | --- |
| 2026-12-03 | `FrameGeometry` (single viewport pass) | `keystroke_multiline_draft` p50 | `1,083.3 µs` | `449.1 µs` | **2.41× faster (-58.5%)** |
| 2026-12-03 | `Composer.layoutFrame` (one-pass layout) | `keystroke_multiline_draft` p50 | `452.0 µs` | `24.2 µs` | **18.7× faster (44.8× vs baseline)** |
| 2026-12-03 | Separator-only spinner redraws | `spinner_only_frames` rows / p50 | `40 rows` / `0.9 µs` | `1 row` / `0.5 µs` | **40× fewer rows, 1.8× faster** |
| 2026-12-03 | `StreamBlockCache` (reuse completed Markdown) | `streamed_markdown_reply` p50 | `7.32 ms` | `0.98 ms` | **7.47× faster (-86.6%)** |
| 2026-12-03 | `ToolCard.cached_omitted_lines` | `large_tool_card_toggle` bytes scanned | `31,490 B` | `5,512 B` | **5.71× fewer bytes scanned** |
| 2026-12-03 | Buffered `Log.recover` (128 KiB + scratch arena) | `journal_recovery` allocs / reads / p50 | `3,019` / `17` / `3.11 ms` | `4` / `3` / `2.47 ms` | **755× fewer allocs, 5.67× fewer reads** |
| 2026-12-03 | `SharedMessagePayload` (refcounted snapshots) | `submit_to_provider` allocs / bytes | `421` / `94,568 B` | `18` / `23,184 B` | **23.4× fewer allocs, 4.08× fewer bytes** |

## Dated Baselines

<!-- baselines:start -->

### 2026-12-04 · `bc141a7` (x86_64-linux)

- **Revision:** `bc141a7` (dirty)
- **Machine:** AMD Ryzen 7 7800X3D 8-Core Processor, 62 GiB RAM, Linux 7.2.15-1-omarchy
- **Toolchain:** Zig `0.17.1`, `ReleaseFast`
- **Release binary:** `27,891,216` B (26.60 MiB)
- **Note:** Initial Linux x86_64 baseline including CLI cold start, release binary size, recall efficiency, and codemode sandbox benchmarks.

| Benchmark | Run 1 (p50 / p95) | Run 2 (p50 / p95) | Var | Details | vs Prev |
| --- | --- | --- | --- | --- | --- |
| CLI cold start (`--version`, 50 reps) | `592.8 µs` / `648.1 µs` | `585.6 µs` / `667.6 µs` | ±0.6% | — | baseline |
| 1. Keystroke-to-frame (40 lines, 3,280 B, 200 reps) | `39.3 µs` / `45.3 µs` | `39.7 µs` / `47.5 µs` | ±0.5% | — | baseline |
| 2. Spinner-only frames (200 entries, 500 reps) | `1.5 µs` / `1.5 µs` | `1.5 µs` / `1.5 µs` | ±0.0% | 1.0 rows/frame, 337.0 B/frame | baseline |
| 3. Streamed Markdown reply (48 chunks, 25 reps) | `1.76 ms` / `2.50 ms` | `1.85 ms` / `2.54 ms` | ±2.5% | — | baseline |
| 4. Large tool-card toggle (400 lines, 100 toggles) | `150.4 µs` / `180.6 µs` | `146.8 µs` / `179.8 µs` | ±1.2% | scanned 5,512 B/expand | baseline |
| 5. Large journal recovery (1,001 records, 10 reps) | `1.16 ms` / `1.74 ms` | `1.15 ms` / `1.43 ms` | ±0.5% | 3 reads, 4 allocs, 266,893 B | baseline |
| 6. Submit-to-provider (200 msgs history, 40 reps) | `31.6 µs` / `48.6 µs` | `35.0 µs` / `45.0 µs` | ±5.1% | 18 allocs, 23,720 B | baseline |
| 7a. Recall search unfiltered (1,092 records, 25 reps) | `1.74 ms` / `2.28 ms` | `1.60 ms` / `1.83 ms` | ±4.0% | — | baseline |
| 7b. Recall search session+kind (25 reps) | `141.9 µs` / `200.6 µs` | `138.7 µs` / `159.8 µs` | ±1.1% | — | baseline |
| 7c. Recall lexical index lookup (25 reps) | `0.14 µs` / `0.17 µs` | `0.14 µs` / `0.24 µs` | ±0.0% | build 3.79 ms, +1 sess 277.6 µs | baseline |
| 7d. Recall expand `readTurn` (25 reps) | `125.9 µs` / `165.7 µs` | `129.6 µs` / `149.0 µs` | ±1.4% | — | baseline |
| 8a. Codemode sandbox pure JS (100 reps) | `188.4 µs` / `214.8 µs` | `191.9 µs` / `289.1 µs` | ±0.9% | 1 allocs, 32 B | baseline |
| 8b. Codemode `writeFile`+`readFile` (50 reps) | `193.0 µs` / `206.3 µs` | `198.9 µs` / `255.2 µs` | ±1.5% | — | baseline |

<!-- bench-json:{"date":"2026-12-04","rev":"bc141a7","os_tag":"x86_64-linux","bin_bytes":27891216,"p50_us":{"cli_cold_start":589.18,"keystroke_multiline_draft":39.5,"spinner_only_frames":1.5,"streamed_markdown_reply":1805.0,"large_tool_card_toggle":148.6,"journal_recovery":1156.55,"submit_to_provider":33.3,"recall_search_unfiltered":1670.2,"recall_search_filtered":140.3,"recall_search_index":0.14,"recall_expand_read_turn":127.75,"codemode_pure_js":190.15,"codemode_file_roundtrip":195.95}} -->

### 2026-12-03 · `478788a` → post-opt (aarch64-macos)

- **Revision:** `478788a` (pre-optimization baseline) → post-optimization series; full detail in [perf-baseline.md](perf-baseline.md)
- **Machine:** Apple M4 Max, 36 GiB RAM, Darwin 27.2.0
- **Toolchain:** Zig `0.17.1`, `ReleaseFast`

| Benchmark | Baseline (p50) | Post-opt (p50) | Gain |
| --- | --- | --- | --- |
| 1. Keystroke-to-frame (40 lines, 3,280 B, 200 reps) | `1,083.3 µs` | `24.2 µs` | **44.8× faster** |
| 2. Spinner-only frames (200 entries, 500 reps) | `0.9 µs` (`40 rows`) | `0.5 µs` (`1 row`) | **1.8× faster, 40× fewer rows** |
| 3. Streamed Markdown reply (48 chunks, 25 reps) | `7.32 ms` | `0.98 ms` | **7.47× faster** |
| 4. Large tool-card toggle (400 lines, 100 toggles) | `52.6 µs` (`31,490 B` scanned) | `27.9 µs` mean (`5,512 B` scanned) | **5.71× fewer bytes scanned** |
| 5. Large journal recovery (1,001 records, 10 reps) | `3,111.5 µs` (`3,019` allocs) | `2,467.0 µs` (`4` allocs) | **-20.7%, 755× fewer allocs** |
| 6. Submit-to-provider (200 msgs history, 40 reps) | `53.5 µs` (`421` allocs) | `47.6 µs` (`18` allocs) | **-11.0%, 23.4× fewer allocs** |

