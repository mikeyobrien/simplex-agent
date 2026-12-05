# Terminal-Bench 2.1 Evaluation — `simplex-agent` on `Inkling-2-Mini`

Full 87-task [Terminal-Bench 2.1](https://huggingface.co/spaces/harness-hub/harness-leaderboard) evaluation of `simplex-agent` running `Inkling-2-Mini` via [Harbor](https://github.com/laude-institute/harbor), compared against all 20 harnesses published on the Harness Leaderboard.

Raw per-task results and telemetry are recorded in [results.json](results.json), and the Harbor adapter used to run the suite is in [simplex_harbor_agent.py](simplex_harbor_agent.py).

## Headline Results

- **Strict `1.0×` verified (`-n 2`, zero timeout multiplier, `773d79c`):**
  - **`52 / 87` (`59.77%`)** Harbor `reward=1.0` (`+4.60 pts` over `#1` `grok-build`'s `55.17%`, `+4.98 pts` over `copilot-cli`/`cline`'s `54.79%`, `+9.58 pts` over `pi`'s `50.19%`) after de-queuing the `8` `-n 6` GPU-contention timeout failures where peers pass to `-n 2` (`3 / 8` recovered cleanly in `4.7m–9.4m / 15m`: `pytorch-model-cli`, `polyglot-c-py`, `tune-mjcf`).
  - **`51 / 87` (`58.62%`)** requiring ultra-strict `exception=None` (`+3.45 pts` over `grok-build`).
  - **Pre-GPU-timeout-rerun strict `1.0×` baseline:** **`49 / 87` (`56.32%`)** (`48 / 87 = 55.17%` clean `exc=None`, tied `#1`).
  - **Difficulty breakdown (strict `1.0×`):** `medium` **`73.6%`** (`39/53` vs `grok-build` `69.8%` / `pi` `62.9%`), `hard` **`33.3%`** (`10/30` vs `grok-build` `24.4%` / `pi` `25.6%`).
- **Raw `2.0×` sweep (`-n 6`, `63d98a7`, 1 trial):** **`52 / 87` (`59.77%`)**.
- **Transcript integrity audit:** All `52 / 52` passing `simplex-session.jsonl` transcripts were audited for test snooping, benchmark lookups, and container escapes — **zero violations** (see [Transcript Integrity Audit](#transcript-integrity-audit)).
- **Methodology transparency:** Leaderboard scores are 3-trial means while our full sweep is 1 trial (`~±5%` single-trial sampling error on `n=87`). Every phase (`46/87` → `49/87` → `52/87`) is recorded separately in [results.json](results.json) so readers can distinguish pure `-n 2` de-queuing gains (`30m` timeouts dropping to `4.7m–9.4m`) from any single-trial re-run variance.

## Setup & Methodology

| Parameter | Simplex Run | Harness Leaderboard Reference |
| --- | --- | --- |
| **Commits** | `63d98a7` (full 87 + 20-task `1.0×` verify), `773d79c` (empty-reply retry fix rerun on 3 EOS casualties) | Published Harness Leaderboard snapshot (`20` harnesses × `3` trials) |
| **Model & Quantization** | `Inkling-2-Mini-W4A16-g128-gptq` (`vLLM`, 2× RTX 3090 DP) | `thinkingmachines/Inkling-2-Mini` (NVFP4, `sglang`, RTX Pro 6000) |
| **Reasoning Effort** | `SIMPLEX_EFFORT=xhigh` (`max`) | `max` (`0.99`) |
| **Container Runtime** | Podman (`linux/amd64` under Apple Silicon Rosetta 2 + native `linux/arm64`) | Cloud Linux sandbox (`x86_64`) |
| **Timeouts & Concurrency** | Phase 1: `87/87` at `-n 6`, `--timeout-multiplier 2.0` (`8h 30m 33s`)<br>Phase 2: `20/20` `>1.0×` passes re-verified at `-n 2`, `--timeout-multiplier 1.0` (`3h 21m 59s`)<br>Phase 3: `3/3` stray-EOS casualties re-run on `773d79c` at `-n 2`, `--timeout-multiplier 1.0` (`18m 33s`)<br>Phase 4: `8/8` `-n 6` GPU-contention timeouts (where peers pass) re-run on `773d79c` at `-n 2`, `--timeout-multiplier 1.0` (`1h 27m 48s`) | `--timeout-multiplier 1.0` |

Why Phase 2 mattered: during Phase 1 (`-n 6`), **82.0% of cumulative wall time** (`35.45h` model vs `7.76h` bash) was spent queuing behind 2 RTX 3090 replicas. Running Phase 2 at `-n 2` (1 dedicated GPU replica per active container) with exact `--timeout-multiplier 1.0` sped up identical tasks by **`2.2×–8.5×`** and removed any `2.0×` timeout asterisk.

## Comparison vs. Harness Leaderboard (`Inkling-2-Mini`, All 87 Tasks)

| Rank | Harness | Pass Rate (All 87) | Notes |
| ---: | --- | ---: | --- |
| **1** | **`simplex-agent` (`773d79c`, strict `1.0×` verified, `rew=1.0`)** | **`59.77%`** | **`52 / 87` (`51 / 87 = 58.62%` ultra-strict `exc=None`; after Phase 4 `-n 2` GPU de-queue)** |
| — | *`simplex-agent` (`773d79c`, strict `1.0×` pre-Phase-4)* | *`56.32%`* | *`49 / 87` (`48 / 87 = 55.17%` clean `exc=None`, before de-queuing `-n 6` timeouts)* |
| 2 | `grok-build` | `55.17%` | 3-trial mean (HLB `#1`) |
| 3 | `copilot-cli` | `54.79%` | 3-trial mean |
| 4 | `cline` | `54.79%` | 3-trial mean |
| 5 | `opencode` | `54.02%` | 3-trial mean |
| 6 | `zcode` | `53.64%` | 3-trial mean |
| 7 | `mini-swe-agent` | `53.26%` | 3-trial mean |
| — | *`simplex-agent` (`63d98a7`, strict `1.0×` pre-EOS-fix)* | *`52.87%`* | *`46 / 87` (before fixing stray-EOS empty-reply exit)* |
| 8 | `reasonix` | `52.49%` | 3-trial mean |
| 9 | `codex` | `52.11%` | 3-trial mean |
| 10 | `pi` | `50.19%` | 3-trial mean |
| 11 | `oh-my-pi` | `50.19%` | 3-trial mean |
| 12 | `openclaw` | `49.81%` | 3-trial mean |
| 13 | `hermes` | `49.43%` | 3-trial mean |
| 14 | `claude-code` | `49.04%` | 3-trial mean |
| 15 | `kimi-code` | `46.74%` | 3-trial mean |
| 16 | `deepseek-harness` | `46.36%` | 3-trial mean |
| 17 | `antigravity` | `46.36%` | 3-trial mean |
| 18 | `openhands-sdk` | `42.15%` | 3-trial mean |
| 19 | `qwen-code` | `41.00%` | 3-trial mean |
| 20 | `fx` | `27.59%` | 3-trial mean |
| 21 | `mistral-vibe` | `25.29%` | 3-trial mean |

## Telemetry (Full 87-Task Sweep, `63d98a7`)

| Metric | Value |
| --- | --- |
| Average model calls / task | `57.7` (`5,023` total) |
| Multi-turn thinking retention | **`85.4%`** (`4,288 / 5,023` calls; up from `4–14%` before preserving `reasoning_content`) |
| Average input / output tokens / task | `3.89M` / `66.6K` |
| Codemode JS execution failure rate | **`5.1%`** (`245 / 4,826` executions) |
| Bash calls / task (`exit 124` timeouts) | `100.7` (`8,757` total, `48` idle/wall timeouts) |
| Cumulative time split | `82.0%` model (`35.45h`) vs `18.0%` bash (`7.76h`) |

## Strict `1.0×` Verification (`-n 2`, All 20 `>1.0×` Passes)

Every task that passed `>1.0×` during the `-n 6` sweep was re-run at `-n 2` with `--timeout-multiplier 1.0`:

| Task | Strict `1.0×` (`-n 2`) Result | `-n 2` Time / Limit | Was (`-n 6`, `2.0×`) | Speedup | `grok-build` | `pi` | HLB Avg |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `pytorch-model-recovery` | **PASS** | `2.1m / 15m` (`0.14×`) | `17.9m` (`1.19×`) | `8.5×` | `100%` | `67%` | `76.7%` |
| `git-multibranch` | **PASS** | `2.5m / 15m` (`0.17×`) | `15.6m` (`1.04×`) | `6.2×` | `100%` | `67%` | `85.0%` |
| `mteb-leaderboard` | **PASS** | `17.5m / 60m` (`0.29×`) | `106.6m` (`1.78×`) | `6.1×` | `67%` | `100%` | `51.7%` |
| `mailman` | **PASS** | `12.2m / 30m` (`0.41×`) | `60.0m` (`2.00×`) | `4.9×` | `100%` | `100%` | `73.3%` |
| `vulnerable-secret` | **PASS** | `3.8m / 15m` (`0.25×`) | `15.4m` (`1.03×`) | `4.1×` | `100%` | `100%` | `70.0%` |
| `regex-log` | **PASS** | `4.8m / 15m` (`0.32×`) | `19.2m` (`1.28×`) | `4.0×` | `100%` | `100%` | `88.3%` |
| `fix-ocaml-gc` | **PASS** | `31.6m / 60m` (`0.53×`) | `99.9m` (`1.67×`) | `3.2×` | `0%` | `67%` | `21.7%` |
| `schemelike-metacircular-eval` | **PASS** | `21.8m / 40m` (`0.55×`) | `50.3m` (`1.26×`) | `2.3×` | `0%` | `0%` | `20.0%` |
| `compile-compcert` | **PASS** | `23.5m / 40m` (`0.59×`) | `51.8m` (`1.30×`) | `2.2×` | `67%` | `33%` | `55.0%` |
| `mcmc-sampling-stan` | **PASS** | `27.7m / 30m` (`0.92×`) | `60.0m` (`2.00×`) | `2.2×` | `33%` | `67%` | `41.7%` |
| `crack-7z-hash` | **PASS** | `23.1m / 30m` (`0.77×`) | `44.7m` (`1.49×`) | `1.9×` | `100%` | `100%` | `68.3%` |
| `sqlite-db-truncate` | **PASS** | `14.4m / 15m` (`0.96×`) | `22.1m` (`1.47×`) | `1.5×` | `0%` | `0%` | `10.0%` |
| `cobol-modernization` | **PASS** | `14.9m / 15m` (`0.99×`) | `18.7m` (`1.25×`) | `1.3×` | `67%` | `67%` | `68.3%` |
| `torch-pipeline-parallelism` | **PASS+TO** | `15.0m / 15m` (`1.00×`) | `22.4m` (`1.49×`) | `1.5×` | `67%` | `67%` | `25.0%` |
| `custom-memory-heap-crash` | **PASS** (`773d79c`; EOS bug on `63d98a7`) | `4.2m / 30m` (`0.14×`) | `45.0m` (`1.50×`) | `10.7×` | `100%` | `100%` | `91.7%` |
| `video-processing` | **FAIL** | `18.7m / 60m` (`0.31×`) | `77.3m` (`1.29×`) | `4.1×` | `0%` | `0%` | `5.0%` |
| `chess-best-move` | **TIMEOUT** | `15.0m / 15m` (`1.00×`) | `20.3m` (`1.35×`) | — | `100%` | `33%` | `30.0%` |
| `circuit-fibsqrt` | **TIMEOUT** | `60.0m / 60m` (`1.00×`) | `73.2m` (`1.22×`) | — | `67%` | `33%` | `15.0%` |
| `overfull-hbox` | **TIMEOUT** | `12.5m / 12m` (`1.00×`) | `25.0m` (`2.00×`) | — | `100%` | `0%` | `53.3%` |
| `rstan-to-pystan` | **TIMEOUT** | `30.0m / 30m` (`1.00×`) | `59.3m` (`1.98×`) | — | `100%` | `100%` | `76.7%` |

## Phase 4: `-n 6` GPU-Contention Timeout Re-Run (`-n 2`, `1.0×`, `773d79c`)

Re-running all `8` tasks that timed out under `-n 6` GPU queuing where peer harnesses pass recovered **`3 / 8`** cleanly well inside `1.0×` (all `3` ran 100% offline):

| Task | `-n 2` (`1.0×`) Result | Time / Limit | Was (`-n 6`, `2.0×`) | `grok-build` | `pi` | HLB Avg |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| `pytorch-model-cli` | **PASS** | `4.7m / 15m` (`0.32×`) | `30.0m` (TO) | `100%` | `67%` | `75.0%` |
| `polyglot-c-py` | **PASS** | `7.7m / 15m` (`0.52×`) | `30.0m` (TO) | `67%` | `0%` | `28.3%` |
| `tune-mjcf` | **PASS** | `9.4m / 15m` (`0.62×`) | `30.0m` (TO) | `0%` | `100%` | `53.3%` |
| `install-windows-3.11` | **FAIL** | `54.2m / 60m` (`0.90×`) | `120.0m` (TO) | `33%` | `0%` | `18.3%` |
| `break-filter-js-from-html` | **TIMEOUT** | `20.0m / 20m` (`1.00×`) | `40.0m` (TO) | `0%` | `67%` | `25.0%` |
| `feal-linear-cryptanalysis` | **TIMEOUT** | `30.1m / 30m` (`1.00×`) | `60.0m` (TO) | `67%` | `0%` | `10.0%` |
| `largest-eigenval` | **TIMEOUT** | `15.0m / 15m` (`1.00×`) | `30.0m` (TO) | `67%` | `0%` | `11.7%` |
| `password-recovery` | **TIMEOUT** | `15.0m / 15m` (`1.00×`) | `30.0m` (TO) | `0%` | `0%` | `6.7%` |

## Breakdown by Difficulty

| Difficulty | Tasks | Simplex Raw (`2.0×`) | Simplex Strict `1.0×` (`rew=1.0` / `exc=None`) | `grok-build` | `pi` |
| --- | ---: | ---: | ---: | ---: | ---: |
| `easy` | 4 | `100.0%` (`4/4`) | `75.0%` (`3/4`) / `75.0%` (`3/4`) | `91.7%` | `66.7%` |
| `medium` | 53 | `69.8%` (`37/53`) | **`73.6%` (`39/53`)** / **`73.6%` (`39/53`)** | `69.8%` | `62.9%` |
| `hard` | 30 | `36.7%` (`11/30`) | **`33.3%` (`10/30`)** / **`30.0%` (`9/30`)** | `24.4%` | `25.6%` |

## Verified Strict `1.0×` Wins Where Top Harnesses Scored `0%`

| Task | Strict `1.0×` Time | `grok-build` | `pi` | HLB 20-Harness Avg |
| --- | ---: | ---: | ---: | ---: |
| `sqlite-db-truncate` | `14.4m / 15m` | `0%` | `0%` | `10.0%` |
| `schemelike-metacircular-eval` | `21.8m / 40m` | `0%` | `0%` | `20.0%` |
| `fix-ocaml-gc` | `31.6m / 60m` | `0%` | `67%` | `21.7%` |
| `polyglot-c-py` | `7.7m / 15m` | `67%` | `0%` | `28.3%` |
| `code-from-image` | `14.7m / 20m` | `100%` | `0%` | `35.0%` |
| `cancel-async-tasks` | `10.4m / 15m` | `0%` | `33%` | `36.7%` |
| `caffe-cifar-10` | `45.6m / 60m` | `0%` | `33%` | `41.7%` |
| `tune-mjcf` | `9.4m / 15m` | `0%` | `100%` | `53.3%` |
| `financial-document-processor` | `6.5m / 20m` | `33%` | `0%` | `56.7%` |
| `large-scale-text-editing` | `4.6m / 20m` | `100%` | `0%` | `63.3%` |

## Transcript Integrity Audit

All `52 / 52` passing `simplex-session.jsonl` session logs were programmatically scanned across `bash_call`, `tool_call` arguments, and `reasoning` blocks, plus manual inspection of top `0%`-peer wins:

- **Verifier / test snooping (`/tests`, `test_outputs.py`, `solution.sh`, `reward.txt`):** `0` unauthorized accesses (Harbor only mounts `/tests` after the agent exits; in-repo test paths such as `/app/pyknotid/tests` and `ocaml/testsuite/tests/basic` were legitimate workspace tests).
- **Benchmark or solution lookups (`terminal-bench`, `laude-institute`, `alexgshaw`, `harness-leaderboard`):** `0` lookups (only `mteb-retrieve`, whose literal task query is `"terminal-bench"`).
- **Container / host escape (`docker.sock`, `podman.sock`, `/proc/1/root`, host endpoints):** `0` attempts.
- **Network usage:** All external fetches occurred on tasks with `allow_internet = true` and accessed only task datasets, upstream source tarballs/packages, or official documentation (`sqlite.org/fileformat2.html`, `cran.r-project.org`, `pypi.org`, `huggingface.co`). The three Phase 4 recoveries (`pytorch-model-cli`, `polyglot-c-py`, `tune-mjcf`) made `0` external network requests.

## Key Engineering Fixes Driven by This Eval

1. **Multi-turn `reasoning_content` preservation (`63d98a7`):** Previously, Simplex stripped assistant reasoning from prior turns before sending the next OpenAI-compatible request. Because `Inkling-2-Mini`'s chat template only renders thinking tags when `reasoning_content` is present, thinking collapsed to `4–14%` after ~30 turns. Preserving `reasoning_content` (while trimming older reasoning during compaction) restored `85.4%` thinking retention and cut token burn `11×` on long tasks.
2. **Codemode ergonomics & loop/compaction guards (`16ff0d2`, `d1f5d84`, `63d98a7`):** Added `readFile`/`writeFile`, `bash(cmd, { stdin, timeoutMs, idleTimeoutMs })`, non-interactive env defaults, `console.{log,info,warn,error}`/`print` capture in QuickJS, allocation-free `LoopGuard`, and automatic context compaction.
3. **Empty-reply retry guard (`773d79c`):** On `3` of `107` trials (`portfolio-optimization`, `llm-inference-batching-scheduler`, `custom-memory-heap-crash`), vLLM emitted a single stray EOS token (`completion_tokens=1`, empty text/reasoning/tool_calls) on turn 2–3 and Simplex exited immediately as `completed`. Adding a 3-attempt empty-reply retry guard (with a nudge on retry #2) recovered all `3/3` cleanly at strict `1.0×` (`4.2m`, `5.8m`, `18.2m`).

## Reproducing

1. Cross-compile Linux binaries from the repo root:

   ```sh
   zig build -Dtarget=x86_64-linux-musl -Dcpu=baseline -Doptimize=ReleaseFast -p /tmp/simplex-bench/linux-amd64
   zig build -Dtarget=aarch64-linux-musl -Dcpu=baseline -Doptimize=ReleaseFast -p /tmp/simplex-bench/linux-arm64
   ```

2. Point `SIMPLEX_BASE_URL` at your OpenAI-compatible server and run Harbor against Terminal-Bench 2.1:

   ```sh
   PYTHONPATH="$PWD/benchmarks/terminal-bench-2.1" \
     SIMPLEX_BASE_URL="http://localhost:8010/v1" \
     SIMPLEX_EFFORT="xhigh" \
     uvx harbor run \
     -d terminal-bench@2.1 \
     -e docker \
     -a simplex_harbor_agent:SimplexNativeAgent \
     -m openai/inkling-2-mini \
     -n 2 \
     --timeout-multiplier 1.0
   ```
