# simplex architecture

The proposed design uses one Zig process to host the terminal chat, the agent loop, an embedded QuickJS runtime, and a purpose-built append-only event log. The terminal is the entry point. The model runs behind a configurable HTTP endpoint. Codemode exposes two tools, `bash` and `recall`. See the [project vision](../VISION.md).

## Architecture invariants

- **The chat model drives the agent loop directly.** At each step the configured model either answers the user or submits a codemode block. Zig durably records each accepted model reply before acting on it. Replay reads those recorded replies and their outcomes without invoking the model or running the tools again.
- **An acknowledged append is durable.** One writer per workspace assigns event offsets in append order. `append(event)` returns success only after writing the complete record and completing the platform’s durable flush, including any directory updates needed to make a newly created log recoverable. A write or flush error propagates to the caller.
- **Recovery preserves order.** After a crash or power loss, every acknowledged event is recoverable at its original offset. An interrupted final append leaves the earlier records intact. Recovery discards an incomplete tail before accepting new appends. Corruption within the log stops recovery with an error. A complete event can survive even if its caller never received the acknowledgment.
- **Bash execution is bracketed by durable events.** The agent acknowledges the call record before starting the command and acknowledges its linked result record before returning the result to codemode. On recovery, a call without a result has an unknown outcome. The command may already have changed the workspace. Recovery surfaces the call for inspection and never automatically retries it.
- **Search indexes are rebuildable.** The log is the source of truth. An index can lag or be rebuilt from recorded events without changing their offsets or delaying append acknowledgment.

## Chat model and embeddings

The chat model selected for the session receives the current conversation, including any previous codemode result, and returns either a final answer or a `<codemode>` block. Store each accepted model reply with the model name, reply kind, and exact reply text. Link each code execution result to the offset of the reply that requested it.

Send plain text messages to an OpenAI-compatible `POST /v1/chat/completions` endpoint. Configure the server’s base URL, including `/v1`, the model name it serves, and an optional bearer token. For example, a local Ollama server uses `http://localhost:11434/v1`. Both Ollama and vLLM support this interface. [Ollama compatibility](https://docs.ollama.com/api/openai-compatibility) · [vLLM compatibility](https://docs.vllm.ai/en/latest/serving/openai_compatible_server/)

For semantic search, send embedding requests to `/embeddings` under the same base URL. Configure the embedding model separately and allow its base URL to be overridden so chat and embeddings can run on different machines.

## Agent loop

1. When the user presses Enter, Zig appends the message to the event log and sends the current session’s conversation to the chat endpoint.
2. Zig requests a complete response with streaming disabled. A reply wrapped in `<codemode>` and `</codemode>` requests execution. Once a final answer is durable, Zig displays it in one update using the default [CodeShape prose layout](codeshape.md). Code examples keep their original formatting. Malformed requests receive a correction message.
3. Zig executes the block as a function body in a fresh QuickJS context. The code can call either tool, inspect its result, branch, and call another tool in the same execution. Zig sends the block’s return value or execution error back to the model. For example, a block can read a long build log and return just the first error.
4. The loop continues until the model answers. The terminal handles one turn at a time. Ctrl-C cancels active work, including the running shell process group. After 16 consecutive code executions in one turn, Zig returns control to the user.

## Tools

Both tools are synchronous from JavaScript. Zig owns the subprocesses, HTTP requests, and storage.

| Call | Behavior |
| --- | --- |
| `bash(command)` | Run `bash -c` in the workspace with the invoking user’s permissions. Each call starts a fresh shell and returns `{exitCode, stdout, stderr}`. The block can inspect a nonzero exit code and decide what to do next. |
| `recall(query, limit = 5)` | Search earlier events in this workspace by meaning. Return the closest matches with their event IDs, kinds, and text. |

## Event log and recall

Keep one log file per workspace under the Git-ignored `.simplex/` directory. Each launch starts a new session. Write length-delimited, checksummed records for user messages, model replies, code executions, tool calls, and results. Store full event text independently of the terminal’s display buffers. On open, scan the records to map event offsets to file positions and group them by session for replay.

Index events when `recall` runs. Batch-embed previously unindexed user messages, final answers, and Bash results. Cache their vectors by event offset and embedding model. Embed the query with the same model, rank cached vectors by cosine similarity, and fetch the matching records by offset. Recall results are excluded from indexing so retrieving an event repeatedly does not duplicate its text in later searches.

The first search after a long session pays the cost of embedding new events. Ordinary turns can append events without waiting for embeddings or running a background worker. If the embedding server is unavailable, `recall` returns a tool error and the event log remains usable.

## Verification

- With a scripted model, return a codemode block and then an answer. Verify the recorded reply and the link from the execution to that reply. Replay with the endpoint offline and verify the same history appears without repeating the command. If the reply append fails, verify the block never starts.
- Inject write and flush failures and verify that append never reports success. Interrupt a final record, reopen the log, and verify that all previously acknowledged records replay in order at their original offsets. Corrupt a middle record and verify that recovery reports the error.
- Fail the Bash call append and verify that the command never starts. Then interrupt a command after its side effect and before its result is recorded. Verify that restart surfaces the unknown outcome and leaves the command unexecuted on replay.
- Delete the embedding cache, rebuild it through recall, and verify that matches still resolve to the original event offsets.
- Drive a plain reply and a multi-step turn through the terminal with a scripted model endpoint. Verify that the completed answer appears with CodeShape prose and a verbatim Bash example.
- Run a block that branches on a failed command. Verify that the model receives the selected return value and that the log retains the full tool result.
- Start a new session and recall an event from the previous one. Check workspace isolation, reuse of cached embeddings, and recovery after an embedding request fails.
- Cancel a long-running command. Verify that its child processes exit and the terminal accepts another message.
- Run a complete turn against a self-hosted chat model and embedding model, including a recall call.
