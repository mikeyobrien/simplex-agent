# Simplex

[![CI](https://github.com/mikeyobrien/simplex-agent/actions/workflows/ci.yml/badge.svg)](https://github.com/mikeyobrien/simplex-agent/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/mikeyobrien/simplex-agent)](https://github.com/mikeyobrien/simplex-agent/releases)

Simplex is a single-binary terminal coding agent. Run it in a repository to investigate a failure, edit code, or run tests. When you have work across repositories, start **Assistant Mode**: delegate tasks in the background and keep one conversation for questions, decisions, and results.

![Simplex terminal session with a collapsed tool run and a formatted reply](docs/assets/banner.png)

## Install

Install the latest release on macOS or Linux (arm64 or amd64):

```sh
curl -fsSL https://raw.githubusercontent.com/mikeyobrien/simplex-agent/main/install.sh | sh
```

To build from source, install [Zig 0.17.1](https://ziglang.org/download/) and run:

```sh
git clone https://github.com/mikeyobrien/simplex-agent.git
cd simplex-agent
zig build
```

The executable is `zig-out/bin/simplex-agent`. Put it on your `PATH` to use the commands below.

## Quick start

From the repository you want to work on, sign in with ChatGPT and start a session:

```sh
simplex-agent login
simplex-agent --model chatgpt/gpt-6.2-sol
```

Try asking **“How do I run the tests in this repository?”** Expand a tool run with `Ctrl+O` to see what Simplex checked. For a single answer without opening the interactive interface, use `simplex-agent -p "Summarize the changes in this checkout"` with your configured model.

To refine a prompt before sending it, press `Ctrl+D` on your draft or type `/deepen <draft>`. Review the rewrite, or press `Ctrl+Z` to restore the original.

### Providers and configuration

- **OpenAI:** Set `OPENAI_API_KEY`. For a local or third-party OpenAI-compatible endpoint, set `SIMPLEX_BASE_URL` and, if needed, `SIMPLEX_API_KEY`. Select the model as `openai/<model-id>`.
- **Amazon Bedrock:** Set `AWS_REGION` and use your AWS credentials or `AWS_BEARER_TOKEN_BEDROCK`. Select `bedrock/<model-id>`.
- **Bedrock output limit:** Each Bedrock Converse reply may use up to the model's maximum output: 128000 tokens for Claude Fable 5.x, Opus 4.6 and later, Sonnet 5 and later, and Haiku 5.5; 64000 for Sonnet 4.6 and the Claude 4.5 models; 32000 for Opus 4.1. Other models get 8192. Set `SIMPLEX_BEDROCK_MAX_TOKENS` to use one limit for every model.
  - Simplex does not send a thinking or effort setting to Converse models, so `--effort` has no effect on them.
  - The limit covers the reply text, tool-call arguments, and any reasoning the model does on its own. Some models reason on Converse without being asked and do not return that reasoning. If it uses the whole limit, the reply comes back empty.
  - If input and output together would not fit the model's context window, Simplex lowers the limit for that request, but not below 8192.
  - If Bedrock refuses the limit as above the model's maximum, Simplex retries once at the maximum Bedrock states. If that fails too, the error names the refused limit. The request is not retried through Bedrock Mantle.
  - Bedrock counts the full limit against your tokens-per-minute quota when a request starts and gives back the unused part later. If many parallel requests are throttled, set a lower `SIMPLEX_BEDROCK_MAX_TOKENS`.
  - Models served through Bedrock Mantle receive `--effort`, use the service's own output limit, and ignore `SIMPLEX_BEDROCK_MAX_TOKENS`.
  - A tool call cut off at the limit is not run. Simplex asks the model to split the work, and background workers are told to write large files across several calls.
- **Model selection:** In a session, use `/models` to browse and `/model <provider/model>` to switch and save. From the shell, use `--model` for a run, `SIMPLEX_MODEL` for your environment, or `simplex-agent config set model <provider/model>` to save a default.
- **Project instructions:** Put build commands, conventions, and other guidance for the agent in your repository’s `AGENTS.md`.

## Working in a repository

| Feature | What you can do |
| --- | --- |
| **CodeMode** | Ask Simplex to combine file edits, shell commands, and checks in one task. For example, ask it to run a failing test, find the cause, and verify the fix. |
| **Recall** | Use `/recall <query>` to find an earlier decision or test result in this workspace’s past sessions. |
| **Skills** | Turn a repeatable workflow into a skill with `/learn Capture our release checklist`. List skills with `/skills`, or use slash autocomplete to run `/skill:<name>`. Skill changes reload without restarting. |
| **MCP** | Connect external tools and resources using the Model Context Protocol. Configure project servers in `.mcp.json` or personal servers in `~/.simplex/mcp.json`; inspect them with `/mcp`. |
| **Hooks** | Run your own commands at lifecycle events. Use `/hooks` to see which global hooks apply; a project cannot enable hooks on your behalf. |

## Working across repositories

Run `simplex-agent assistant` to open Assistant Mode. For example, ask **“Update the install guide in a separate worktree while I review the release notes.”** Open **Work** (`Ctrl+T`) to inspect progress, steer a task, or answer a worker’s question without leaving the conversation.

- **Spaces** give project directories names so you can delegate to a repository without changing directories. Use `/space` to manage them and `/spaces` to list them.
- **Isolation** lets you choose where a worker operates: use a shared checkout for direct edits, read-only mode for inspection, or a Git worktree to keep changes out of your current checkout. Use a configured container or remote SSH profile when the worker should run elsewhere. Local `readonly` is advisory and does not block writes. A worktree separates Git changes; it is not a security sandbox.
- **Wakes** bring a task back at a time you choose or when a watched condition changes. Try `/wake 15m Check the build status` and `/wake list`. To enable timed wakes when the interface is closed, run `simplex-agent wake install-timer`.

Type `/help` in a session for interactive commands, or run `simplex-agent --help` for CLI options.

## Documentation

- [Assistant Mode](docs/assistant-mode.md) — delegating, steering, and reviewing work.
- [Assistant Daemon & Remote Web PWA](docs/assistant-daemon.md#3-web-pwa-connecting-to-a-remote-daemon-over-loopback) — running the background daemon and connecting to a remote Web PWA safely over loopback (SSH tunnel or Tailscale Serve).
- [Isolation boundaries](docs/assistant-and-isolation.md) — choosing a workspace and understanding worker access.
- [Wakes and completion checks](docs/wakes-and-loops.md) — scheduling follow-ups and requiring checks before a task finishes.
- [MCP setup](docs/mcp.md) — connecting tool servers and using Simplex as an MCP server.
- [Architecture](docs/architecture.md) — how CodeMode, providers, and sessions work.
- [Terminal-Bench results](benchmarks/terminal-bench-2.1/README.md) — benchmark results and methodology.

## License

[MIT](LICENSE).
