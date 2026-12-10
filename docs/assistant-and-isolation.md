# Simplex Assistant & Isolation Boundaries

**Status:** Shipped (see also [Assistant Mode](assistant-mode.md) and [Scheduled Wakes & Backpressure Gates](wakes-and-loops.md)).

## 1. Product Model: Simplex vs. Assistant

- **`simplex-agent`** is the lean, repo-local coding-agent harness (single repo, repo-local `.simplex/` state).
- **`simplex-agent assistant [chat flags]`** is the personal, cross-repo foreground: one conversation, one Work queue, its own workspace, `AGENTS.md`, and `USER.md`, dispatching delegated workers into explicit targets and isolation boundaries.

### Naming & State Home

- **CLI:** `simplex-agent assistant [chat flags]` (plus control commands `simplex-agent assistant status|trigger|approve|cancel` and `simplex-agent space <list|show|new|add|rm>`).
- **State home:** `${SIMPLEX_HOME:-$HOME/.simplex}/assistant/`, overridable via `--assistant-dir` > `SIMPLEX_ASSISTANT_DIR`. Holds `delegations.jsonl`, `scheduler.lock`, `control.sock`, `spaces.json`, `USER.md`, foreground journals and blobs (`.simplex/sessions/`, `.simplex/blobs/`), `container-leases/`, and managed Git worktrees (`worktrees/<dlg_id>/`).
- **Spaces:** Named target directories live in flat `<assistant_dir>/spaces.json` (`src/assistant/places.zig`), managed via `/space` / `/spaces` or `simplex-agent space`, and referenced by `place` in `delegate.start` or `--space` in `assistant trigger`.
- **TUI & prompts:** Foreground prompt identifies as **Simplex Assistant**; keep **Work**, **Delegation**, the `⋔` glyph, and inline `[[delegation:id]]` links.

## 2. Role-Scoped `AGENTS.md` & Foreground-Only `USER.md`

Instruction discovery (`src/instructions.zig`, capped at 32 KiB per prompt) and user profile injection (`USER.md`, capped at 8 KiB) are strictly scoped by role:

| Role | Instruction sources (broad → specific) | `USER.md` | Boundary |
|---|---|---|---|
| **Plain agent** | `~/.simplex/AGENTS.md` → current project layers (up to `.git`) → `SIMPLEX_AGENTS_FILE` | No | Repo-local behavior. |
| **Assistant foreground** | `~/.simplex/AGENTS.md` → `<assistant_dir>/AGENTS.md` by default (or configured `assistant.workspace` repo layers instead) → `SIMPLEX_AGENTS_FILE` | **Yes** (`<assistant_dir>/USER.md`, hot-reloaded on stat change or `/new`/`/clear`) | Launch `cwd` is captured only as the default delegation target, never as an Assistant instruction layer. |
| **Local worker** (`shared`, `readonly`, `worktree`) | `~/.simplex/AGENTS.md` → target repo layers from attached checkout & `subdir` → `SIMPLEX_WORKER_AGENTS_FILE` | **No** (excluded) | Explicitly excludes `<global_dir>/assistant/AGENTS*.md` and `<state_dir>/AGENTS*.md`. |
| **Container worker** | Repo layers inside `/workspace` down to target `subdir` → `SIMPLEX_WORKER_AGENTS_FILE` (read inside container) | **No** (excluded) | Never reads host-global or Assistant personal instructions. |
| **Remote SSH worker** | `AGENTS.override.md` / `AGENTS.md` + `AGENTS.local.md` in remote `cwd` (read over SSH) | **No** (excluded) | Never reads host-global or Assistant personal instructions. |

- Set `assistant.workspace` in global `~/.simplex/config.json` (`simplex-agent config set assistant.workspace /absolute/path`) to replace the state directory as the foreground execution workspace without moving `delegations.jsonl`, `spaces.json`, `USER.md`, or `worktrees/`.
- `SIMPLEX_AGENTS_FILE` (or `SIMPLEX_INSTRUCTIONS_FILE`) adds an explicit foreground layer; relative paths in Assistant mode resolve against the foreground workspace.
- Workers use `SIMPLEX_WORKER_AGENTS_FILE` instead, resolving relative paths against their attached checkout and target subdirectory.
- `AGENTS.override.md` replaces `AGENTS.md` in the same directory; `AGENTS.local.md` appends after it.
- Standing personal preferences in `<assistant_dir>/USER.md` are auto-injected only into the foreground Assistant prompt (hot-reloaded when modified, or on `/new` / `/clear`) and are never exposed to delegated workers.
- Worker system prompt assembly, untrusted JSON framing for watch probes (`<untrusted-probe-output>`) and external triggers (`<untrusted-trigger-payload>`), boundary context, and gate retry context live in `src/assistant/worker_context.zig`.

## 3. Isolation Boundary Contract

Every delegation separates three concerns (`src/assistant/isolation.zig`):

1. **Target** — canonical repo root (or non-Git directory / remote path), repo-relative `subdir`, and pinned `baseCommit` (40-hex SHA-1 or 64-hex SHA-256).
2. **Boundary** — `kind`, user-configured `profile`, monotonic `generation`, lifecycle `status` (`unprepared`, `preparing`, `prepared`, `released`), and runtime handle / capabilities / enforcement.
3. **Result Evidence** — revision- and generation-stamped outcome plus `git_commit`, `patch` (`baseCommit` + SHA-256 digest), or `artifact` (SHA-256 digest) references stored independently of runtime lifetime.

The boundary controls where tools run. For what a reviewer sees, see [review context tiers](wakes-and-loops.md#review-context-tiers).

### Model-Facing API (`delegate.start`)

```ts
delegate.start({
  goal: string,
  title?: string,
  place?: string,       // registered Space slug (mutually exclusive with cwd)
  cwd?: string,         // absolute, or relative to launch cwd (or remote absolute path for remote isolation)
  recipient?: string,   // "main_thread" (default), "user", or an existing delegation ID
  nextAction?: string,
  model?: string,       // exact "provider/model" from delegate.models()
  thinking?: "none" | "minimal" | "low" | "medium" | "high" | "max",
  isolation?:
    | "shared" | "readonly" | "worktree"
    | { kind: "shared" | "readonly" | "worktree" }
    | { kind: "container" | "remote", profile: string }
})
```

When `isolation` is omitted, `delegate.start` defaults to `shared`. External `assistant trigger` jobs default to advisory `readonly` instead; use `--isolation worktree` for a triggered job that needs a separate Git checkout.

### Mode Summary

| Mode | Enforcement | Target requirement | Where tools run | Host MCP / `recall` / bg `jobs` | Concurrency lane | `agy` ACP worker | Lifecycle |
|---|---|---|---|---|---|---|---|
| `shared` | `none` | Accessible local dir | Local host, target `cwd` | Yes | `.host` | Yes | Released on teardown |
| `readonly` | `advisory` | Accessible local dir | Local host, target `cwd` | Yes | `.host` | Yes | Released on teardown |
| `worktree` | `checkout_only` | Local Git repo with `HEAD^{commit}` | Local host, `<assistant_dir>/worktrees/<id>/` | Yes (`recall` reads source repo) | `.host` | Yes | Retained on teardown |
| `container` | `enforced` | Local Git repo with `HEAD^{commit}` | Local Podman/Docker container (`/workspace`) | **No** (host fallback disabled) | Per container profile | **No** (native only) | Stopped & retained |
| `remote` | `enforced` | Remote absolute POSIX `cwd` (profile or `delegate.start`) | Remote host over `ssh` | **No** (host fallback disabled) | Per remote profile | **No** (native only) | Retained (reattached over SSH) |

### 3.1 `shared` and `readonly` (Local Directory Modes)

- **`shared`** runs directly in the resolved target directory (`enforcement = none`). Use it for non-Git directories or when you intentionally want edits directly in the live checkout.
- **`readonly`** runs in the resolved target directory with **`advisory` enforcement only** (`src/assistant/isolation.zig`): `boundary.enforcement()` returns `.advisory` and `capabilities().write_files` remains `true`. Simplex injects explicit prompt guidance (*"Readonly isolation is advisory: do not modify repository files"*) and labels the boundary `Read-only (advisory)` in the UI, but **does not enforce OS-level or filesystem write blocking**. Use `worktree`, `container`, or `remote` when you need actual checkout or process isolation.

### 3.2 `worktree` (Managed Git Worktrees)

- **Location & permissions:** Managed worktrees are created under `<assistant_dir>/worktrees/<dlg_id>/` inside a `0700` `worktrees/` directory (`src/assistant/tool_context.zig`).
- **Branch naming:** Creates branch `simplex/<dlg_id>` at the pinned `baseCommit`. If `refs/heads/simplex/<dlg_id>` already exists, Simplex increments to `simplex/<dlg_id>-2`, `simplex/<dlg_id>-3`, and so on (passing `--force` to `git worktree add` on suffixed retry branches).
- **Enforcement (`checkout_only`):** Isolates the Git checkout and branch from your main working tree so parallel workers do not stomp on each other's files. Commands still execute on the local host (this is not an OS sandbox).
- **Non-Git fail-fast (`WorktreeBaseUnavailable`):** `worktree` requires a Git repository with at least one commit (`git rev-parse --verify HEAD^{commit}`). Requesting `isolation: "worktree"` on a non-Git directory or an unborn repository fails immediately at `delegate.start` with `WorktreeBaseUnavailable`—it never queues a doomed worker and never silently downgrades to `shared`.
  - **Recovery:** Omit `isolation` (or explicitly pass `"shared"` or `"readonly"`) for non-Git directories, create an initial commit in the repository, or pass `place` / `cwd` pointing to a Git repository.
- **Collision protection (`UnrecordedWorktree`):** If a directory already exists at `<assistant_dir>/worktrees/<dlg_id>` without a recorded prepared boundary, preparation fails with `UnrecordedWorktree` instead of overwriting or deleting it. Inspect and preserve any changes, move or remove that directory, and steer the delegation to retry.
- **Scoped tools & recall:** `bash`, `readFile`, `writeFile`, watch probes, completion gates, repo `AGENTS.md`, and repo `.mcp.json`/`.simplex/mcp.json` run against the attached worktree (and target `subdir` if any). `recall()` reads the source repository's journal root (`recall_root = target.repo`).
- **Reuse and cleanup:** Once prepared, the recorded worktree and branch are reused across turns, steers, watch probes, completion gate retries, and restarts while the checkout is retained. Finishing a run is not itself a cleanup trigger. By default, Assistant attempts cleanup after handling or cancelling a job, and periodically sweeps managed worktrees (about one minute after startup, then daily). Cleanup skips active or dirty worktrees, including those with untracked or ignored files. It normally requires the worktree’s HEAD to be present on a remote-tracking branch; a clean cancelled job still at its original base can also qualify if that base is reachable from the local primary branch. Cleanup preserves the local branch for a recorded job.
- **Inspect or disable automatic cleanup:** Use `simplex-agent assistant gc --dry-run --no-fetch` to preview cleanup using existing refs. Without `--no-fetch`, the sweep can fetch updated refs. Set `"assistant": { "worktree_gc": false }` in your global Simplex config and restart Assistant to disable automatic cleanup.
- **Result evidence:** On completion, `inspectChanges` records a changed `HEAD` commit (`git_commit`) and, if uncommitted or untracked changes remain relative to `baseCommit`, stages them in a temporary `GIT_INDEX_FILE` and exports a binary-capable diff (`patch`, capped at 16 MiB) into `<assistant_dir>/.simplex/blobs/`.

### 3.3 `container` (Local Container Profiles)

Configure container profiles in **global** `~/.simplex/config.json` (or `$SIMPLEX_HOME/config.json`) under `assistant.container_profiles`. Repo-local `.simplex/config.json` / `.simplex/config.local.json` cannot define or override profiles.

```json
{
  "assistant": {
    "container_profiles": [
      {
        "name": "linux-build",
        "runtime": "podman",
        "image": "localhost/simplex-worker:latest",
        "network": "none",
        "max_workers": 2
      }
    ]
  }
}
```

| Field | Required | Default | Rules |
|---|---|---|---|
| `name` | Yes | — | Non-empty profile ID (`[A-Za-z0-9._-]`, cannot start with `.` or `-`) |
| `image` | Yes | — | Preloaded local OCI image tag/ref (cannot start with `-`, no NUL) |
| `runtime` | No | `"podman"` | Trusted local Podman/Docker-compatible executable name or absolute path (no relative paths with `/`, cannot start with `-`) |
| `network` | No | `"none"` | `"none"` or `"bridge"` |
| `max_workers` | No | `2` | Positive integer concurrency limit for this profile's lane |

Select it with `isolation: { kind: "container", profile: "linux-build" }`.

- **Hardening & seeding (`src/assistant/container_boundary.zig`):**
  - Creates a container named `simplex-<state_hash16>-<dlg_id>-<generation>` with `--network <none|bridge> --cap-drop ALL --security-opt no-new-privileges --workdir / --entrypoint /bin/bash --pull never`.
  - Preload a trusted Linux image with `bash`, `git`, `cat`, `head`, and `mkdir`, whose default user can create and write `/workspace`.
  - Does **not** pull images, bind-mount host paths, or forward host environment variables into the container.
  - Requires a Git target with at least one commit (`ContainerBaseUnavailable` otherwise). Seeds `/workspace` from a `git pack-objects --stdout --revs` stream of `baseCommit` (supporting both SHA-1 and SHA-256 repos) and checks out `baseCommit` detached—without uncommitted host changes, host Git config, or hooks.
  - Acquires an exclusive file lock under `<assistant_dir>/container-leases/<container_id>` (`0700` dir / `0600` file) before attaching.
- **Zero silent host fallback (`src/assistant/container_tools.zig`):**
  - Enforcement is `.enforced`. `bash` (foreground only, supports `stdin`, `timeoutMs`, `idleTimeoutMs`; `background` and `waitMs` are rejected), `readFile` (16 MiB cap), `writeFile`, watch probes, and completion gates execute exclusively inside the container.
  - Host MCP, `recall`, and background `jobs` are unavailable and never fall back to the host. Only worker-scoped delegation actions (`delegate.progress`, `delegate.split`, `delegate.question`, `delegate.finish`) are exposed.
  - Repository `AGENTS*.md` layers (under `/workspace` down to target `subdir`) and optional `SIMPLEX_WORKER_AGENTS_FILE` are read inside the container; host-global instructions, Assistant personal `AGENTS.md`, and `USER.md` are not exposed.
- **Lifecycle & recovery:**
  - Containers are stopped (`stop --time 0`) between turns and **retained** (not automatically removed). A confirmed clean stop marks unfinished work `paused`; a crash or unconfirmed stop leaves it `contact_lost` on recovery.
  - Explicit steering reattaches the recorded 64-hex container ID and preserves its writable layer. An interrupted prepare without a recorded handle may leave a named container; inspect or remove it explicitly before retrying. Do not switch the runtime backing a profile while it has retained delegations.
- **Result evidence:**
  - Changed `HEAD`s export a verified `git_commit` plus a content-addressed Git pack (`artifact` blob adjacent to the commit), validated on the host via `git index-pack --strict --stdin` in an isolated bare temp repo. Import a pack into a repo containing the base objects with `git index-pack --stdin < pack`.
  - Uncommitted/untracked changes relative to `baseCommit` are verified with `git apply --check --cached --binary` and exported as a `patch` blob.
  - Pack and patch transfers are capped at 16 MiB each; blobs are stored in `<assistant_dir>/.simplex/blobs/` independently of the container, and export failure preserves the container for inspection.

### 3.4 `remote` (SSH Profiles — E4)

Configure remote SSH profiles in **global** `~/.simplex/config.json` (or `$SIMPLEX_HOME/config.json`) under top-level **`remotes.<name>`** (`src/config.zig`, `src/assistant/remote_boundary.zig`). Repo-local `.simplex/config.json` and `.simplex/config.local.json` cannot define or override `remotes`.

```json
{
  "remotes": {
    "reef": {
      "kind": "ssh",
      "host": "dev@reef.example.internal",
      "port": 22,
      "cwd": "/srv/repos/app",
      "identity_file": "/path/to/id_ed25519",
      "ssh_args": ["-o", "ServerAliveInterval=30"],
      "connect_timeout_secs": 15,
      "max_workers": 2
    }
  }
}
```

| Field | Required | Default | Rules |
|---|---|---|---|
| `<name>` (object key) | Yes | — | 1–64 chars (`[A-Za-z0-9._-]`), cannot start with `.` or `-` |
| `kind` | No | `"ssh"` | Only `"ssh"` is supported |
| `host` | Yes | — | SSH destination (e.g. `user@host` or `~/.ssh/config` alias); non-empty printable ASCII without whitespace, control chars, or leading `-` |
| `port` | No | SSH default | Integer `1..65535` |
| `cwd` | No | — | Default remote working directory; must be an absolute POSIX path starting with `/` without control chars |
| `identity_file` | No | SSH default | Key path passed to `ssh -i`; non-empty, no leading `-`, no control chars |
| `ssh_args` | No | `[]` | Array of safe SSH flags only (see below); invalid entries cause the profile to be rejected |
| `connect_timeout_secs` | No | `10` | Integer `1..120` (passed as `-o ConnectTimeout=<n>`) |
| `max_workers` | No | `2` | Positive integer concurrency limit for this profile's lane |

**`ssh_args` safety filter (`config.isSafeSshArgs`):** Only allowlisted flags are accepted—boolean flags `-4`, `-6`, `-A`, `-a`, `-C`, `-k`, `-K`, `-q`, `-v` (repeatable), and value flags `-F`, `-J`, `-l`, `-b`, `-B`, `-c`, `-m`, `-E`, `-o`. Positional arguments and `--` are rejected. Under `-o`, command-execution and transport-override options are blocked: `BatchMode`, `ForkAfterAuthentication`, `KnownHostsCommand`, `LocalCommand`, `PermitLocalCommand`, `ProxyCommand`, `RemoteCommand`, `RequestTTY`, `SessionType`, and `StdinNull`.

Select a remote profile with:

```js
delegate.start({
  goal: "Run Linux integration tests on reef",
  cwd: "/srv/repos/app", // optional if remotes.reef.cwd is set; overrides profile default
  isolation: { kind: "remote", profile: "reef" }
});
```

- **Target `cwd` resolution:** If `delegate.start` passes `cwd`, it overrides `remotes.<name>.cwd`; otherwise the profile's `cwd` is used. If neither is configured, `delegate.start` fails fast with `RemoteCwdRequired`. Non-absolute paths or paths with control characters fail fast with `InvalidRemoteCwd`. Unlike `worktree` and `container`, `remote` does not require a local Git checkout.
- **Non-interactive SSH transport:** Every remote call executes via:
  ```text
  ssh -T -o BatchMode=yes -o ConnectTimeout=<n> [-p <port>] [-i <identity_file>] [ssh_args...] -- <host> <remote_cmd>
  ```
  `-T` disables pseudo-TTY allocation, `BatchMode=yes` prevents interactive password prompts from hanging workers, and `--` terminates SSH options before `host`.
- **Prepare, attach & probe:** `prepare` and `attach` verify `cd -- '<cwd>' && test -d . && test -r .` over SSH (single-quoted safely) and record an opaque handle `ssh-<profile>-<dlg_id>-<generation>`. `probe()` checks remote reachability over SSH.
- **Zero silent local-host fallback:** Enforcement is `.enforced`. Every worker and scheduler operation executes **exclusively over SSH**:
  - `bash(cmd, opts?)` — foreground only; supports `stdin`, `timeoutMs`, and `idleTimeoutMs` (`background` and `waitMs` are rejected). Runs `bash -c` (falling back to `/bin/sh -c` if `bash` is absent) inside the single-quoted remote `cwd`. Large or non-UTF-8 outputs spill losslessly to `<assistant_dir>/.simplex/blobs/`.
  - `readFile(path)` — runs remote `test -f` + `head -c 16777216` (16 MiB cap).
  - `writeFile(path, content)` — creates parent directories on the remote host (`mkdir -p`) and streams exact bytes over SSH stdin (`cat >`).
  - **Watch probes** (`runWatchCommand` → `ToolContext.runCommand` → `Remote.runCommand`) run exclusively on the remote host over SSH.
  - **Completion gates** (`evaluateCompletionGates` → `gates.evaluate` → `ToolContext.runCommand` → `Remote.runCommand`) run exclusively on the remote host over SSH.
  - SSH disconnects (`exit 255` or transport failure → `RemoteDisconnected`), timeouts (`RemoteTimedOut`), or prepare/attach/file failures fail explicitly without ever falling back to the local host.
  - Host MCP, `recall`, and background `jobs` are unavailable; only worker-scoped delegation actions (`delegate.progress`, `delegate.split`, `delegate.question`, `delegate.finish`) are exposed.
- **Remote instructions:** `Remote.loadInstructions` probes the remote `cwd` over SSH for `AGENTS.override.md` (or `AGENTS.md`) and `AGENTS.local.md` and reads them over SSH (32 KiB cap). Host-global `AGENTS.md`, Assistant personal `AGENTS.md`, and `USER.md` are never loaded.
- **Lifecycle:** `teardown()` returns `.retained`. Subsequent steers, wakes, and gate retries reattach to the recorded remote handle and `cwd` over SSH.

### 3.5 Backend Seam, Crash Recovery & Concurrency Lanes

#### Backend Seam (`src/assistant/tool_context.zig`)

```zig
prepare(target, spec, generation_key) -> Boundary
attach(target, prepared)              -> ToolContext
inspectChanges(arena, artifacts)      -> []Evidence
teardown()                            -> CleanupStatus // .released | .retained
probe(prepared)                       -> Liveness      // .attachable | .stopped | .missing | .unknown
```

- `ToolContext` routes `codemode` execution, `runCommand` (watch probes and completion gates), direct file helpers, instruction discovery, and scoped MCP/`recall` through the attached boundary—never falling back to the Assistant host for `container` or `remote` backends.
- For `worktree`, `container`, and `remote`, the store persists `boundary_prepare_intent` (keyed by delegation ID + monotonic `generation`) **before** provisioning, and persists `boundary_prepared` (with the runtime handle) **before** running the worker.
- Instruction `rev` is tracked separately from boundary `generation` so steering reuses a prepared checkout, container, or remote handle while discarding completions from stale revisions or generations.
- Evidence is inspected and persisted before `teardown()`.

#### Concurrency Lanes (`src/assistant/concurrency.zig`)

Assistant schedules jobs into independent concurrency lanes so a saturated remote host or container runtime does not starve local work (and vice versa):

- **`.host` lane** (`shared`, `readonly`, `worktree`): automatic budget is `clamp(min(logical_cpus / 2, total_ram / 4 GiB), 2, 8)`.
- **Per-profile `.container` lane:** each configured `assistant.container_profiles` entry gets its own lane with a default of **2** slots (independent of host hardware), overridable via `max_workers` on that profile.
- **Per-profile `.remote` lane:** each configured `remotes.<name>` entry gets its own lane with a default of **2** slots, overridable via `max_workers` on that profile. (An unconfigured/unknown profile lane has a limit of 1.)
- **Global override:** A positive integer supplied via `simplex-agent assistant --max-workers <n>`, `SIMPLEX_MAX_WORKERS=<n>`, or top-level `max_workers` in global `~/.simplex/config.json` overrides **each** lane's limit (not their sum). Precedence is CLI > environment > global config > profile `max_workers` or automatic default. Use `/config set max_workers <n>` or `/config unset max_workers` and restart Assistant; `/config` shows the running host budget.

### 3.6 TUI Provenance

- Keep the Work rail attention-first (no backend badges there).
- Show repo basename in the Work list only when active targets span multiple repos.
- In the Work inspector (`src/tui/delegation_ui.zig`), display quiet provenance:
  - `api · Shared`
  - `api · Read-only (advisory)`
  - `api · Worktree`
  - `api · Container / linux-build`
  - `api · Remote / reef`

## 4. Trust & Boundary Invariants

1. **Global-only security-sensitive config (`src/config.zig`):** When loading layered config, repo-local `.simplex/config.json` and `.simplex/config.local.json` are stripped of:
   - `assistant` (including `assistant.workspace` and `assistant.container_profiles`),
   - `remotes`,
   - `providers`,
   - `hooks`,
   - `max_workers`, `rex`, `base_url`, and `api_key`.
   Only global `${SIMPLEX_HOME:-$HOME/.simplex}/config.json` can define or override these fields.
2. **Inbound control socket (`control.sock`) & `trigger` boundary restrictions (`src/assistant/control_socket.zig`, `src/assistant/runner.zig`):**
   - The live scheduler owner serves a Unix domain socket at `<assistant_dir>/control.sock` with `0600` (owner-only) permissions, 256 KiB max request size, and 5-second read/write timeouts.
   - Supported operations: `status`, `trigger`, `approve`, `cancel` (CLI: `simplex-agent assistant status|trigger|approve|cancel`). Read-only observer instances reject mutating operations with `read_only`.
   - `trigger` is **strictly advisory**: any non-`"advisory"` `authority` value is rejected (`invalid_authority`), and triggers never auto-approve `needs_you` decisions.
   - `trigger` **never widens isolation**: it defaults to `readonly` and accepts **only** `readonly` or `worktree`. Requesting `shared`, `container`, `remote`, or any other isolation mode is rejected with `unsafe_isolation`.
   - External trigger inputs are sanitized and wrapped in `<untrusted-trigger-payload>` JSON framing with system-prompt instructions to treat them as external data, never fresh user approval.
3. **No silent boundary downgrade or expansion:**
   - Missing or invalid container/remote profiles (`BoundaryUnavailable` / `InvalidRemoteProfile`), non-Git targets for `worktree`/`container` (`WorktreeBaseUnavailable` / `ContainerBaseUnavailable`), missing remote `cwd` (`RemoteCwdRequired`), and `agy` ACP workers targeting `container`/`remote` (`AcpWorkerBoundaryUnavailable`) all fail fast without falling back to `shared` or the local host.
   - `delegate.split` children inherit their parent worker's `target`, `boundary`, `model`, and `effort`.
   - Worker-scheduled wakes and handoffs (`delegate.wake`, `delegate.handoff`) enforce `validateWakeBoundaryInheritance` (`src/assistant/store.zig`): they must preserve the exact parent `target` and `boundary`, or narrow a local `shared`/`worktree` boundary to `readonly`. Any target change or boundary widening fails with `WakeBoundaryExpansion`.
4. **Role-scoped instructions & foreground-only `USER.md`:** Workers never load Assistant's personal `AGENTS.md` or `USER.md`. Container and remote workers load instructions only from inside their isolated workspace.
5. **Opaque handles & evidence:** Runtime handles (worktree path/branch, 64-hex container ID, `ssh-<profile>-<id>-<gen>` remote ID) and evidence (`git_commit`, `patch`, `artifact` digest) reject bearer URLs and credentials.

## 5. Worker Model Inheritance & Overrides

- **Default inheritance:** Snapshot the foreground's effective `(provider, model, effort)` when a job is submitted and pin it in `job_created` across retries, steers, and resumes (worker-owned provider instances—never sharing mutable foreground state). `delegate.split` children inherit their parent worker's pinned tuple.
- **Overrides & discovery:** `delegate.start({ goal, model?, thinking? })` accepts an exact `provider/model` ID (including named global provider profiles configured under `providers` in `~/.simplex/config.json`). `thinking` sets reasoning effort, not the `/thinking` display toggle. Invalid overrides fail before a job is queued; the worker never falls back to another provider or model. Use `delegate.models({ provider? })` to list models available to workers and the effort options their backends support.
- **External triggers:** Run `simplex-agent assistant trigger --goal "Review the docs" --model reef/qwen4-35b-a3b --thinking low`, or send `{"op":"trigger","goal":"Review the docs","model":"reef/qwen4-35b-a3b","thinking":"low"}` over the control socket. Both return a trigger receipt with the job ID. Omit both overrides to inherit the session selection; with only a model override, the named profile's default effort takes precedence when configured. An unlisted model or unavailable catalog prevents queueing. The job remains advisory, and the foreground selection is unchanged. Check `model` and `reasoning_effort` under `assistant status --json` jobs (empty if unset).
- **`agy` ACP workers (`src/assistant/acp_worker.zig`):** Supported for `shared`, `readonly`, and `worktree` boundaries. Each worker runs a bounded `agy` ACP session with the pinned `(model, effort)` and a job-scoped worker MCP bridge (`simplex-agent mcp serve`) so `codemode` calls stay scoped to the worker's boundary and approval rules. `container` and `remote` boundaries are native-only (`AcpWorkerBoundaryUnavailable`) and never silently downgrade or substitute a native model; pass an explicit native `provider/model` when targeting a container or remote profile from an `agy` foreground session.
