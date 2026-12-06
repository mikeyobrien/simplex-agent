# Simplex Assistant & Isolation Boundaries

**Status:** Shipped (see also [Assistant Mode](assistant-mode.md) and [Scheduled Wakes, Backpressure Gates & Hat Loops](wakes-and-loops.md)).

## 1. Product Model: Simplex vs. Assistant

- **`simplex-agent`** is the lean, repo-local coding-agent harness (single repo, repo-local `.simplex/` state).
- **`simplex-agent assistant [chat flags]`** is the personal, cross-repo foreground: one conversation, one Work queue, its own workspace and `AGENTS.md`, dispatching delegated workers into explicit targets and isolation boundaries.

### Naming & State Home
- **CLI:** `simplex-agent assistant [chat flags]`.
- **State home:** `${SIMPLEX_HOME:-$HOME/.simplex}/assistant/`, overridable via `--assistant-dir` > `SIMPLEX_ASSISTANT_DIR`. Holds `delegations.jsonl`, `scheduler.lock`, Assistant journals/blobs, and managed worktrees (`worktrees/<dlg_id>/`).
- **TUI & prompts:** Foreground prompt identifies as **Simplex Assistant**; keep **Work**, **Delegation**, the `⋔` glyph, and inline `[[delegation:id]]` links.

## 2. Role-Scoped `AGENTS.md`

| Role | Sources (broad → specific) | Boundary |
|---|---|---|
| **Plain agent** | `~/.simplex/AGENTS.md` → current project layers → explicit extra | Unchanged repo-local behavior. |
| **Assistant foreground** | `~/.simplex/AGENTS.md` → `~/.simplex/assistant/AGENTS.md` by default (or configured `assistant.workspace` repo layers instead) → explicit extra | Launch `cwd` is captured only as the default delegation target, never as an Assistant instruction layer. |
| **Delegated worker** | Worker-allowed global → target repo layers from attached checkout & subdir → worker extra | Never inherits the Assistant's personal `AGENTS.md`. |

Set `assistant.workspace` in global `config.json` (`simplex-agent config set assistant.workspace /absolute/path`). It replaces the state directory as the foreground execution workspace, not as the journal or Work queue location. `SIMPLEX_AGENTS_FILE` (or `SIMPLEX_INSTRUCTIONS_FILE`) adds an explicit foreground layer; relative paths in Assistant mode are resolved against the foreground workspace. Workers use `SIMPLEX_WORKER_AGENTS_FILE` instead, resolving relative paths against their attached checkout and target subdirectory. `AGENTS.override.md` and `AGENTS.local.md` follow the existing layer rules. Worker system prompt loading, untrusted JSON framing, watch/soft-budget evidence formatting, and plain-reply hat action parsing are centralized in `src/assistant/worker_context.zig`.

## 3. Isolation Boundary Contract

Every delegation separates three concerns from day one:

1. **Target** — canonical repo root (or non-Git dir), repo-relative `subdir`, and pinned `baseCommit`.
2. **Boundary** — `kind`, user-configured `profile`/backend, runtime `handle`, effective capabilities & enforcement, and resource lifetime.
3. **Result Evidence** — revision-stamped outcome plus `git_commit`, `patch` (base + digest), or `artifact` references (separate from runtime ownership).

### Model-Facing API (`delegate.start`)
```ts
delegate.start({
  goal: string,
  title?: string,
  recipient?: string,
  nextAction?: string,
  cwd?: string, // absolute, or relative to captured launch cwd
  isolation?:
    | "shared" | "readonly" | "worktree"
    | { kind: "shared" | "readonly" | "worktree" }
    | { kind: "container" | "remote", profile: string }
})
```
- `readonly` is explicitly reported as `advisory` enforcement in v1.
- `container` and future `remote` boundaries use user-configured named profiles (never arbitrary model-supplied hosts, mounts, credentials, or network grants).
- Never silently downgrade an unavailable boundary to `shared`.
- Never store credentials or bearer URLs in boundary handles or evidence.

### Backend Seam & Crash Recovery
```zig
prepare(target, spec, generation_key) -> PreparedBoundary
attach(prepared)                       -> ToolContext
inspectChanges(prepared)               -> []Evidence
teardown(prepared)                     -> CleanupStatus
probe(prepared)                        -> Liveness // durable backends
```
- `ToolContext` routes exec/cancel, direct file helpers, instruction discovery, and scoped MCP/recall through the attached runtime—never falling back to the Assistant host for non-local backends.
- Persist prepare intent **before** provisioning (keyed by delegation ID + boundary `generation`), and persist handle **before** running.
- Keep instruction `rev` separate from boundary `generation` so steering can reuse a checkout without accepting stale completions.
- Record evidence before teardown; preserve worktrees with unexported changes by default; distinguish `paused` (known stopped) from `contact_lost` (unknown fate).

### Worker concurrency

Assistant schedules `shared`, `readonly`, and `worktree` jobs in one host budget: half the logical CPU count or one slot per 4 GiB of RAM, whichever is smaller, clamped to 2–8. Each configured container or remote profile has an independent budget of 2 slots by default. Set `max_workers` on a profile to match its capacity. A full budget does not hold up queued jobs for another profile or the host.

A positive integer supplied with `simplex-agent assistant --max-workers <n>`, `SIMPLEX_MAX_WORKERS`, or the top-level `max_workers` key in global `config.json` overrides **each** budget (not the sum). Precedence is CLI > environment > global config > profile or automatic default. Use `/config set max_workers <n>` or `/config unset max_workers` to save or remove the global override, then restart Assistant. `/config` shows the running host budget.

The scheduler accepts limits under `assistant.remote_profiles` (for example, `{"name":"team","max_workers":4}`), but remote execution remains unavailable until a remote backend is implemented.

### Local container profiles

Configure the profile in the global `config.json` under `assistant.container_profiles`. Project configuration cannot define or override a profile. For example:

```json
{
  "assistant": {
    "container_profiles": [
      { "name": "linux-build", "runtime": "podman", "image": "localhost/simplex-worker:latest", "network": "none", "max_workers": 2 }
    ]
  }
}
```

Select it with `isolation: { kind: "container", profile: "linux-build" }`. The runtime must be a trusted local Podman/Docker-compatible CLI (an executable name or absolute path). Preload a trusted Linux image with Bash, Git, and standard shell utilities. Its default user must be able to create and write `/workspace`. Network is disabled by default; set `"network": "bridge"` only when you intend to enable network access. The backend does not pull images, bind-mount host paths, or forward host environment variables into the container.

A container target must have an initial Git commit. The worker starts at the pinned commit and target subdirectory under `/workspace`, without host checkout changes, Git config, or hooks. Foreground `bash` with stdin, `readFile`, and `writeFile` run in the container. Repository instruction layers and the optional `SIMPLEX_WORKER_AGENTS_FILE` are resolved there; host-global and Assistant personal instructions, host MCP, recall, and managed shell jobs are not exposed.

On a confirmed clean stop, unfinished work is `paused`. A crash or unconfirmed stop leaves it `contact_lost` after recovery. Explicit steering reattaches to the recorded container ID and preserves its writable layer. Containers are stopped and retained, not automatically removed; inspect the saved runtime before removing it. An interrupted prepare without a recorded handle may leave a named container; preserve or remove it explicitly before retrying. Do not change the runtime backing a profile while it has retained delegations.

Changed HEADs export a verified commit ID plus a content-addressed Git pack (the artifact adjacent to the commit). Import it into a repository that has the pinned base objects with `git index-pack --stdin < pack`. A binary-capable patch, when present, is relative to the pinned base and checked with Git before being journaled. Blobs live in the Assistant state directory and remain available independently of the container. Pack and patch transfers are bounded to 16 MiB each; export failure preserves the container for inspection.

### TUI Provenance
- Keep the Work row attention-first (no backend badges there).
- Show repo basename in the Work list only when active targets span multiple repos.
- In the inspector, show quiet provenance: `api · Worktree`, `api · Container / linux-build`, or `api · Remote / team-dev`.

## 4. Worker Model Inheritance & Overrides

- **Default inheritance:** Snapshot the foreground's effective `(provider, model, effort)` at `delegate.start()` and pin it in `job_created` across retries, steers, and resumes (worker-owned provider instances—never sharing mutable foreground state). `delegate.split` children inherit their parent worker's pinned tuple.
- **Overrides & discovery:** `delegate.start({ goal, model?, thinking? })` accepts an exact `provider/model` ID. `thinking` sets reasoning effort, not the `/thinking` display toggle. Invalid overrides fail before a job is queued; the worker never falls back to another provider or model. Use `delegate.models({ provider? })` to list models available to workers and the effort options their backends can send.
- **`agy` ACP workers (`src/assistant/acp_worker.zig`):** Shipped for `shared`, `readonly`, and `worktree` boundaries. Each worker runs a bounded `agy` ACP session with the pinned `(model, effort)` and a job-scoped worker MCP bridge (`simplex-agent mcp serve`) so `codemode` calls stay scoped to the worker's boundary and approval rules. `container` and `remote` boundaries remain native-only (`AcpWorkerBoundaryUnavailable`) and never silently downgrade or substitute a native model; pass an explicit native `provider/model` when targeting a container profile from an `agy` foreground session.
