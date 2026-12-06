# Simplex Assistant & Isolation Boundaries

**Status:** Locked in (clean break; no compatibility aliases or state migration).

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

Set `assistant.workspace` in global `config.json` (`simplex-agent config set assistant.workspace /absolute/path`). It replaces the state directory as the foreground execution workspace, not as the journal or Work queue location. `SIMPLEX_AGENTS_FILE` (or `SIMPLEX_INSTRUCTIONS_FILE`) adds an explicit foreground layer; relative paths in Assistant mode are resolved against the foreground workspace. Workers use `SIMPLEX_WORKER_AGENTS_FILE` instead, resolving relative paths against their attached checkout and target subdirectory. `AGENTS.override.md` and `AGENTS.local.md` follow the existing layer rules.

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
- Future `container` and `remote` boundaries use user-configured named profiles (never arbitrary model-supplied hosts, mounts, credentials, or network grants).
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

### TUI Provenance
- Keep the Work row attention-first (no backend badges there).
- Show repo basename in the Work list only when active targets span multiple repos.
- In the inspector, show quiet provenance: `api · Worktree`, `api · Container / linux-build`, or `api · Remote / team-dev`.

## 4. Worker Model Inheritance & Overrides

- **Default inheritance:** Snapshot the foreground's effective `(provider, model, effort)` at `delegate.start()` and pin it in `job_created` across retries, steers, and resumes (worker-owned provider instances—never sharing mutable foreground state). `delegate.split` children inherit their parent worker's pinned tuple.
- **Overrides & discovery:** `delegate.start({ goal, model?, thinking? })` accepts an exact `provider/model` ID. `thinking` sets reasoning effort, not the `/thinking` display toggle. Invalid overrides fail before a job is queued; the worker never falls back to another provider or model. Use `delegate.models({ provider? })` to list models available to workers and the effort options their backends can send. `agy` workers are not available yet; when delegating from `agy`, pass an explicit native model.
- **`agy` ACP workers:** True inheritance in `agy` mode runs a bounded `agy` ACP worker session with a job-scoped worker bridge (until shipped, inherited `agy` starts return an actionable error with explicit native alternatives rather than silently substituting a native model).
