# Assistant Daemon & Multi-Surface Architecture

Simplex Assistant is designed as a **single-owner background daemon** per state directory (`~/.simplex/assistant` or `--assistant-dir <dir>`) that any number of local or remote surfaces can attach to simultaneously.

Building directly on E3's `control.sock` (`src/assistant/control_socket.zig`) and `scheduler.lock` (`src/assistant/store.zig`), this architecture separates durable Assistant ownership from interactive UI rendering: closing a terminal detaches a surface without interrupting an active foreground turn or running background delegations.

---

## 1. Single-Owner Invariant

Exactly one `AssistantDaemon` process per `<assistant_dir>` owns all mutable Assistant state:

| Resource | Owner | Enforcement |
| --- | --- | --- |
| `scheduler.lock` | Single `AssistantDaemon` | Exclusive non-blocking `flock` acquired via `Store.openScheduler` (`0600`). |
| `delegations.jsonl` | Single `AssistantDaemon` | Only the lock owner mutates delegations, runs worker pools, and ticks wakes. |
| Foreground `Session` + `TurnWorker` + `AcpClient` | Single `AssistantDaemon` | Single foreground conversation stream shared across all attached surfaces. |
| `control.sock` | Single `AssistantDaemon` | Unix domain socket (`0600`) bound only after `scheduler.lock` succeeds, tagged with daemon `pid` and monotonic startup `epoch`. |

### Startup Rules

1. **Headless daemon (`simplex-agent assistant daemon`):**
   - Acquires `scheduler.lock` exclusively via `AssistantRunner.initScheduler`.
   - If another Assistant or daemon already holds `scheduler.lock`, startup fails cleanly with exit code `1` and a diagnostic pointing to `simplex-agent assistant status` / `stop`. It never steals the lock, mutates `delegations.jsonl`, or unlinks the live owner's `control.sock`.
   - Once the lock is held, it unlinks any stale `control.sock` from a previous crashed owner, binds a fresh `0600` `control.sock`, starts `AssistantRunner` workers + scheduler + `SurfaceHub`, and runs until `SIGINT`, `SIGTERM`, or a `shutdown` RPC.
2. **Interactive launch (`simplex-agent assistant`, completed in D2):**
   - Probes `control.sock` first. If a live daemon answers, the process attaches as a thin surface instead of starting a second Assistant.
   - If no daemon is running, it spawns the daemon (or claims `scheduler.lock` cleanly) and attaches to it.
3. **CLI control commands (`status`, `trigger`, `approve`, `cancel`, `stop`):**
   - Connect directly to `control.sock` as short-lived one-shot NDJSON clients.

---

## 2. Real-Time Multi-Surface Protocol over `control.sock`

All traffic on `control.sock` uses newline-delimited JSON (NDJSON, max 256 KiB per request line, max 1 MiB per response line) over a local `0600` Unix domain socket.

### Backward-Compatible E3 Operations (One-Shot RPC)

Existing CLI callers remain 100% compatible without changes:

- `{"op":"status"}` — returns delegation counts, active job list, and scheduler ownership.
- `{"op":"trigger","goal":"...", ...}` — wakes a target Space/path with strictly advisory authority and `readonly`/`worktree` isolation.
- `{"op":"approve","id":"...","answer":"...","rev":N}` — answers a `needs_you` blocker with optimistic revision check.
- `{"op":"cancel","id":"..."}` — cancels an active delegation.

### Multi-Surface Operations

#### `subscribe` (Long-Lived Event Stream)

Opens a persistent server-to-client NDJSON event stream for an attached surface:

```json
{"op":"subscribe","client_id":"rex-pane-1"}
```

1. **Atomic initial `snapshot`:** Under the `SurfaceHub` lock, the daemon registers the subscriber and immediately enqueues a full `snapshot` frame at sequence `seq`:
   ```json
   {
     "type": "snapshot",
     "seq": 12,
     "daemon": { "pid": 48210, "epoch": 1733595840000, "scheduler_owner": true, "assistant_dir": "/Users/alice/.simplex/assistant" },
     "model": "openai/gpt-5",
     "effort": "medium",
     "turn": { "busy": false, "phase": "idle", "streaming_text": "", "streaming_reasoning": "" },
     "entries": [
       { "id": 1, "role": "user", "text": "Summarize open delegations", "ts_ms": 1733595841000 }
     ],
     "work": { "counts": { "outstanding": 1, "...": 0 }, "jobs": [ "..." ] },
     "draft": { "text": "", "cursor": 0, "rev": 3, "origin_client_id": "rex-pane-1" },
     "deepen": { "available": true, "running": false, "activity": null, "tool_count": 0, "can_undo": false, "draft_rev": 3, "origin_client_id": "" }
   }
   ```
   Because registration and snapshot capture happen atomically under the same mutex, the subscriber is guaranteed to receive every delta with `seq' > snapshot.seq` in order, with no gaps and no duplicates.

2. **Real-time delta frames:** Every subsequent frame pushed on the stream carries a `type` and strictly increasing `seq`:
   - `entry_append`: `{"type":"entry_append","seq":N,"entry":{"id":I,"role":"user|assistant|system|notice","text":"...","ts_ms":T}}`
   - `stream_delta`: `{"type":"stream_delta","seq":N,"channel":"text|reasoning","delta":"...","reset":false}`
   - `turn_state`: `{"type":"turn_state","seq":N,"busy":true,"phase":"thinking|streaming|running_tools|idle","model":"...","effort":"..."}`
   - `work_update`: `{"type":"work_update","seq":N,"counts":{...},"jobs":[...]}`
   - `draft_update`: `{"type":"draft_update","seq":N,"text":"...","cursor":C,"rev":R,"origin_client_id":"..."}`
   - `deepen_state`: carries the same fields as `snapshot.deepen`, plus `type` and `seq`; the rewritten text arrives via `draft_update`.
   - `notice`: `{"type":"notice","seq":N,"text":"..."}`

3. **Backpressure and slow-client isolation:**
   - All subscriber sockets are non-blocking (`O_NONBLOCK`, `SO_NOSIGPIPE` / `MSG_NOSIGNAL`) and serviced by a single dedicated poll-based pump thread in `SurfaceHub`.
   - Each subscriber has a bounded outbound queue (256 frames / 2 MiB max). If a slow or stalled client fills its queue or disconnects, the daemon evicts and closes only that subscriber—never blocking the daemon, worker pool, or healthy surfaces.
   - Subscribers may send mutating operations (`draft_update`, `submit`, `cancel_turn`, and the deepen operations below) either over short-lived one-shot `control.sock` connections or inline over their open `subscribe` stream.

#### `draft_update` (Shared Live Composer Synchronization)

Synchronizes composer text and cursor position across all attached surfaces in near real time:

```json
{"op":"draft_update","text":"hello from laptop","cursor":17,"base_rev":0,"client_id":"laptop"}
```

- **Monotonic revision + echo suppression:** Each accepted update increments `draft.rev` and records `origin_client_id`. The daemon broadcasts a `draft_update` event to all subscribers. Each surface ignores echoed events where `origin_client_id == self.client_id && rev <= self.local_rev`, preventing typing feedback loops.
- **LWW & optimistic revision:** When `base_rev` is omitted (or `>= current rev`), last-write-wins accepts the update. When `base_rev < current rev`, the daemon rejects the stale write (`"accepted":false`) and returns the current canonical `{text, cursor, rev, origin_client_id}` so the surface reconciles cleanly without clobbering newer input.

#### Draft deepening

| Operation | Effect on the shared composer |
| --- | --- |
| `deepen_start` (`text`, optional `base_rev`, `client_id`) | Start one read-only rewrite while the foreground is idle. A conflicting stale draft from another client is rejected. |
| `deepen_cancel` (optional `client_id`) | Stop the rewrite without submitting or replacing the draft. |
| `deepen_undo` (optional `base_rev`, `client_id`) | Restore the original draft when `can_undo` is true. If supplied, `base_rev` must match the current revision. |

`SurfaceHub` captures `draft_rev` at start and applies the rewrite only if the shared draft still has that revision. A newer draft is never overwritten by a late result. Editing the rewritten text or submitting it clears undo.

#### `submit` (Foreground Prompt / Slash Command Dispatch)

Submits a user prompt or slash command from any attached surface into the single foreground turn loop:

```json
{"op":"submit","text":"check the CI failures","client_id":"phone"}
```

- Atomically clears the shared composer draft (`text=""`, `cursor=0`, `rev += 1`) and appends a `user` transcript entry under the `SurfaceHub` lock.
- Broadcasts `draft_update` (cleared draft) followed by `entry_append` in strict `seq` order to all subscribers.
- Invokes the daemon's foreground submit callback outside the hub lock (handling `/shutdown` as a clean daemon stop).
- Returns `{"ok":true,"op":"submit","accepted":true,"seq":N,"draft_rev":R,"entry_id":I}`.

#### `cancel_turn`

Cancels the active foreground turn from any attached surface:

```json
{"op":"cancel_turn","client_id":"rex-pane-2"}
```

- Invokes the foreground turn cancellation callback, clears active streaming buffers, resets `turn` state to `idle`, and broadcasts `turn_state` to all subscribers.

#### `shutdown`

Requests graceful daemon termination:

```json
{"op":"shutdown"}
```

- Broadcasts a `notice` frame to subscribers, sends `{"ok":true,"op":"shutdown","pid":P,"epoch":E}` back to the caller, then wakes the daemon's shutdown loop to flush/close subscribers, stop workers cleanly, write the clean shutdown marker to `delegations.jsonl`, unlink `control.sock`, and release `scheduler.lock`.

### Detach vs. Stop Semantics

- **Detach:** Closing a TUI surface (dropping its `subscribe` socket) removes only that subscriber from `SurfaceHub`. The daemon process, active foreground turn, and all running background delegations stay alive.
- **Stop:** Only an explicit `simplex-agent assistant stop` (or `/shutdown` / `SIGINT` / `SIGTERM` sent to the daemon process) stops the daemon cleanly.

---

## 3. Phased Implementation Roadmap (D1–D4)

| Phase | Scope | Status |
| --- | --- | --- |
| **D1** | Architecture spec (`docs/assistant-daemon.md`); `SurfaceHub` (`src/assistant/daemon_hub.zig`) with canonical snapshot state, bounded non-blocking subscriber queues, and `subscribe` / `snapshot` / `draft_update` / `submit` / `cancel_turn` / `shutdown` over `control.sock`; headless `simplex-agent assistant daemon` (enforcing exclusive `scheduler.lock`) and `simplex-agent assistant stop`. | **Implemented in this PR** |
| **D2** | Thin TUI attach mode: `simplex-agent assistant` auto-attaches to an existing daemon over `control.sock` or auto-spawns the daemon if none is running. Multiple terminals/Rex panes mirror transcript, live streaming tokens, Work rail updates, and shared composer drafts in near real time. | Planned |
| **D3** | Graceful binary upgrade / daemon handoff: detect a newer `simplex-agent` binary, drain active turns/workers at an idle boundary, transfer or restart the daemon cleanly, and let attached surfaces auto-reconnect via `snapshot` without losing context. | Planned |
| **D4** | Optional authenticated WebSocket/HTTP bridge over Tailscale so mobile and web surfaces attach to the same local `SurfaceHub` over `control.sock` with zero duplicate Assistant logic. | Planned |
