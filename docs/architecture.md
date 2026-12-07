# simplex architecture

Simplex uses a single Zig process to host the terminal UI, the agent loop, an embedded QuickJS codemode runtime, lazy MCP discovery, cross-repo Assistant orchestration, and a purpose-built append-only CRC32 event journal. The terminal is the entry point; models run behind configurable providers, see two structured tools (`codemode` and `park`), and execute workspace actions exclusively through QuickJS host APIs. See the [project vision](../VISION.md).

## Architecture invariants

- **The chat model drives the agent loop directly.** At each step the configured model either answers the user or calls a structured tool (`codemode` or `park`). Only structured tool calls can request execution; assistant prose cannot. Zig durably records each accepted model reply before acting on it. Replay reads those recorded replies and their outcomes without invoking the model or running tools again.
- **An acknowledged append is durable.** Each session owns one append-only JSONL file (`.simplex/sessions/<uuidv7>.jsonl`) with an exclusive writer lock, so multiple sessions can run concurrently in the same workspace without contention. `append(event)` returns success only after writing the complete checksummed JSON line and completing the platform's durable flush, including any directory updates needed to make a newly created log recoverable. A write or flush error propagates to the caller.
- **Recovery preserves order.** After a crash or power loss, every acknowledged event is recoverable at its original byte offset. An interrupted final append (missing its trailing `\n`) leaves earlier records intact and is truncated before accepting new appends. Corruption within any terminated record (bad CRC32, malformed JSON, or invalid causal link) stops recovery with an error. A complete event can survive even if its caller never received the acknowledgment.
- **Tool execution is bracketed by durable events and captured losslessly.** The agent acknowledges call records (`bash_call`, `mcp_call`, `recall_call`) before starting execution and acknowledges their linked result records before returning results. Outputs larger than 32 KiB or containing non-UTF-8 bytes are spilled losslessly to content-addressed files under `.simplex/blobs/<sha256>` while keeping inline JSON previews valid UTF-8 and bounded to 32 KiB. On recovery, a call without a result in an inactive session has an unknown outcome. Recovery reports the session ID and original call offset for inspection and never automatically retries it.
- **Search indexes are rebuildable.** Raw per-session JSONL logs and `.simplex/blobs/` are the source of truth with zero write-time summarization or compression. Any index can lag or be rebuilt from recorded events without changing their offsets or delaying append acknowledgment.

## Providers and execution backends

Simplex supports four provider backends through a unified `provider/model` selection model (`src/providers/provider.zig`):

| Provider | Backend | Transport / Auth |
| --- | --- | --- |
| `bedrock` | `src/providers/bedrock_provider.zig` | Amazon Bedrock Runtime (`ConverseStream`) and Bedrock Mantle (OpenAI-compatible open-weight models) merged in `/models`. Uses `AWS_BEARER_TOKEN_BEDROCK` or AWS IAM/CLI credentials via SigV4. |
| `openai` | `src/providers/openai_compat.zig` | OpenAI API and OpenAI-compatible HTTP servers (vLLM, Ollama, OpenRouter, etc.) via `POST /v1/chat/completions`. [Ollama compatibility](https://docs.ollama.com/api/openai-compatibility) · [vLLM compatibility](https://docs.vllm.ai/en/latest/serving/openai_compatible_server/) |
| `chatgpt` | `src/providers/chatgpt_provider.zig` + `chatgpt_oauth.zig` | ChatGPT OAuth Responses adapter (`simplex-agent login` / `/login`). |
| `agy` | `src/acp/` + `src/assistant/acp_worker.zig` | External ACP agent frontend routing execution through `simplex-agent mcp serve`; also supported as Assistant delegated workers on `shared`, `readonly`, and `worktree` boundaries. |

For optional semantic hybrid boost in `recall()`, embedding requests go to `/embeddings` with configurable model and base URL. Lexical and structured recall over raw JSONL logs works offline with no embedding server.

## Model-facing tools & agent loop

The chat model receives the conversation history and two tool definitions (`src/agent/tools.zig`):

| Tool | Purpose |
| --- | --- |
| `codemode` | Executes a JavaScript function body (`{ "code": "<JS source>" }`) in a fresh QuickJS sandbox with controlled host globals. |
| `park` | Records a short status note or parks follow-up context without running side effects. |

Turn execution (`src/agent/turn_worker.zig` + `src/agent/turn_policy.zig`):

1. When the user submits a prompt, Zig appends it to the event log and sends the conversation to the active provider.
2. Wait for the provider's complete reply before validating or dispatching tool calls; streaming deltas assemble incrementally and display prose with [CodeShape](codeshape.md), never executing assistant text or fenced code blocks.
3. Validate the full call batch before executing any script. Reject unknown tool names or malformed arguments without side effects.
4. Zig records the accepted reply, then runs `code` in a fresh QuickJS context (`src/quickjs/qjs_shim.c`, `src/agent/codemode.zig`). The sandbox has no direct filesystem or network access; all effects cross Zig host boundaries. Persist the return value or execution error before sending the tool result under the original call ID.
5. `src/agent/turn_policy.zig` enforces the allocation-free [LoopGuard](loop-guard.md) (1-cycle repeats, 2-cycle oscillations, JS error streaks), proactive/overflow history compaction, and empty-reply retries without imposing a fixed step cap in interactive mode.
6. The terminal handles one foreground turn at a time; `Ctrl-C` cancels active work, including any running shell process groups. In [Assistant mode](assistant-mode.md), long-running work runs concurrently in isolated background workers.

## QuickJS host functions

Scripts run as async function bodies inside QuickJS. Async host functions return Promises and support concurrent execution via `Promise.all` with synchronized journal appends; synchronous host functions return values directly.

| Call | Sync / Async | Behavior |
| --- | --- | --- |
| `bash(command, opts?)` | Async | Run `bash -c` in the attached workspace/runtime. Supports `{ background, waitMs, timeoutMs, idleTimeoutMs, stdin }`. Returns `{ exitCode, stdout, stderr, stdoutBytes, stderrBytes, stdoutTruncated, stderrTruncated, stdoutBlob?, stderrBlob? }` (or `{ jobId, ... }` when backgrounded). Outputs > 32 KiB or non-UTF-8 spill losslessly to `.simplex/blobs/<sha256>`. |
| `jobs.{list, status, tail, send, kill}` | Sync | Inspect, stream tail output from, send stdin to, or terminate turn-scoped background shell jobs started via `bash(..., { background: true })`. |
| `readFile(path)` / `writeFile(path, content)` | Sync | Direct UTF-8 file read/write routed through the active workspace, container, or remote SSH `ToolContext` without shell escaping. |
| `recall(query, limit = 5, opts?)` | Async | Search earlier workspace session events with code-aware BM25 + structured filters (`lineage_root_id`, etc.) and optional hybrid embeddings. |
| `mcp.{servers, search, describe, call, resources, readResource}` | Async | Lazy MCP server, tool, and resource discovery/invocation without bloating the prompt schema. See [MCP integration](mcp.md). |
| `delegate.*` *(Assistant mode)* | Sync | Foreground and worker orchestration API: `models`, `start`, `wake`, `wakeNow`, `snooze`, `handoff`, `list`, `open`, `steer`, `answer`, `done`, `cancel`, `status`, `progress`, `split`, `question`, `finish`. See [Assistant & Isolation Boundaries](assistant-and-isolation.md) and [Scheduled Wakes & Backpressure Gates](wakes-and-loops.md). |

### Why `readFile` and `writeFile` made the cut

`readFile(path)` and `writeFile(path, content)` are intentionally **sandbox host helpers inside `codemode`**, not separate LLM tool schemas. They keep the top-level tool surface minimal while solving a real reliability failure observed during Terminal-Bench 2.1: writing multi-line source code or JSON via `bash("cat << 'EOF' ...")` inside a JSON-escaped JavaScript string introduces triple-escaping and shell-interpolation bugs. Routing file reads and writes directly through Zig file I/O (or through the active container / remote SSH `ToolContext`) writes exact bytes, creates parent directories automatically, and avoids fragile shell-escaping bugs.

## Event log, fork recovery, and recall

Each session writes one append-only JSONL file under `.simplex/sessions/<uuidv7>.jsonl` with content-addressed lossless blobs under `.simplex/blobs/<sha256>`. Every line is a valid UTF-8 JSON object prefixed with `"crc32"` (`schema_version = 3`), making logs directly inspectable with `rg`, `jq`, or Python while enforcing end-to-end CRC32 verification.

- **`src/journal/record_codec.zig`** encodes, CRC32-verifies, and streaming-scans JSONL records (up to 64 MiB payload, 128 KiB read chunks).
- **`src/journal/event_log.zig`** manages per-session exclusive writer locks, durable flushes, `needs_recovery` error gating, and `workspaceUnknownBashCalls` startup probing across inactive peer sessions.
- **`src/journal/fork.zig`** loads the latest session snapshot (`loadLatestSessionFork`) to reconstruct prior conversation context cleanly when forking or resuming.
- **`src/journal/recall.zig`** implements Bitter-Lesson-native retrieval over `.simplex/sessions/*.jsonl` with zero write-time summarization: code-aware lexical BM25 (splitting `camelCase` and `snake_case`), structured filters (`session_id`, `exclude_session_id`, `kind`, `git_branch`, `after_ms`, `before_ms`), strict abstention on misses, and full-fidelity zoom-in (`readWindow`, `readTurn`, `readBashOutput` resolving `.simplex/blobs/<sha256>`). Recall calls and results are excluded from indexing so retrieval never duplicates or poisons future searches. See [Recall efficiency](recall-efficiency.md).

## Module map

| Module / Directory | Responsibility |
| --- | --- |
| `src/main.zig`, `src/cli.zig`, `src/config.zig` | Entry point, CLI flags/subcommands (`assistant`, `assistant status|trigger|approve|cancel`, `wake`, `space`, `mcp serve`, `config`, `login`), layered config resolution (with global-only `assistant`, `remotes`, `providers`, `hooks`, `max_workers`). |
| `src/agent/turn_worker.zig`, `src/agent/turn_policy.zig` | Native turn loop, `LoopGuard`, proactive/overflow history compaction, empty-reply retries, `BlockStreamBuffer`. |
| `src/agent/codemode.zig`, `src/quickjs/qjs_shim.c` | Embedded QuickJS runtime, async/sync host dispatch, `bash`/`jobs`/`readFile`/`writeFile`/`recall`/`mcp`/`delegate` bindings. |
| `src/agent/bash.zig`, `src/agent/commands.zig`, `src/agent/tools.zig` | Shell runner + background `JobScope`, slash command registry, tool definitions. |
| `src/journal/event_log.zig`, `record_codec.zig`, `fork.zig`, `recall.zig`, `stats.zig` | Append-only CRC32 JSONL journal, streaming codec, latest-session fork loader, BM25/hybrid recall, and read-only session telemetry. |
| `src/assistant/store.zig`, `runner.zig`, `wake_types.zig`, `workflow_options.zig` | Cross-repo Assistant durable store (`delegations.jsonl`, schema v2/v3), worker scheduler, wake triggers, and option parsers. |
| `src/assistant/worker_context.zig` | Worker system prompt assembly, untrusted JSON framing for watch probes and external triggers, boundary and gate retry context formatting. |
| `src/assistant/isolation.zig`, `container_boundary.zig`, `container_tools.zig`, `remote_boundary.zig`, `tool_context.zig`, `concurrency.zig` | Isolation boundaries (`shared`, advisory `readonly`, `worktree`, `container`, `remote` SSH profiles), runtime-attached `ToolContext`, and per-lane worker concurrency. |
| `src/assistant/control_socket.zig`, `daemon_hub.zig`, `daemon_engine.zig`, `attach_client.zig`, `places.zig` | Owner-only `control.sock` daemon/multi-surface hub (`daemon`, `stop`, thin TUI auto-attach, `status`, advisory `trigger`, `approve`, `cancel`) and flat `spaces.json` Space registry. |
| `src/hooks.zig` | Global 6-event lifecycle hooks (`before_bash`, `before_write`, `before_mcp`, `after_tool`, `turn_end`, `needs_you`) with zero-fork matchers, bounded JSON-over-stdio, exit-2/JSON gating, and journal auditing. |
| `src/assistant/acp_worker.zig` | Bounded `agy` ACP worker execution for `shared`, `readonly`, and `worktree` boundaries with pinned model/effort and scoped MCP bridge. |
| `src/assistant/gates.zig`, `os_timer.zig` | Deterministic completion backpressure gates (executed inside the attached boundary) and OS wake timers (`launchd` / `systemd`). |
| `src/providers/`, `src/acp/` | Bedrock (`ConverseStream` + Mantle), OpenAI-compatible HTTP, ChatGPT OAuth Responses, model catalog, and ACP client/event bus. |
| `src/mcp/` | Lazy MCP manager, stdio/HTTP transports, tool schema cache, and `simplex-agent mcp serve` stdio server. |
| `src/codeshape/`, `src/tui/` | CodeShape clause-shaped prose renderer, syntax highlighting, TUI screen/composer, slash menu, Option D Work rail (`side_rail.zig`), and delegation inspector (`delegation_ui.zig`). |

## Related documentation

- [Assistant Mode](assistant-mode.md) — cross-repo foreground chat, Work rail, and transcript inspection
- [Assistant & Isolation Boundaries](assistant-and-isolation.md) — role-scoped `AGENTS.md`/`USER.md`, worktrees, container & remote SSH profiles, trust invariants, and ACP workers
- [Scheduled Wakes & Backpressure Gates](wakes-and-loops.md) — wake modes, fresh handoffs, completion gates, and OS timers
- [MCP Integration](mcp.md) — lazy MCP discovery inside `codemode` and `simplex-agent mcp serve`
- [Loop Guard](loop-guard.md) — repetition detection and compaction policy in `src/agent/turn_policy.zig`
- [Rex Reload](rex-reload.md) & [Rex Integration](rex-integration.md) — resilient in-place reload and split-pane file navigation in Rex

## Verification

- Scripted-model tests verify `codemode` call correlation, durable reply/execution/result linkage, offline replay, malformed call rejection, and verbatim prose rendering (including literal `<codemode>` tags).
- Crash-recovery tests inject write/flush failures, truncate interrupted tail lines, and verify preserved offsets, error detection on corrupt middle records, and non-retrying unknown-outcome surfacing for incomplete `bash_call` records.
- Assistant, isolation, worktree, container, remote SSH, control socket, ACP worker, backpressure gate, and OS wake CLI tests (`src/assistant/e2e_test.zig`, `src/wake_cli_test.zig`, and module unit tests) run under `zig build test`.
