# simplex

simplex is a terminal coding agent written in Zig. Its public repository and executable use the name `simplex-agent`.

## Install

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

Zig downloads the pinned QuickJS-ng source on the first build with an empty cache. Subsequent builds reuse the cached source. The compiled executable is written to `zig-out/bin/simplex-agent`.

## Providers & model selection

Simplex ships with **no hardcoded default model or endpoint**. Configure a provider and select a model via environment variables, CLI flags, `.simplex/config.json` (`simplex-agent config`), or interactively inside the TUI (`/provider`, `/models`, `/model <id>`):

- **Amazon Bedrock (`--provider bedrock`)**
  Unified provider supporting both Bedrock Runtime (`ConverseStream`: Anthropic Claude, Amazon Nova, Meta Llama, Cohere, Mistral, cross-region inference profiles `us.*`/`eu.*`/`global.*`) and Bedrock Mantle (OpenAI-compatible open-weight models like GPT-OSS, Qwen, GLM, DeepSeek, Kimi) automatically behind one interface. `/models` merges both catalogs and routes each model to the right Bedrock surface automatically. Authenticates with `AWS_BEARER_TOKEN_BEDROCK` or standard AWS IAM/CLI credentials (`aws login`, `AWS_PROFILE`, env keys) via SigV4, with explicit `maxTokens` (`SIMPLEX_BEDROCK_MAX_TOKENS`, default `8192`).
  ```sh
  export AWS_REGION=us-east-1
  # Authenticate with a Bedrock API key OR standard AWS IAM/CLI credentials:
  export AWS_BEARER_TOKEN_BEDROCK=your-bedrock-api-key
  simplex-agent --provider bedrock
  # Inside the TUI: /models then /model <id> (or pass -m <model-id>)
  ```
- **OpenAI & OpenAI-compatible endpoints (`--provider openai`)**
  ```sh
  # OpenAI API (defaults to https://api.openai.com/v1 when OPENAI_API_KEY is set):
  export OPENAI_API_KEY=your-api-key
  simplex-agent   # then /models and /model <id>

  # Or any OpenAI-compatible server (vLLM, Ollama, OpenRouter, etc.):
  export SIMPLEX_BASE_URL=http://localhost:8000/v1
  export SIMPLEX_MODEL=your-model-name
  export SIMPLEX_API_KEY=your-api-key # optional for local servers
  ```
- **ChatGPT OAuth (`--provider chatgpt`)**
  ```sh
  simplex-agent login        # or run /login directly inside the TUI
  simplex-agent --provider chatgpt
  # Inside the TUI: /models [filter] then /model <id> (persists automatically)
  ```
- **ACP frontend (`--provider agy`)**
  ```sh
  simplex-agent --provider agy   # override binary via SIMPLEX_AGY_BIN
  ```

## Usage

```sh
simplex-agent                                      # Interactive TUI
simplex-agent -p "summarize git status"            # Single-turn headless run
simplex-agent --provider bedrock -m <model-id>     # Explicit provider and model
simplex-agent --effort high                        # none|minimal|low|medium|high|xhigh
simplex-agent --layout calm                        # ordinary|clause_breaks|codeshape|calm
simplex-agent mcp serve                            # Expose Simplex codemode & recall over stdio MCP
simplex-agent --help                               # Full CLI and environment reference
```

### Codemode, MCP, and durable journals

- **QuickJS `codemode`:** Models execute JavaScript inside a sandboxed QuickJS-ng runtime with synchronous `bash(command)`, `recall(query, limit)`, and lazy `mcp.{servers, search, describe, call}` host functions. Configure MCP servers in `~/.simplex/mcp.json`, `.mcp.json`, or `.simplex/mcp.json`, and manage them interactively with `/mcp`.
- **Lossless session journal:** Prompts, replies, executions, and tool outputs are written to per-session JSONL files under `.simplex/sessions/<uuidv7>.jsonl` in the launch directory, spilling outputs larger than 32 KiB (or binary output) losslessly to `.simplex/blobs/<sha256>`. Multiple sessions can run concurrently in the same workspace. On restart, a Bash or MCP call with no recorded result in an inactive session is reported by session ID and offset as **outcome unknown** and is never rerun automatically.

## Development

```sh
zig build lint-check
zig build test
zig build
```

### Cutting a release

Tagging `v*` triggers [.github/workflows/release.yml](.github/workflows/release.yml), which runs lint + tests on Linux and macOS, cross-compiles all four release archives (`darwin-arm64`, `darwin-amd64`, `linux-amd64`, `linux-arm64`) with `SHA256SUMS.txt`, and publishes a GitHub Release:

```sh
git tag v0.1.0
git push origin v0.1.0
```

You can also trigger a release manually via `gh workflow run release.yml -f tag=v0.1.0`.

## License

MIT — see [LICENSE](LICENSE).
