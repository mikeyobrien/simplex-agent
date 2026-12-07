# simplex

[![CI](https://github.com/mikeyobrien/simplex-agent/actions/workflows/ci.yml/badge.svg)](https://github.com/mikeyobrien/simplex-agent/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/mikeyobrien/simplex-agent)](https://github.com/mikeyobrien/simplex-agent/releases)
[![License](https://img.shields.io/github/license/mikeyobrien/simplex-agent)](LICENSE)
[![Docs](https://img.shields.io/badge/docs-GitHub%20Pages-0ea5e9)](https://mikeyobrien.github.io/simplex-agent/)

A one-fold terminal coding agent written in Zig, built around Rich Sutton's [Bitter Lesson](http://www.incompleteideas.net/IncIdeas/BitterLesson.html).

![simplex terminal session showing a collapsed codemode card and CodeShape reply](docs/assets/banner.png)

*Simplex*, Latin for "one-fold": single and uncompounded, the opposite of *complex* ("braided together").

The Bitter Lesson observes that general methods scale with compute while hand-engineered scaffolding ages out. Coding harnesses tend to grow heavier over time, accumulating dozens of narrow tool schemas, rigid workflows, and workarounds for yesterday's model quirks. Simplex goes the other direction: code mode with two tools, a ~300-word base prompt, and one lossless workspace journal. As models get better, the agent gets better without the harness getting in the way.


## Why one-fold

1. **Code mode, two tools, ~300-word prompt.** Out of the box, Simplex exposes just two tools (`codemode` and `park`) and a ~300-word base system prompt (plus your workspace's `AGENTS.md`). Inside `codemode`, the model writes JavaScript in an embedded QuickJS sandbox with `bash(command, opts?)`, background `jobs.{list, status, tail, send, kill}`, direct `readFile` / `writeFile`, `recall(query, limit?, opts?)`, lazy `mcp.{servers, search, describe, call, resources, readResource}` discovery, and (in Assistant mode) `delegate.*` orchestration APIs. It composes commands, runs async host calls concurrently via `Promise.all`, branches on output, and returns only what matters in one turn. Assistant prose is never executed.

   ```js
   // Search workspace history, inspect changes, and return stderr only on failure
   const [prior, diff] = await Promise.all([
     recall("bedrock sigv4", 3),
     bash("git diff --stat"),
   ]);
   const check = await bash("zig build test");
   return {
     priorCount: prior.length,
     diff: diff.stdout,
     passed: check.exitCode === 0,
     stderr: check.exitCode === 0 ? "" : check.stderr,
   };
   ```

2. **One lossless workspace journal.** Every prompt, reply, script execution, and tool output is recorded under `.simplex/sessions/` (with large or binary outputs stored alongside in `.simplex/blobs/`). Past sessions stay searchable from inside the agent via `recall()`.

3. **Built to protect your attention.** Prose breaks at natural clause boundaries with [CodeShape](https://codeshape.vercel.app/) so dense replies scan cleanly instead of turning into a wall of text. Tool runs stay collapsed to a single quiet line until you expand them (`Ctrl+O`), and you can park follow-up thoughts mid-turn without interrupting active work.

## Install

The public repository and compiled executable use the name `simplex-agent`.

Install the latest prebuilt binary (macOS arm64/amd64, Linux arm64/amd64) with SHA-256 verification:

```sh
curl -fsSL https://raw.githubusercontent.com/mikeyobrien/simplex-agent/main/install.sh | sh
```

Optional overrides:

```sh
SIMPLEX_VERSION=v0.1.0 SIMPLEX_INSTALL_DIR=/usr/local/bin \
  curl -fsSL https://raw.githubusercontent.com/mikeyobrien/simplex-agent/main/install.sh | sh
```

### Build from source

Install [Zig 0.17.1](https://ziglang.org/download/), then build and run from the repository root:

```sh
zig build
zig build run
```

Zig downloads pinned dependencies on the first build with an empty cache and reuses them on subsequent builds. The compiled binary is written to `zig-out/bin/simplex-agent`.

## Providers & model selection

Select a provider and model together with `--model provider/model`, `SIMPLEX_MODEL=provider/model`, or the `model` key in `.simplex/config.json` (for example, `simplex-agent config set model openai/gpt-5.3-codex`). The first `/` separates the provider from the model ID; any additional slashes belong to the ID. Configure connection settings separately (`base_url`, `region`, `api_key`).

In the TUI, `/models [filter]` lists qualified entries across configured providers. Filter by provider prefix (`/models bedrock`) or model substring (`/models sonnet`). `/model provider/model` switches both at once and saves the selection; `/model <slug>` stays on the active provider.

### Amazon Bedrock

Unified provider covering both Bedrock Runtime (`ConverseStream`: Anthropic Claude, Amazon Nova, Meta Llama, Cohere, Mistral, and cross-region inference profiles `us.*`/`eu.*`/`global.*`) and Bedrock Mantle (OpenAI-compatible open-weight models including GPT-OSS, Qwen, GLM, DeepSeek, and Kimi). `/models` merges both catalogs and routes each model automatically. Authenticates with `AWS_BEARER_TOKEN_BEDROCK` or standard AWS IAM/CLI credentials (`aws login`, `AWS_PROFILE`, env keys) via SigV4, with explicit `maxTokens` (`SIMPLEX_BEDROCK_MAX_TOKENS`, default `8192`).

```sh
export AWS_REGION=us-east-1
export AWS_BEARER_TOKEN_BEDROCK=your-bedrock-api-key   # or standard AWS IAM/CLI credentials
simplex-agent --model bedrock/us.anthropic.claude-sonnet-4-6
# Inside the TUI: /models bedrock, then /model bedrock/<model-id>
```

### OpenAI & OpenAI-compatible endpoints

```sh
# OpenAI API (defaults to https://api.openai.com/v1 when OPENAI_API_KEY is set)
export OPENAI_API_KEY=your-api-key
simplex-agent   # then /models openai and /model openai/<model-id>

# Local or third-party servers (vLLM, Ollama, OpenRouter, etc.)
export SIMPLEX_BASE_URL=http://localhost:8000/v1
export SIMPLEX_MODEL=openai/your-model-name
export SIMPLEX_API_KEY=your-api-key   # optional for local servers
```

### ChatGPT OAuth

```sh
simplex-agent login        # or run /login inside the TUI
simplex-agent --model chatgpt/gpt-6.2-sol
# Inside the TUI: /models chatgpt, then /model chatgpt/<model-id>
```

### ACP frontend

Runs Simplex as a TUI frontend for an external ACP agent while routing execution through `simplex-agent mcp serve` so tool calls, prose formatting, and session telemetry stay unified.

```sh
simplex-agent --model agy/gemini-4-neon   # override binary via SIMPLEX_AGY_BIN
```

### Background shell jobs

In either Native or ACP mode, `await bash(command, { background: true })` starts a job and returns its `jobId` without waiting. `waitMs` waits up to that many milliseconds before yielding an ID; if the command finishes first it returns the normal Bash result. `timeoutMs` and `idleTimeoutMs` still govern the command after it yields.

Use `jobs.list()` and `jobs.status(jobId)` to inspect jobs. `jobs.tail(jobId, bytes = 4096)` returns the latest stdout and stderr (up to 16 KiB per stream). `jobs.send(jobId, text, close = false)` queues exact stdin bytes and optionally closes the pipe after writing; passing `stdin` when starting Bash instead closes it after that initial input. `jobs.kill(jobId)` terminates the process group. Jobs remain available across codemode calls in the same turn, post a completion in the transcript, and are cleaned up at turn end or cancellation. Cleanup covers descendants in the shell process group, not processes that explicitly create their own session or process group. Run services that must outlive the turn separately.

## Usage

```sh
simplex-agent                                      # Interactive TUI (repo-local)
simplex-agent assistant [chat flags]               # Cross-repo Assistant with Work rail & delegations
simplex-agent -p "summarize git status"            # Single-turn headless run
simplex-agent -m bedrock/<model-id>                # Explicit provider and model
simplex-agent --effort high                        # none|minimal|low|medium|high|max
simplex-agent --layout calm                        # plain|clauses|codeshape|calm
simplex-agent wake --due                           # Fire overdue OS-scheduled wakes headlessly
simplex-agent wake install-timer                   # Install OS wake timer (launchd / systemd)
simplex-agent wake uninstall-timer                 # Remove installed OS wake timer
simplex-agent space <list|show|new|add|rm> [...]   # Manage Assistant Spaces (spaces.json)
simplex-agent assistant status|trigger|approve|cancel  # Control live Assistant over control.sock
simplex-agent mcp serve                            # Expose Simplex codemode & recall over stdio MCP
simplex-agent config                               # Inspect or edit .simplex/config.json
simplex-agent --help                               # Full CLI and environment reference
```

Configure external MCP servers in `~/.simplex/mcp.json`, `.mcp.json`, or `.simplex/mcp.json`, and inspect or refresh them live with `/mcp`.

### Simplex Assistant

Run `simplex-agent assistant [chat flags]` to keep one conversation and one **Work** list across repositories. Assistant stores `delegations.jsonl`, `scheduler.lock`, `control.sock`, `spaces.json`, `USER.md`, foreground journals (`.simplex/sessions/` and `.simplex/blobs/`), and managed `worktrees/<dlg_id>/` under `${SIMPLEX_HOME:-$HOME/.simplex}/assistant/`. Override that directory with `SIMPLEX_ASSISTANT_DIR` or `--assistant-dir <path>` (the flag takes precedence). A second session using the same state directory can view work but cannot modify delegations.

Assistant's foreground workspace defaults to its state directory. To use a dedicated workspace instead, run `simplex-agent config set assistant.workspace /absolute/path`. Assistant loads global `AGENTS.md`, its personal `AGENTS.md` (or the configured workspace's repo layers), an explicit `SIMPLEX_AGENTS_FILE` if set, and its foreground-only `USER.md` profile. It never automatically loads instructions from the launch directory.

The launch directory is the default delegation target. In `delegate.start({ title, goal, place, cwd, isolation })`, target a registered Space (`place`) or an absolute/relative `cwd`. Workers load target checkout instructions without Assistant's personal `AGENTS.md` or `USER.md` (local workers also load global `AGENTS.md` and optional `SIMPLEX_WORKER_AGENTS_FILE`; `container` and `remote` workers load only instructions inside their isolated workspace). With `isolation: "worktree"`, Simplex creates a managed Git worktree under `<assistant_dir>/worktrees/<dlg_id>/` (failing fast with `WorktreeBaseUnavailable` on non-Git directories rather than downgrading). **Work** docks on the left at 98 columns and expands at 118 columns to show Needs You, live progress, and recent outcomes. It hides when no work is active or waiting on you. Use `Ctrl+B` to pin or collapse it, or `Ctrl+W` to open the full Work inspector at any width. Click a job in the wide rail for a quick peek; `Esc` closes it without losing your draft. The full inspector shows repository names when work spans multiple repositories.

Assistant also ships with **Scheduled Wakes** (wall-clock timers, dependency barriers, zero-token watch probes, and soft budget alarms), **Deterministic Backpressure Gates** (shell checks enforced outside the LLM before completion), **OS wake timers** (`simplex-agent wake --due` / `install-timer`), **inbound `control.sock` triggers** (strictly advisory, limited to `readonly` or `worktree`), **local container profiles** (`podman`/`docker`), **remote SSH profiles** (`remotes.<name>` in global `~/.simplex/config.json`, with zero silent local-host fallback), and **`agy` ACP workers** (`shared`, `readonly`, and `worktree` boundaries with pinned model/effort and a worker-scoped MCP bridge).

Plain `simplex-agent` remains repo-local. See [Assistant Mode](docs/assistant-mode.md), [Assistant & Isolation Boundaries](docs/assistant-and-isolation.md), and [Scheduled Wakes & Backpressure Gates](docs/wakes-and-loops.md).

### Sending images

In the TUI, press **Ctrl+V** (or **Cmd+V** on macOS) to attach a clipboard image. You can also paste or drag in a local PNG, JPEG, WebP, or GIF path, even if the terminal quotes or escapes spaces in it. Press **Enter** to send with or without text, or **Backspace** on an empty composer to remove the last attachment.

A draft can hold up to eight images and 20 MiB total. The transcript shows attachment badges, with inline PNG previews in Kitty-compatible terminals. Image prompts need an image-capable model or ACP agent; Simplex journals the original attachment bytes separately under `.simplex/blobs/`.

### Interactive commands

| Command | Action |
| --- | --- |
| `/models [filter]`, `/model <provider/model>` | Browse catalogs and switch provider and model together |
| `/effort <level>`, `/thinking [on\|off]` | Adjust reasoning effort and model thinking visibility |
| `/layout <mode>`, `/tool-cards <mode>` | Switch prose (`codeshape`, `calm`, `clauses`, `plain`) and tool-card (`compact`, `codeshape`) layouts |
| `/show-tools [true\|false]` | Show or hide nested codemode tool cards (hidden by default); omit the value to toggle |
| `/mcp` | Inspect, refresh, list tools on, or stop lazy MCP servers |
| `/recall <query>` | Search past workspace sessions from the local journal |
| `/stats [session\|project\|global]` | View read-only session telemetry |
| `/hooks` | Show effective global lifecycle hooks and warn if workspace hooks were ignored |
| `/learn [prompt]` | Create or update a reusable skill; omit the prompt to distill recent work |
| `/skills`, `/skill:<name> [prompt]` | List discovered skills or invoke one directly |
| `/config`, `/status`, `/clear`, `/help` | Manage settings, inspect session state, start fresh, or list commands |

In Assistant mode, these commands also work without a model turn:

| Command | Action |
| --- | --- |
| `/wake 15m <goal>`, `/wake 09:00 <goal>`, `/wake list` | Schedule a wake or list armed and overdue wakes; clock times use local time |
| `/wake watch --cmd "<cmd>" <goal>` / `/wake watch <interval> <cmd> -- <goal>` | Arm a zero-token shell probe that wakes on change (default 30s, minimum 5s) |
| `/wake now #N`, `/wake snooze #N 30m`, `/wake drop #N` | Fire, delay, or disarm a wake |
| `/handoff <goal>` | Schedule an immediate fresh-context worker handoff |
| `/space ...`, `/spaces` | Manage registered Assistant Spaces in `spaces.json` (aliases: `/area`, `/project`, `/areas`) |
| `/work`, `/recap [space\|global]` | Open the grouped Work inspector (`Ctrl+W`) or recap a Space or global activity |
| `/open #N`, `/steer #N <instruction>`, `/answer #N <reply>`, `/done #N`, `/cancel #N` | Inspect, revise, answer, accept, or cancel a delegation or wake |

Type `/` at the start of the composer to open the command picker. Keep typing to filter, and use ↑/↓ (or Ctrl+P/Ctrl+N) to choose a command. Tab inserts it with a trailing space so you can add arguments; Enter completes and runs it under the usual submission rules. Esc closes the picker without changing the draft or cancelling a running turn.

Use `/config set show_tools true` to keep nested cards visible across restarts.

### Learning skills

Run `/learn Capture our release checklist as a project skill` to turn a workflow into a reusable `SKILL.md`. Bare `/learn` asks the agent to distill a repeatable workflow from the current session or recent work. If there is nothing clear to capture, it asks for direction. Both forms start a normal agent turn in Native and ACP modes. If a turn is already running, the command stays in the composer; submit it again when the turn ends.

The agent checks for an existing skill in the intended scope before creating one. By default, it writes new repo-specific skills to `.agents/skills/<name>/SKILL.md` at the repo root (the working directory outside Git) and new general skills to `~/.agents/skills/<name>/SKILL.md`. It reports the exact file path, skill name, and when to use it.

`/skills` and `/skill:<name>` rediscover skills on each use, so you can list or invoke a new skill immediately. Simplex builds its automatic skill inventory at startup; restart it to advertise newly added skills or changed descriptions to the Native model automatically.

## Benchmarks

On the full 87-task [Terminal-Bench 2.1](https://huggingface.co/spaces/harness-hub/harness-leaderboard) suite running `Inkling-2-Mini` (`W4A16-g128-gptq`, `SIMPLEX_EFFORT=xhigh`), Simplex scores **`59.77%` (`52 / 87`)** under strict `1.0×` timeouts (`58.62%` / `51 / 87` requiring zero timeout exceptions; `56.32%` / `49 / 87` prior to de-queuing `-n 6` GPU-contention timeouts), placing ahead of all 20 harnesses on the Harness Leaderboard (`grok-build` `55.17%`, `copilot-cli` / `cline` `54.79%`, `codex` `52.11%`, `pi` `50.19%`, `claude-code` `49.04%`) and leading on both `medium` (`73.6%`) and `hard` (`33.3%`) tasks. All 52 passing transcripts were audited with zero integrity violations.

See [benchmarks/terminal-bench-2.1/README.md](benchmarks/terminal-bench-2.1/README.md) for the full methodology, strict `1.0×` verification breakdown, per-task [results.json](benchmarks/terminal-bench-2.1/results.json), and reproducible [Harbor adapter](benchmarks/terminal-bench-2.1/simplex_harbor_agent.py).

## Further reading

| Document | Topic |
| --- | --- |
| [Documentation Site](https://mikeyobrien.github.io/simplex-agent/) | Interactive overview, Quick Start, architecture, and workflow reference |
| [VISION.md](VISION.md) | Native and ACP execution modes |
| [docs/architecture.md](docs/architecture.md) | Process boundaries, host APIs, module map, and core invariants |
| [docs/assistant-mode.md](docs/assistant-mode.md) | Assistant mode, Work rail, delegations, and transcript inspection |
| [docs/assistant-and-isolation.md](docs/assistant-and-isolation.md) | Role-scoped `AGENTS.md`/`USER.md`, worktrees, container & remote SSH profiles, trust boundaries, and ACP workers |
| [docs/wakes-and-loops.md](docs/wakes-and-loops.md) | Scheduled wakes, fresh handoffs, backpressure gates, and OS timers |
| [docs/codeshape.md](docs/codeshape.md) | CodeShape terminal prose renderer |
| [docs/mcp.md](docs/mcp.md) | Lazy MCP discovery inside `codemode` |
| [docs/loop-guard.md](docs/loop-guard.md) | Why Simplex avoids fixed step caps (`src/agent/turn_policy.zig`) |
| [docs/recall-efficiency.md](docs/recall-efficiency.md) | Journal search and bounded reads |
| [docs/rex-integration.md](docs/rex-integration.md) | Rex terminal split-pane file link integration |
| [docs/rex-reload.md](docs/rex-reload.md) | Safe in-place Simplex reload inside a Rex pane |
| [docs/eval.md](docs/eval.md) | Local harness evaluation |
| [benchmarks/terminal-bench-2.1/README.md](benchmarks/terminal-bench-2.1/README.md) | Full 87-task Terminal-Bench 2.1 evaluation & Harbor adapter |

## Development

```sh
zig build lint-check
zig build test
zig build
```

### Cutting a release

Tagging `v*` triggers [.github/workflows/release.yml](.github/workflows/release.yml), which runs lint and tests on Linux and macOS, cross-compiles all four release archives (`darwin-arm64`, `darwin-amd64`, `linux-amd64`, `linux-arm64`) with `SHA256SUMS.txt`, and publishes a GitHub Release:

```sh
git tag v0.1.0
git push origin v0.1.0
```

You can also trigger a release manually via `gh workflow run release.yml -f tag=v0.1.0`.

## Acknowledgements

- [Pi](https://github.com/badlogic/pi-mono) inspired much of Simplex's minimal harness design, lazy MCP discovery, and interactive loop.
- [CodeShape](https://codeshape.vercel.app/) by [@oynickj](https://x.com/oynickj) inspired Simplex's clause-shaped terminal prose renderer.

## License

MIT. See [LICENSE](LICENSE).
