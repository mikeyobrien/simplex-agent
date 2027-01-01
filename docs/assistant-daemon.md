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

### One-Shot RPC Operations

- `{"op":"status"}` — returns a one-line `summary`, delegation counts, open jobs, the daemon’s default model, and scheduler ownership.
- `{"op":"trigger","goal":"...", ...}` — wakes a target Space/path with strictly advisory authority. Isolation defaults to advisory `readonly` when omitted (unlike `delegate.start`, which defaults to `shared`). Pass `--isolation worktree` on the CLI or `"isolation":"worktree"` in the RPC for jobs that should edit or commit in a separate Git checkout. Optional `model` (exact `provider/id`) and `thinking` pin the worker selection for that job; see [worker model overrides](assistant-and-isolation.md#5-worker-model-inheritance--overrides). On acceptance the conversation transcript records a user-side `source: goal` row (default source: `external`), followed by the standard `Work #N` notice when the result is ready for review. The trigger does not submit a foreground prompt, clear the composer, or display the payload. The goal row survives a daemon restart and is not added to foreground model history. For retriable deliveries, send `idempotency_key` (CLI: `--idempotency-key`, 1–128 bytes) with a stable `source` (default `external`). Repeating the same request with the same source and key returns the existing job, including its current state. Reusing the key with a different request returns `idempotency_conflict`. Omitting the key always creates a new job.
- `{"op":"steer","id":"...","instruction":"...","rev":N}` — records an instruction on the existing job. The optional revision guards against stale edits.
- `{"op":"approve","id":"...","answer":"...","rev":N}` — answers a `needs_you` blocker with optimistic revision check.
- `{"op":"cancel","id":"..."}` — cancels an active delegation.
- `{"op":"wake_control","id":"dlg_1","action":"snooze","rev":0}` — `run_now`, `snooze` (optional `snooze_ms`) and `drop` accept the displayed wake revision, including zero. A mismatch returns `stale_revision` (HTTP 409 on `/api/wake`) without changing the wake. Refresh before choosing another action. Omitting `rev` or sending `null` retains the unguarded behavior for older callers.

### Reading status as an agent

`simplex-agent assistant status --json` counts every authorized, non-handled job once, including children. The `jobs` array uses each job's own state rather than folding a child's state into its parent's. Use the grouped counters for routing:

| Field | Meaning |
| --- | --- |
| `counts.active` | `running + queued + waiting`. Use `running` alone to count jobs currently running. |
| `counts.needs_human` | `needs_you + failed + contact_lost + paused + delivery_blocked - cancelled`. Cancelled jobs still appear in the raw `failed` count. |
| `counts.review_backlog` | `ready` jobs awaiting review or reporting; excludes results routed directly to another delegation. |
| `counts.scheduled` | Jobs armed for a future wake. |

The individual state counts are still available. `counts.outstanding` was removed from one-shot status because it mixed active work with finished work; existing subscribed work projections still use their root rollup. The top-level `model` (qualified `provider/model`) and `provider` describe the daemon's current default for new workers. Each job reports its own pinned selection (`model`, `provider`, and `reasoning_effort`), which may differ from that default or from a model mentioned in a blocker's text. Missing model/provider fields mean no selection was recorded (e.g. legacy jobs); they do not imply the current default.

### Requiring delivery from a worktree job

Declare the requirement at creation; the daemon does not infer delivery requirements or delivery failures from the goal or outcome text.

```sh
simplex-agent assistant trigger --cwd /path/to/repo --isolation worktree --expect pr --goal 'Commit the fix, push the managed branch, and open a draft PR'
```

The control RPC takes `"expect":"pr"`; codemode accepts `delegate.start({ goal, isolation: 'worktree', expect: 'pr' })`. Use `push` if no PR is required. At completion the daemon checks that the managed branch on `origin` points to the job's HEAD. For `pr` it also checks for a matching open PR (draft or ready) from that branch in the origin repository. This check does not enforce PR base, draft status, or body requirements. The daemon does not push or create PRs on the worker's behalf.

If either check fails or cannot be verified, the job settles as `delivery_blocked`, never `ready`, and counts under `needs_human`. Read `jobs[].delivery_status` for `push_unverified`, `pr_unverified`, or `verified`. Status includes the managed `branch` and recorded `commit` when available. Local changes and evidence remain available; fix the credentials or missing deliverable, then steer the job to retry. Jobs created without a declared requirement retain their existing completion behavior.

For example, if status shows `dlg_1` at revision 2 with `pr_unverified`, correct the missing PR and retry on the **same job**:

```sh
simplex-agent assistant status --json
# Open the missing PR from the job's managed branch, then use the id and rev you reviewed.
simplex-agent assistant steer dlg_1 "Recheck delivery against the open PR" --rev 2 --json
simplex-agent assistant status --json
```

Use the same `--assistant-dir DIR` on each command for a nondefault profile. The receipt’s `rev` is the recorded revision; `ack_rev` is the last revision acknowledged by the worker. Recording is not completion. If you get `stale_revision`, review status again before steering. Do not issue another `trigger`. Steering does not answer a pending question: use `assistant approve` with the current revision for that decision.

The checks use the daemon's Git and GitHub CLI environment, not the shell polling status. A daemon launched via SSH or a background service may not have the macOS login keychain or credential helper available. Before starting that daemon, check `gh auth status` and, in the repository, `GIT_TERMINAL_PROMPT=0 git ls-remote origin HEAD` from the same account and launch environment. These read-only checks do not prove permission to push or create a PR. Never put credentials in trigger payloads or job goals.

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
   - Subscribers may send mutating operations (`draft_update`, `submit`, `cancel_turn`, and the deepen operations below) either over short-lived one-shot `control.sock` connections or inline over their open `subscribe` stream. Trigger requests are supported only on one-shot local control connections, not on the subscribe stream or web WebSocket.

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
{"op":"submit","text":"check the CI failures","client_id":"phone","submission_id":"my-request-123"}
```

- Atomically clears the shared composer draft (`text=""`, `cursor=0`, `rev += 1`) and appends a `user` transcript entry under the `SurfaceHub` lock.
- Broadcasts `draft_update` (cleared draft) followed by `entry_append` in strict `seq` order to all subscribers.
- Enqueues the prompt or slash command for the daemon (handling `/shutdown` as a clean daemon stop).
- Returns `{"ok":true,"op":"submit","accepted":true,"seq":N,"draft_rev":R,"entry_id":I}`. With a nonempty `submission_id`, the daemon persists the receipt before dispatch. Retry with the same `client_id`, `submission_id`, text, and attachments to get the original receipt without another foreground turn or draft update. A different request for that caller and key returns `idempotency_conflict` (a `submit_nack` on a subscription). Omitted or empty `submission_id` remains unkeyed. An acceptance receipt is not a completion guarantee: the daemon does not replay interrupted foreground work on restart.

#### Model listing and selection

Model RPCs run on the engine thread. The five-second deadline is a **queue wait**, not an execution timeout: an expired or cancelled request that is still queued is removed without running. Once dequeued, the server waits for the operation's actual result, even past that deadline or during shutdown. A transport disconnect after dequeue does not undo the operation; reconnect and read the current model before retrying.

While the foreground is busy, attachment-free `/model` reports the current model and `/model <id>` is rejected just like a picker switch. Neither becomes provider input. Ordinary chat still follows the normal queue rules.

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

## 3. Web PWA: Connecting to a Remote Daemon over Loopback

The Assistant daemon includes an optional authenticated HTTP/WebSocket bridge (`src/assistant/web_server.zig`) serving a Progressive Web App (PWA) directly over the daemon's `SurfaceHub`.

### Recommended Security Posture

Keep the daemon bound to **loopback** (`127.0.0.1:8420`, the default for `simplex-agent assistant --web` and `simplex-agent assistant daemon --web`) rather than binding `0.0.0.0` directly on a LAN or public interface. Loopback binding ensures no unencrypted socket is exposed on external interfaces while letting SSH or Tailscale Serve handle transport encryption and access control.

**Enabling the Web bridge** (CLI flags or global-only config):

- **Interactive launch (spawns daemon if none is running):**
  ```sh
  simplex-agent assistant --web [--web-bind <addr>] [--web-port <port>] [--web-tailscale-auth]
  ```
- **Headless daemon (recommended on remote servers):**
  ```sh
  simplex-agent assistant daemon --web [--web-bind <addr>] [--web-port <port>] [--web-tailscale-auth]
  ```
- **Global config (`~/.simplex/config.json`):**
  ```json
  {
    "assistant": {
      "web": {
        "enabled": true,
        "bind": "127.0.0.1",
        "port": 8420
      }
    }
  }
  ```
  `assistant.web` settings (`enabled`, `bind`, `port`, optional `token`, `allow_tailscale`, and `tailscale_allowed_users`) are loaded **only from global config**—repository `.simplex/config.json` files cannot enable or override them. When no token is supplied via `SIMPLEX_WEB_TOKEN` or `assistant.web.token`, the daemon generates a random 32-byte hex token and stores it owner-only (`0600`) in `<assistant_dir>/web.token`.

*(If an Assistant daemon is already running without the Web bridge, stop it with `simplex-agent assistant stop` before restarting with `--web`.)*

### Option A — SSH Local Port Forwarding (Loopback-to-Loopback)

Use SSH local port forwarding to reach a remote loopback-bound daemon from your local browser without opening any firewall ports.

1. **Start the remote daemon on loopback:**
   ```sh
   simplex-agent assistant daemon --web
   ```
   (Or run `simplex-agent assistant --web`, or set `assistant.web.enabled: true` in the remote host's `~/.simplex/config.json`.)

2. **Open an SSH tunnel from your local machine** mapping local loopback to remote loopback:
   ```sh
   ssh -N -L 8420:127.0.0.1:8420 user@remote-host
   ```
   - **If local port `8420` is already occupied** (for instance, by a local Assistant daemon), remap the local port:
     ```sh
     ssh -N -L 18420:127.0.0.1:8420 user@remote-host
     ```
     The server's CSWSH check compares the browser's `Origin` header against the incoming HTTP `Host` header—not against the daemon's own listening port. Opening `http://127.0.0.1:18420/#token=<token>` sends `Host: 127.0.0.1:18420` and `Origin: http://127.0.0.1:18420`, which passes validation cleanly on both `/ws` upgrades and cookie-authenticated `POST` requests.
   - **Optional persistent background tunnel:**
     ```sh
     ssh -fN -o ServerAliveInterval=30 -o ExitOnForwardFailure=yes -L 8420:127.0.0.1:8420 user@remote-host
     ```

3. **Fetch the pairing URL from the remote host:**
   ```sh
   ssh user@remote-host 'simplex-agent assistant web-url'
   ```
   This prints `http://127.0.0.1:8420/#token=<token>` (pass `--json` for structured output). Open that URL in your local browser; if you remapped the local tunnel port (e.g. `18420`), replace `:8420` with `:18420` before opening it.

**Why `#token=...` is safe in the URL fragment:** Browsers never transmit the URL fragment (`#...`) in HTTP request lines, server or proxy logs, or `Referer` headers. On page load, the PWA immediately extracts the token, strips `#token=...` from the address bar via `history.replaceState`, and exchanges it over `POST /api/auth` for an `HttpOnly; SameSite=Strict; Path=/` session cookie (`simplex_session`).

### Option B — Tailscale Serve over Loopback (HTTPS for Mobile / PWA Install)

Browsers require HTTPS to install a PWA on mobile or desktop outside `localhost`. You can keep the daemon safely bound to loopback and let Tailscale Serve terminate tailnet-only TLS in front of it:

1. **Start the remote daemon on loopback (`127.0.0.1:8420`)** as in Option A.

2. **Expose it privately to your tailnet with `tailscale serve`:**
   ```sh
   tailscale serve --bg --https=8420 http://127.0.0.1:8420
   ```
   Using a dedicated HTTPS port such as `--https=8420` avoids colliding with anything already served on port `443`.

3. **Pair once and install the PWA:** Run `simplex-agent assistant web-url` on the remote host to get `<token>`, then open the Tailscale HTTPS URL on your phone or desktop:
   ```text
   https://<host>.<tailnet>.ts.net:8420/#token=<token>
   ```
   Tailscale Serve sets `X-Forwarded-Proto: https`, which causes the daemon to automatically add the `Secure` attribute to the `simplex_session` cookie (`HttpOnly; SameSite=Strict; Path=/; Secure`). Once paired, use your browser's **Add to Home Screen** / **Install App** action to install the PWA.

**Optional tokenless sign-in via Tailscale Serve identity (opt-in):** Instead of pasting a bearer token on every tailnet device, you can enable Tailscale identity auth with `--web-tailscale-auth` (on `assistant --web` or `assistant daemon --web`) or in global `~/.simplex/config.json`:

```json
{
  "assistant": {
    "web": {
      "enabled": true,
      "allow_tailscale": true,
      "tailscale_allowed_users": ["user@example.com"]
    }
  }
}
```

When enabled, loopback-proxied HTTPS requests carrying `Tailscale-User-Login` are verified against local `tailscale whois` for the forwarded client IP (requests with `Tailscale-Funnel-Request` cannot use identity auth, and `tagged-devices` are rejected unless explicitly listed in `tailscale_allowed_users`), while bearer-token pairing still works as a fallback. To print the detected Tailscale Serve HTTPS URL for the running bridge without a `#token=...` fragment, run:

```sh
simplex-agent assistant web-url --tailscale
```

> **Never use `tailscale funnel` for an Assistant daemon.** `tailscale funnel` exposes the service to the public internet, whereas `tailscale serve` restricts access to authenticated devices on your private tailnet.

### Troubleshooting

- **`401 Unauthorized`:** The session cookie is missing or stale, the token does not match, or the token was passed as a query parameter (`?token=...`). Query-string tokens are rejected by design so secrets stay out of HTTP logs; open the `#token=<token>` pairing URL or paste the token into the sign-in form. (Repeated failed attempts to `POST /api/auth` are also rate-limited per client IP with `429 Too Many Requests`.)
- **`403 Forbidden` on WebSocket (`/ws`) or `POST` requests:** CSWSH protection rejected a cookie-authenticated request because the `Origin` header did not match the `Host` header (`forbidden_origin`). Open the PWA via the exact loopback host and port matching your tunnel (or the exact Tailscale Serve hostname and port) and ensure any reverse proxy preserves `Host`/`Origin` parity.
- **Port already in use locally:** Keep the remote daemon on `127.0.0.1:8420` and remap only the local side of the SSH tunnel (`ssh -N -L <local_port>:127.0.0.1:8420 user@remote-host`), then open `http://127.0.0.1:<local_port>/#token=<token>`.
- **`simplex-agent assistant web-url` reports the web bridge is disabled:** Ensure the daemon is running with `--web` or `assistant.web.enabled: true` in global `~/.simplex/config.json`. If a daemon was already running without Web enabled, restart it with `simplex-agent assistant stop` followed by `simplex-agent assistant daemon --web`.

---

## Upgrade and rollback across v0.3.4

Published v0.3.4 (`8ef9b9149c6c94c8fd71074cb321810cc3ea6976`) and the original candidate (`3ff3b5f357bb53bd61ace638c150a99d438aebaa`) both print `0.3.4`. Select binaries by release provenance, not `--version`. The fixed CLI refuses `assistant upgrade` without sending any request; the fixed owner also refuses live replacement requests from older clients, even with `--force`. Do not use the original candidate CLI to request an upgrade from the original candidate daemon: that pair implements the old unsafe handoff and cannot be fixed retroactively.

1. **Decide compatibility before stopping the owner.** For a return to v0.3.4, quiesce foreground turns and workers, pause new submissions and scheduled dispatch (including external wake timers), and take a consistent isolated snapshot while the current owner remains available. If you cannot keep the state quiescent or take a consistent snapshot, decline the rollback. Run the candidate’s read-only `simplex-agent assistant rollback-check --assistant-dir <dir>` against the quiescent estate (or a consistent snapshot with the recorded checkout paths still verifiable). Any error is a refusal condition. Success is only a preliminary check, not approval to stop. The command does not start a scheduler or restore a checkout. Do not use Stable to validate a snapshot last written by a pre-fix candidate until the fixed version has adopted it. Keep that state on the fixed version and do not stop it for the downgrade.
2. **Validate the rollback snapshot without running real Work.** Check the published Stable binary and intended stable-compatible config separately, and verify replay on a disposable copy in an environment with no credentials, hooks, MCP servers, model/network access, or access to original worktrees or command targets. Do not start the snapshot's live scheduler unless those execution boundaries are enforced; use read-only replay or decline the rollback. Compare actual replayed Work and the expected foreground transcript, in order, against the same snapshot. Verify Stable’s **selected fork ID** against `rollback-check`’s `expected_fork` (`--json`). In a safely isolated daemon replay, capture the initial `subscribe` snapshot and inspect `session_start.forked_from` after a synthetic turn in the disposable copy. Never submit that turn to saved state. A PID, matching Work counts, or an older or unexpectedly empty transcript is not enough. If the expected fork, history (including attachments), or retained checkout identity cannot be established, decline. If Work, sessions, checkouts or config change after validation, revalidate before issuing stop. Preserve the full current state separately; a pre-upgrade backup lacks Work saved since the upgrade.
3. **Stop and start explicitly only after validation.** Pause service supervisors and auto-attach clients. Run the active version's `assistant stop --assistant-dir <dir>` and confirm the intended owner exited and released both its socket and scheduler lock. Do not remove the socket, lock or journal to force startup. Start the chosen binary with `assistant daemon --assistant-dir <dir>` and restate worker, model, effort and region overrides. On the fixed binary, include the desired web flags and settings. v0.3.4 accepts no `--web` flags and has no web listener. Check scheduler ownership, expected Work, and the web endpoint (if enabled). If the candidate is replacing Stable rather than rolling back, quiesce and preserve Stable state before the same explicit stop/start sequence.

Stable rollback is supported only for snapshots whose saved Work, session state and intended configuration Stable can preserve. Ordinary compatible Work (for example, a schema-3 snooze on a Stable wake) does not require schema 4. The following journal records deliberately block rollback to v0.3.4:

- Recurring wakes and evidence-only barriers. Stable can mistake recurrence for a one-shot wake or drop the evidence-only constraint.
- One-shot worker wakes explicitly addressed to `main_thread`. Stable can show the scheduled item but silently drop automatic reporting when the worker succeeds.
- Ambient worker wakes/handoffs sent directly to the user and non-wake interrupting packets routed to main. Stable can omit the review actions or the automatic report while accepting the job.
- ACP handback prompt fences, including records clearing them. Stable does not recognize these records or preserve the protection against replaying a prompt that may already have reached ACP.

The fixed reader still accepts valid pre-fix records, including the original candidate's schema-3 missed/overlap records and the integrated candidates’ schema-3 forms of these handback routes and ACP fences. On taking scheduler ownership it appends a schema-4 marker if such a journal has no schema-4 record yet. This does not rewrite committed records or shift their offsets. Adopt older candidate journals with the fixed binary before considering rollback: a successful Stable parse alone can hide missing scheduling or reporting semantics. The fence applies to the whole retained journal, including completed or cancelled Work and cleared ACP fences. Keep incompatible state on the fixed version; never delete or truncate records to bypass the fence.

The preliminary check also refuses missing retained prepared worktree checkouts (including GC-reclaimed checkouts), incomplete journals, and foreground journal records known to change or break Stable replay, including the new turn-hook events and handback receipts. No automatic GC behavior is changed. Do not repair the saved estate during validation.

The process regression uses disposable sockets, isolated home directories, and synthetic/copied state: `python3 tools/daemon_compat_probe.py <published-v0.3.4-bin> <fixed-bin> --original-candidate <3ff3b5f-bin> --unfenced-integration <d96787e-bin> --older-routes <25d3171-bin>`.

## 4. Phased Implementation Roadmap (D1–D4)

| Phase | Scope | Status |
| --- | --- | --- |
| **D1** | Architecture spec (`docs/assistant-daemon.md`); `SurfaceHub` (`src/assistant/daemon_hub.zig`) with canonical snapshot state, bounded non-blocking subscriber queues, and `subscribe` / `snapshot` / `draft_update` / `submit` / `cancel_turn` / `shutdown` over `control.sock`; headless `simplex-agent assistant daemon` (enforcing exclusive `scheduler.lock`) and `simplex-agent assistant stop`. | **Implemented** |
| **D2** | Thin TUI attach mode: `simplex-agent assistant` auto-attaches to an existing daemon over `control.sock` or auto-spawns the daemon if none is running. Multiple terminals/Rex panes mirror transcript, live streaming tokens, Work rail updates, and shared composer drafts in near real time. | **Implemented** |
| **D3** | Graceful binary upgrade with exclusive ownership transfer. | **Live handoff disabled; offline transition supported** |
| **D4** | Optional authenticated WebSocket/HTTP bridge over Tailscale so mobile and web surfaces attach to the same local `SurfaceHub` over `control.sock` with zero duplicate Assistant logic. | **Implemented** |
