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

### 2026-12-04 · `179cb53` (x86_64-linux)

- **Revision:** `179cb53` (dirty)
- **Machine:** AMD Ryzen 7 7800X3D 8-Core Processor, 62 GiB RAM, Linux 7.2.15-1-omarchy
- **Toolchain:** Zig `0.17.1`, `ReleaseFast`
- **Release binary:** `32,162,280` B (30.67 MiB)
- **Note:** Optimization #5: whole-grapheme clipping, width, and wrapping with O(1) extender prefilter (inspired by rockorager/libvaxis #396, #254)

| Benchmark | Run 1 (p50 / p95) | Run 2 (p50 / p95) | Var | Details | vs Prev |
| --- | --- | --- | --- | --- | --- |
| CLI cold start (`--version`, 50 reps) | `593.0 µs` / `683.3 µs` | `585.0 µs` / `711.8 µs` | ±0.7% | — | **-2.0% (1.02× faster)** |
| 1. Keystroke-to-frame (40 lines, 3,280 B, 200 reps) | `16.5 µs` / `20.2 µs` | `16.1 µs` / `19.2 µs` | ±1.2% | — | **-2.1% (1.02× faster)** |
| 2. Spinner-only frames (200 entries, 500 reps) | `1.3 µs` / `1.3 µs` | `1.3 µs` / `1.8 µs` | ±0.0% | 1.0 rows/frame, 337.0 B/frame | +23.8% |
| 3. Streamed Markdown reply (48 chunks, 25 reps) | `1.53 ms` / `1.56 ms` | `1.49 ms` / `1.85 ms` | ±1.3% | — | -0.3% (flat) |
| 4. Large tool-card toggle (400 lines, 100 toggles) | `40.7 µs` / `48.0 µs` | `40.9 µs` / `46.5 µs` | ±0.2% | scanned 5,512 B/expand | **-3.9% (1.04× faster)** |
| 5. Large journal recovery (1,001 records, 10 reps) | `1.20 ms` / `1.22 ms` | `1.16 ms` / `1.19 ms` | ±1.5% | 3 reads, 4 allocs, 266,989 B | +0.2% (flat) |
| 6. Submit-to-provider (200 msgs history, 40 reps) | `33.4 µs` / `46.0 µs` | `32.4 µs` / `55.5 µs` | ±1.5% | 18 allocs, 23,768 B | **-7.6% (1.08× faster)** |
| 7a. Recall search unfiltered (1,092 records, 25 reps) | `1.65 ms` / `2.23 ms` | `1.66 ms` / `2.29 ms` | ±0.4% | — | +1.7% (flat) |
| 7b. Recall search session+kind (25 reps) | `139.8 µs` / `192.7 µs` | `138.6 µs` / `195.3 µs` | ±0.4% | — | -0.5% (flat) |
| 7c. Recall lexical index lookup (25 reps) | `0.16 µs` / `0.38 µs` | `0.15 µs` / `0.31 µs` | ±3.2% | build 3.45 ms, +1 sess 287.0 µs | **-3.1% (1.03× faster)** |
| 7d. Recall expand `readTurn` (25 reps) | `133.4 µs` / `182.8 µs` | `135.4 µs` / `181.2 µs` | ±0.7% | — | +5.1% |
| 8a. Codemode sandbox pure JS (100 reps) | `222.0 µs` / `281.3 µs` | `218.5 µs` / `273.5 µs` | ±0.8% | 1 allocs, 32 B | **-2.5% (1.03× faster)** |
| 8b. Codemode `writeFile`+`readFile` (50 reps) | `227.3 µs` / `272.3 µs` | `226.0 µs` / `242.7 µs` | ±0.3% | — | **-5.0% (1.05× faster)** |

<!-- bench-json:{"date":"2026-12-04","rev":"179cb53","os_tag":"x86_64-linux","bin_bytes":32162280,"p50_us":{"cli_cold_start":588.963,"keystroke_multiline_draft":16.3,"spinner_only_frames":1.3,"streamed_markdown_reply":1510.0,"large_tool_card_toggle":40.8,"journal_recovery":1180.55,"submit_to_provider":32.9,"recall_search_unfiltered":1654.1,"recall_search_filtered":139.2,"recall_search_index":0.155,"recall_expand_read_turn":134.4,"codemode_pure_js":220.25,"codemode_file_roundtrip":226.65}} -->

### 2026-12-04 · `67da72f` (x86_64-linux)

- **Revision:** `67da72f` (dirty)
- **Machine:** AMD Ryzen 7 7800X3D 8-Core Processor, 62 GiB RAM, Linux 7.2.15-1-omarchy
- **Toolchain:** Zig `0.17.1`, `ReleaseFast`
- **Release binary:** `32,158,216` B (30.67 MiB)
- **Note:** Optimization #4: cursor hide on resize + DEC Mode 2048 in-band resize (inspired by rockorager/libvaxis bb94364, #87)

| Benchmark | Run 1 (p50 / p95) | Run 2 (p50 / p95) | Var | Details | vs Prev |
| --- | --- | --- | --- | --- | --- |
| CLI cold start (`--version`, 50 reps) | `608.3 µs` / `674.5 µs` | `594.3 µs` / `657.8 µs` | ±1.2% | — | +1.4% (flat) |
| 1. Keystroke-to-frame (40 lines, 3,280 B, 200 reps) | `17.0 µs` / `17.1 µs` | `16.3 µs` / `18.6 µs` | ±2.1% | — | **-27.1% (1.37× faster)** |
| 2. Spinner-only frames (200 entries, 500 reps) | `1.0 µs` / `1.1 µs` | `1.1 µs` / `1.1 µs` | ±4.8% | 1.0 rows/frame, 337.0 B/frame | +0.0% (flat) |
| 3. Streamed Markdown reply (48 chunks, 25 reps) | `1.49 ms` / `1.66 ms` | `1.54 ms` / `1.57 ms` | ±1.7% | — | +2.4% |
| 4. Large tool-card toggle (400 lines, 100 toggles) | `42.3 µs` / `46.9 µs` | `42.6 µs` / `50.3 µs` | ±0.4% | scanned 5,512 B/expand | **-25.5% (1.34× faster)** |
| 5. Large journal recovery (1,001 records, 10 reps) | `1.14 ms` / `1.17 ms` | `1.21 ms` / `1.25 ms` | ±3.1% | 3 reads, 4 allocs, 266,989 B | +0.1% (flat) |
| 6. Submit-to-provider (200 msgs history, 40 reps) | `34.8 µs` / `60.6 µs` | `36.4 µs` / `47.4 µs` | ±2.2% | 18 allocs, 23,768 B | +6.4% |
| 7a. Recall search unfiltered (1,092 records, 25 reps) | `1.58 ms` / `1.84 ms` | `1.67 ms` / `2.21 ms` | ±2.7% | — | -0.0% (flat) |
| 7b. Recall search session+kind (25 reps) | `134.2 µs` / `192.9 µs` | `145.5 µs` / `198.6 µs` | ±4.0% | — | -0.2% (flat) |
| 7c. Recall lexical index lookup (25 reps) | `0.15 µs` / `0.25 µs` | `0.17 µs` / `0.31 µs` | ±6.3% | build 3.40 ms, +1 sess 277.9 µs | **-3.0% (1.03× faster)** |
| 7d. Recall expand `readTurn` (25 reps) | `126.4 µs` / `143.3 µs` | `129.3 µs` / `183.2 µs` | ±1.1% | — | -0.6% (flat) |
| 8a. Codemode sandbox pure JS (100 reps) | `231.2 µs` / `354.1 µs` | `220.6 µs` / `339.8 µs` | ±2.3% | 1 allocs, 32 B | -0.5% (flat) |
| 8b. Codemode `writeFile`+`readFile` (50 reps) | `244.6 µs` / `352.7 µs` | `232.7 µs` / `272.3 µs` | ±2.5% | — | +5.7% |

<!-- bench-json:{"date":"2026-12-04","rev":"67da72f","os_tag":"x86_64-linux","bin_bytes":32158216,"p50_us":{"cli_cold_start":601.264,"keystroke_multiline_draft":16.65,"spinner_only_frames":1.05,"streamed_markdown_reply":1515.0,"large_tool_card_toggle":42.45,"journal_recovery":1178.15,"submit_to_provider":35.6,"recall_search_unfiltered":1627.2,"recall_search_filtered":139.85,"recall_search_index":0.16,"recall_expand_read_turn":127.85,"codemode_pure_js":225.9,"codemode_file_roundtrip":238.65}} -->

### 2026-12-04 · `99d75a4` (x86_64-linux)

- **Revision:** `99d75a4` (dirty)
- **Machine:** AMD Ryzen 7 7800X3D 8-Core Processor, 62 GiB RAM, Linux 7.2.15-1-omarchy
- **Toolchain:** Zig `0.17.1`, `ReleaseFast`
- **Release binary:** `32,144,776` B (30.66 MiB)
- **Note:** Optimization #3: power-of-two CachedRow growth and resize retention (inspired by rockorager/libvaxis #406)

| Benchmark | Run 1 (p50 / p95) | Run 2 (p50 / p95) | Var | Details | vs Prev |
| --- | --- | --- | --- | --- | --- |
| CLI cold start (`--version`, 50 reps) | `606.6 µs` / `682.9 µs` | `578.9 µs` / `638.5 µs` | ±2.3% | — | **-2.5% (1.03× faster)** |
| 1. Keystroke-to-frame (40 lines, 3,280 B, 200 reps) | `29.5 µs` / `32.9 µs` | `16.2 µs` / `16.6 µs` | ±29.1% | — | -1.5% (flat) |
| 2. Spinner-only frames (200 entries, 500 reps) | `1.1 µs` / `1.1 µs` | `1.0 µs` / `1.0 µs` | ±4.8% | 1.0 rows/frame, 337.0 B/frame | +0.0% (flat) |
| 3. Streamed Markdown reply (48 chunks, 25 reps) | `1.49 ms` / `1.56 ms` | `1.47 ms` / `1.55 ms` | ±0.7% | — | **-13.7% (1.16× faster)** |
| 4. Large tool-card toggle (400 lines, 100 toggles) | `42.9 µs` / `47.5 µs` | `71.1 µs` / `76.8 µs` | ±24.7% | scanned 5,512 B/expand | +40.0% |
| 5. Large journal recovery (1,001 records, 10 reps) | `1.20 ms` / `1.28 ms` | `1.16 ms` / `1.38 ms` | ±1.6% | 3 reads, 4 allocs, 266,989 B | -0.2% (flat) |
| 6. Submit-to-provider (200 msgs history, 40 reps) | `34.2 µs` / `55.7 µs` | `32.7 µs` / `45.0 µs` | ±2.2% | 18 allocs, 23,768 B | **-7.0% (1.07× faster)** |
| 7a. Recall search unfiltered (1,092 records, 25 reps) | `1.65 ms` / `2.26 ms` | `1.60 ms` / `2.13 ms` | ±1.5% | — | +1.1% (flat) |
| 7b. Recall search session+kind (25 reps) | `142.4 µs` / `199.8 µs` | `137.8 µs` / `195.4 µs` | ±1.6% | — | +0.2% (flat) |
| 7c. Recall lexical index lookup (25 reps) | `0.16 µs` / `0.42 µs` | `0.17 µs` / `0.34 µs` | ±3.0% | build 3.82 ms, +1 sess 277.9 µs | **-25.0% (1.33× faster)** |
| 7d. Recall expand `readTurn` (25 reps) | `127.0 µs` / `184.7 µs` | `130.3 µs` / `182.6 µs` | ±1.3% | — | +0.7% (flat) |
| 8a. Codemode sandbox pure JS (100 reps) | `220.3 µs` / `237.6 µs` | `233.6 µs` / `293.8 µs` | ±2.9% | 1 allocs, 32 B | +3.3% |
| 8b. Codemode `writeFile`+`readFile` (50 reps) | `219.5 µs` / `241.9 µs` | `232.0 µs` / `251.3 µs` | ±2.8% | — | +1.3% (flat) |

<!-- bench-json:{"date":"2026-12-04","rev":"99d75a4","os_tag":"x86_64-linux","bin_bytes":32144776,"p50_us":{"cli_cold_start":592.724,"keystroke_multiline_draft":22.85,"spinner_only_frames":1.05,"streamed_markdown_reply":1480.0,"large_tool_card_toggle":57.0,"journal_recovery":1176.75,"submit_to_provider":33.45,"recall_search_unfiltered":1628.0,"recall_search_filtered":140.1,"recall_search_index":0.165,"recall_expand_read_turn":128.65,"codemode_pure_js":226.95,"codemode_file_roundtrip":225.75}} -->

### 2026-12-04 · `1d7fdfc` (x86_64-linux)

- **Revision:** `1d7fdfc` (dirty)
- **Machine:** AMD Ryzen 7 7800X3D 8-Core Processor, 62 GiB RAM, Linux 7.2.15-1-omarchy
- **Toolchain:** Zig `0.17.1`, `ReleaseFast`
- **Release binary:** `32,154,512` B (30.66 MiB)
- **Note:** Optimization #2: iterate TUI/CodeShape structs by pointer (inspired by rockorager/libvaxis #382)

| Benchmark | Run 1 (p50 / p95) | Run 2 (p50 / p95) | Var | Details | vs Prev |
| --- | --- | --- | --- | --- | --- |
| CLI cold start (`--version`, 50 reps) | `613.1 µs` / `718.1 µs` | `602.6 µs` / `667.6 µs` | ±0.9% | — | -1.0% (flat) |
| 1. Keystroke-to-frame (40 lines, 3,280 B, 200 reps) | `24.7 µs` / `26.5 µs` | `21.7 µs` / `28.3 µs` | ±6.5% | — | +41.5% |
| 2. Spinner-only frames (200 entries, 500 reps) | `1.0 µs` / `1.2 µs` | `1.1 µs` / `1.3 µs` | ±4.8% | 1.0 rows/frame, 337.0 B/frame | +5.0% |
| 3. Streamed Markdown reply (48 chunks, 25 reps) | `1.70 ms` / `2.17 ms` | `1.73 ms` / `2.17 ms` | ±0.9% | — | +8.2% |
| 4. Large tool-card toggle (400 lines, 100 toggles) | `40.5 µs` / `46.3 µs` | `40.9 µs` / `46.2 µs` | ±0.5% | scanned 5,512 B/expand | -0.2% (flat) |
| 5. Large journal recovery (1,001 records, 10 reps) | `1.19 ms` / `1.25 ms` | `1.17 ms` / `1.42 ms` | ±0.7% | 3 reads, 4 allocs, 266,989 B | **-2.1% (1.02× faster)** |
| 6. Submit-to-provider (200 msgs history, 40 reps) | `36.9 µs` / `73.7 µs` | `35.0 µs` / `43.8 µs` | ±2.6% | 18 allocs, 23,768 B | +3.8% |
| 7a. Recall search unfiltered (1,092 records, 25 reps) | `1.58 ms` / `2.24 ms` | `1.64 ms` / `2.24 ms` | ±1.7% | — | **-8.9% (1.10× faster)** |
| 7b. Recall search session+kind (25 reps) | `139.3 µs` / `196.4 µs` | `140.4 µs` / `199.4 µs` | ±0.4% | — | **-3.4% (1.04× faster)** |
| 7c. Recall lexical index lookup (25 reps) | `0.22 µs` / `0.55 µs` | `0.22 µs` / `0.39 µs` | ±0.0% | build 3.50 ms, +1 sess 272.0 µs | +51.7% |
| 7d. Recall expand `readTurn` (25 reps) | `125.9 µs` / `181.1 µs` | `129.5 µs` / `184.1 µs` | ±1.4% | — | **-3.9% (1.04× faster)** |
| 8a. Codemode sandbox pure JS (100 reps) | `216.7 µs` / `228.6 µs` | `222.5 µs` / `345.8 µs` | ±1.3% | 1 allocs, 32 B | +20.7% |
| 8b. Codemode `writeFile`+`readFile` (50 reps) | `223.9 µs` / `239.4 µs` | `221.9 µs` / `348.4 µs` | ±0.4% | — | +16.3% |

<!-- bench-json:{"date":"2026-12-04","rev":"1d7fdfc","os_tag":"x86_64-linux","bin_bytes":32154512,"p50_us":{"cli_cold_start":607.898,"keystroke_multiline_draft":23.2,"spinner_only_frames":1.05,"streamed_markdown_reply":1715.0,"large_tool_card_toggle":40.7,"journal_recovery":1178.8,"submit_to_provider":35.95,"recall_search_unfiltered":1610.9,"recall_search_filtered":139.85,"recall_search_index":0.22,"recall_expand_read_turn":127.7,"codemode_pure_js":219.6,"codemode_file_roundtrip":222.9}} -->

### 2026-12-04 · `0b32668` (x86_64-linux)

- **Revision:** `0b32668` (rebased from `0b32668`)
- **Machine:** AMD Ryzen 7 7800X3D 8-Core Processor, 62 GiB RAM, Linux 7.2.15-1-omarchy
- **Toolchain:** Zig `0.17.1`, `ReleaseFast`
- **Release binary:** `28,075,216` B (26.77 MiB)
- **Note:** Optimization #1: single-pass appendRow + ASCII width fast path (inspired by rockorager/libvaxis #382, #378, #395)

| Benchmark | Run 1 (p50 / p95) | Run 2 (p50 / p95) | Var | Details | vs Prev |
| --- | --- | --- | --- | --- | --- |
| CLI cold start (`--version`, 50 reps) | `622.9 µs` / `724.0 µs` | `605.5 µs` / `701.6 µs` | ±1.4% | — | +4.3% |
| 1. Keystroke-to-frame (40 lines, 3,280 B, 200 reps) | `16.4 µs` / `19.4 µs` | `16.4 µs` / `25.7 µs` | ±0.0% | — | **-58.5% (2.41× faster)** |
| 2. Spinner-only frames (200 entries, 500 reps) | `1.0 µs` / `1.0 µs` | `1.0 µs` / `1.0 µs` | ±0.0% | 1.0 rows/frame, 337.0 B/frame | **-33.3% (1.50× faster)** |
| 3. Streamed Markdown reply (48 chunks, 25 reps) | `1.72 ms` / `2.25 ms` | `1.45 ms` / `1.75 ms` | ±8.5% | — | **-12.2% (1.14× faster)** |
| 4. Large tool-card toggle (400 lines, 100 toggles) | `41.1 µs` / `54.5 µs` | `40.5 µs` / `43.8 µs` | ±0.7% | scanned 5,512 B/expand | **-72.5% (3.64× faster)** |
| 5. Large journal recovery (1,001 records, 10 reps) | `1.23 ms` / `1.30 ms` | `1.18 ms` / `1.23 ms` | ±2.3% | 3 reads, 4 allocs, 266,989 B | +4.1% |
| 6. Submit-to-provider (200 msgs history, 40 reps) | `34.9 µs` / `46.0 µs` | `34.4 µs` / `59.8 µs` | ±0.7% | 18 allocs, 23,720 B | +4.1% |
| 7a. Recall search unfiltered (1,092 records, 25 reps) | `1.85 ms` / `2.56 ms` | `1.69 ms` / `2.34 ms` | ±4.5% | — | +5.9% |
| 7b. Recall search session+kind (25 reps) | `145.9 µs` / `218.9 µs` | `143.6 µs` / `203.7 µs` | ±0.8% | — | +3.2% |
| 7c. Recall lexical index lookup (25 reps) | `0.14 µs` / `0.39 µs` | `0.15 µs` / `0.25 µs` | ±3.4% | build 3.52 ms, +1 sess 277.3 µs | +3.6% |
| 7d. Recall expand `readTurn` (25 reps) | `135.1 µs` / `191.8 µs` | `130.7 µs` / `187.4 µs` | ±1.7% | — | +4.0% |
| 8a. Codemode sandbox pure JS (100 reps) | `182.7 µs` / `224.9 µs` | `181.2 µs` / `213.5 µs` | ±0.4% | 1 allocs, 32 B | **-4.3% (1.05× faster)** |
| 8b. Codemode `writeFile`+`readFile` (50 reps) | `185.3 µs` / `225.2 µs` | `198.0 µs` / `214.6 µs` | ±3.3% | — | **-2.2% (1.02× faster)** |

<!-- bench-json:{"date":"2026-12-04","rev":"0b32668","os_tag":"x86_64-linux","bin_bytes":28075216,"p50_us":{"cli_cold_start":614.221,"keystroke_multiline_draft":16.4,"spinner_only_frames":1.0,"streamed_markdown_reply":1585.0,"large_tool_card_toggle":40.8,"journal_recovery":1203.55,"submit_to_provider":34.65,"recall_search_unfiltered":1768.05,"recall_search_filtered":144.75,"recall_search_index":0.145,"recall_expand_read_turn":132.9,"codemode_pure_js":181.95,"codemode_file_roundtrip":191.65}} -->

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

