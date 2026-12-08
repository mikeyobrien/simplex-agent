# Loop Guard Design

## Context & Empirical Evidence

Simplex intentionally removed its fixed `max_codemode_executions = 16` step cap so legitimate multi-step coding tasks are not cut short mid-flight. Across the 20 harnesses benchmarked on Terminal-Bench 2.1 (`thinkingmachines/Inkling-2-Mini`), successful trials average **44–58 model calls**, and hard tasks legitimately require 80–120+ steps. Likewise, `pi-agent-core` enforces no fixed step cap in interactive mode, relying on user steering and auto-compaction instead.

However, unbounded native `codemode` execution exposes a distinct failure mode when a model enters a **doom loop** — especially in headless (`-p`) or benchmark runs where no human is watching to press `Ctrl+C`. Two concrete traces from our live Terminal-Bench 2.1 sweep on `inkling-2-mini`:

| Task | Codemode Calls | Bash Calls | JS Errors | Input Tokens | Wall Time | Observed Degenerate Pattern |
| --- | ---: | ---: | ---: | ---: | ---: | --- |
| `bn-fit-modify` | 648 | 569 | 41 | 92.7M | 14.6 min | Repeated the exact same `python3 -c 'import csv,math; ...'` command **239 times** and a near-identical variant **198 times** (77% identical repeats) until crashing on context overflow. |
| `build-pmars` | 302 | 215 | 88 | 39.4M | 11.6 min | Alternated the same `sed -i` / `sed -n` commands **37–38 times** while burning **88 JS syntax errors** fighting nested JS→bash quoting. |

## Design Goals

1. **Zero fixed step cap by default** in interactive TUI mode (matching Pi). Never interrupt productive 50–150 step turns.
2. **Catch degenerate repetition early** (both 1-cycle identical repeats and 2-cycle `A → B → A → B` oscillations) before burning tens of millions of tokens.
3. **Zero false positives on legitimate polling or retries** where the command stays identical but the observed output changes (e.g., waiting for a build or test server).
4. **Nudge before abort.** Give the model a chance to recover with a concise, actionable hint before terminating the turn.
5. **Optional hard budget for headless/eval runs** (`--max-steps` / `SIMPLEX_MAX_STEPS`), defaulting to unlimited.
6. **Minimal state and zero heap churn.** Fixed-size stack ring buffer implemented in `src/agent/turn_policy.zig` and owned by `ActiveTurn.runLoop` (`src/agent/turn_worker.zig`).

## Architecture

Loop protection is split into two orthogonal layers: a **repetition guard** (always on in native turns) and an optional **step cap** (opt-in via CLI/env).

### Layer 1: Repetition & Error-Streak Guard (`LoopGuard`)

The allocation-free `LoopGuard`, `StepSig`, and `GuardAction` types—alongside proactive/overflow compaction and empty-reply retry policy—live in [src/agent/turn_policy.zig](../src/agent/turn_policy.zig) and are driven by `ActiveTurn.runLoop` in [src/agent/turn_worker.zig](../src/agent/turn_worker.zig).

#### Fingerprinting

After each `codemode` execution (or tool-call batch), compute two 64-bit hashes (`std.hash.Wyhash`):

- `call_hash`: hash of `(tool_name, normalized_arguments)` where normalization trims leading/trailing ASCII whitespace and collapses runs of spaces/newlines outside string literals (or simply trims + normalizes `\r\n` → `\n` for v1 so hashing is trivially deterministic and fast).
- `outcome_hash`: hash of `(failed, output_bytes)` (using the formatted `output_json` or `exec_res.value` + `exec_res.failed`).

A step signature is the pair `StepSig = struct { call_hash: u64, outcome_hash: u64 }`.

Why include `outcome_hash`?
- If a model runs `bash('tail -n 20 build.log')` 5 times while a build is making progress, `outcome_hash` changes each time → **not flagged**.
- If a model runs the exact same `python3 -c '...'` or `sed -i` and gets the exact same error/output every time, `(call_hash, outcome_hash)` is identical → **flagged immediately**.

#### Detection Rules

Maintain a fixed ring buffer of the last `window = 8` `StepSig` entries plus a `consecutive_js_errors: usize` counter:

1. **1-cycle identical repeat (`A, A, A, ...`):**
   - Count consecutive trailing entries matching the newest `StepSig`.
   - At `count == 3` (`repeat_nudge_threshold`): append a concise nudge field/note to the tool result returned to the model:
     > `[loop-guard] You have executed this exact call 3 times in a row with the identical result. Change your approach, inspect different state, or stop and report what is blocking you.`
   - At `count >= 6` (`repeat_abort_threshold`): terminate the turn cleanly and return a final assistant notice explaining that Simplex stopped a repeating loop after 6 identical attempts.

2. **2-cycle oscillation (`A, B, A, B, A, B`):**
   - Check whether the trailing entries alternate `sig[n-1] == sig[n-3] == sig[n-5]` and `sig[n-2] == sig[n-4] == sig[n-6]` with `sig[n-1] != sig[n-2]` (i.e., 3 full cycles = 6 calls).
   - At **2 full cycles (4 calls: `A, B, A, B`)**: append the loop-guard nudge (`"You are alternating between the same two calls with identical results..."`).
   - At **4 full cycles (8 calls: `A, B, A, B, A, B, A, B`)**: terminate the turn cleanly.

3. **Consecutive `codemode` JS/validation error streak:**
   - Increment `consecutive_js_errors` when `codemodeValidationError` fires or `exec_res.failed == true` (JS syntax/runtime error); reset to `0` on any successful `codemode` execution.
   - At `consecutive_js_errors == 3` (and every 3rd consecutive failure until abort): append a targeted quoting/execution hint to the error payload:
     > `[loop-guard] 3 consecutive JavaScript errors in codemode. Avoid nested quotes by using template literals, a single-quoted heredoc (<<'EOF'), or writing a small script file.`
   - At `consecutive_js_errors >= 8`: terminate the turn cleanly (prevents `build-pmars`-style 88-error spirals).

4. **Rejected tool calls (`recordInvalidCall`):**
   - A call rejected before it runs (unknown tool, batched calls, or codemode arguments that fail `parseCodemodeArguments`) counts toward `consecutive_js_errors` as above and also toward `consecutive_invalid_calls`.
   - The rejection names the reason (`invalid_json`, `not_an_object`, `unknown_key`, `missing_code`, `code_not_string`, `blank_code`, `reasoning_not_string`), the argument size in bytes, and a hint for that reason. For invalid JSON, the hint says a large file or script was probably cut off and should be written in smaller pieces.
   - From the 2nd rejected call in a row, the result carries the `[loop-guard]` invalid-call nudge in place of the JavaScript hint.
   - A background worker runs every call in a reply, so one reply can hold many rejected calls. A rejected call stops the job only when it is the first call of a reply, because only then has the model already been sent the earlier rejections. When the threshold is reached later in a reply, that call is rejected with the invalid-call nudge and the stop waits for the next reply. The foreground loop rejects a multi-call reply as a whole and counts it once.
   - When a background job stops on a rejected call and every error in the streak was a rejected call, its failure record reads `Stopped after repeated invalid tool calls (N in a row). Last rejection: <reason>; its arguments were <bytes> bytes.` When the streak also holds scripts that ran and failed, the record starts with the guard's own stop message for the rule that fired (for example `Stopped after 8 consecutive codemode JavaScript/validation errors without progress.`), followed by the same `Last rejection: ...` text.

5. **Cut-off replies (`recordTruncatedReply`):**
   - A reply whose tool call was cut off at the output token limit (`stop_reason == .max_tokens`) is answered with the truncation error and never run. It does not count toward the invalid-call or JavaScript-error streaks.
   - `consecutive_truncations` counts these replies. From the 2nd in a row, the first truncation error carries the `[loop-guard]` truncation nudge. On the 4th in a row, the turn or background job stops with `Stopped after 4 replies in a row were cut off at the output token limit (N tokens) ...`, which also tells the user how to raise the limit.
   - The streak resets when a reply's tool call arrives whole, whichever tool it names (a `codemode` call that runs, a `park` call, or a call rejected for another reason), and on `reset()`. A model that writes in chunks between cut-off replies is not stopped.

#### Reset Conditions

- **User steering / inbox drain:** whenever `drainInboxInto` injects a new user message mid-turn, call `loop_guard.reset()` so the user can redirect the agent without tripping stale counters.
- **Progress:** any `StepSig` that breaks the active 1-cycle or 2-cycle pattern resets the repetition streak.
- **New turn:** `LoopGuard` is scoped to a single turn (`runLoop`), never persisted across user prompts.

#### Pre-execution vs. Post-execution Check

- Nudges are attached **post-execution** to the tool result (so the journal still records the real `execution` / `execution_result` pair and the model sees why it was nudged in the exact tool output).
- Hard aborts trigger **post-execution** on the threshold call (6th identical repeat, 8th oscillating call, or 8th consecutive JS error) before starting another LLM round trip — saving the expensive next provider call and returning immediately.

### Layer 2: Optional `--max-steps` Budget

Add an optional step budget for headless (`-p`), CI, and benchmark invocations:

- **CLI flag** in `src/cli.zig` (`ChatFlags`): `--max-steps <N>` (positive integer; `0` or omitted = unlimited).
- **Env fallback**: `SIMPLEX_MAX_STEPS` (overridden by `--max-steps`).
- **Enforcement** in `ActiveTurn.runLoop` (`src/agent/turn_worker.zig`): compare `model_calls.*` against `self.max_steps` before issuing the next provider request.
  - When `model_calls.* == max_steps` and the model still emits tool calls (or before starting call `max_steps + 1`), stop the loop cleanly and return a deterministic stop message (`"Stopped after reaching --max-steps (N)."`).
- **Default**: `null` (unlimited) in both interactive TUI and `-p` unless explicitly set.

## Scope Boundaries & Non-Goals

- **ACP mode (`runAcpTurn`):** Not guarded here — in ACP mode, the remote agent (`agy acp`) owns the inner tool loop.
- **Auto-compaction:** Orthogonal to loop detection. Long *productive* sessions still need context compaction so they don't hit provider context limits; that belongs in a separate compaction design/task.
- **Semantic similarity / embedding loop detection:** Out of scope. Exact normalized `(call_hash, outcome_hash)` + 2-cycle detection + JS error streak covers both observed Terminal-Bench 2.1 failure modes in ~60 lines of deterministic Zig with zero external dependencies.

## Observability & Journal Impact

- Executed calls continue writing standard `execution` and `execution_result` records to `.simplex/sessions/<id>.jsonl`.
- The appended `[loop-guard]` hint appears inside the returned tool message so post-mortem inspection via `recall` or session JSONL shows exactly when and why the guard intervened.
- A loop-guard abort finishes the turn with a clear assistant-visible stop message (matching the existing `parking_limit_message` pattern in `src/agent/turn_worker.zig`), leaving the session cleanly resumable on the next user prompt.

## Verification Plan

All tests use scripted fake providers through `TurnWorker` (no real network or model calls):

1. **1-cycle nudge & recovery:** Fake provider emits the same `codemode` script 3 times returning identical output; assert the 3rd tool result includes the `[loop-guard]` nudge, the model pivots on step 4, and the turn completes normally.
2. **1-cycle hard abort:** Fake provider repeats the exact same `codemode` script indefinitely; assert the turn terminates cleanly at 6 calls with the loop-guard stop message instead of looping.
3. **2-cycle oscillation abort:** Fake provider alternates `A, B, A, B, ...` with identical outputs; assert nudge at cycle 2 (call 4) and clean abort at cycle 4 (call 8).
4. **No false positive on polling:** Fake provider runs the exact same `codemode` script 8 times while `stdout` changes on each call; assert zero nudges and normal completion.
5. **Consecutive JS error streak:** Fake provider emits malformed JS 3 times (triggers quoting hint) and 8 times (clean abort); assert recovery when step 4 succeeds.
6. **User steer resets guard:** Inject an inbox message after 2 identical repeats; assert the counter resets and the next identical call does not trigger a nudge.
7. **`--max-steps` CLI parsing & enforcement:** Verify `--max-steps 4` and `SIMPLEX_MAX_STEPS=4` stop a multi-step fake provider cleanly at 4 steps, while default `null` allows >16 distinct steps without stopping.
