# simplex

simplex is a terminal coding agent written in Zig. Its public repository and executable use the name `simplex-agent`.

## Getting started

Install [Zig 0.17.1](https://ziglang.org/download/), then build and run from the repository root:

```sh
zig build
zig build run
```

Zig downloads the pinned QuickJS-ng source on the first build with an empty cache. Subsequent builds reuse the cached source. The compiled executable is written to `zig-out/bin/simplex-agent`.

## Providers & configuration

Configure a provider via environment variables, CLI flags, or `.simplex/config.json` (`simplex-agent config`):

- **OpenAI-compatible endpoint (`--provider openai`)**
  ```sh
  export SIMPLEX_BASE_URL=http://localhost:8000/v1
  export SIMPLEX_MODEL=your-model-name
  export SIMPLEX_API_KEY=your-api-key # optional for local servers
  ```
- **ChatGPT OAuth (`--provider chatgpt`)**
  ```sh
  simplex-agent login        # or: simplex-agent login --no-browser
  simplex-agent --provider chatgpt
  ```
- **ACP frontend (`--provider agy`)**
  ```sh
  simplex-agent --provider agy   # override binary via SIMPLEX_AGY_BIN
  ```

## Usage

```sh
simplex-agent                           # Interactive TUI
simplex-agent -p "summarize git status" # Single-turn headless run
simplex-agent --effort high             # none|minimal|low|medium|high|xhigh
simplex-agent --layout calm             # ordinary|clause_breaks|codeshape|calm
simplex-agent mcp serve                 # Expose Simplex codemode & recall over stdio MCP
simplex-agent --help                    # Full CLI and environment reference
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

## License

MIT — see [LICENSE](LICENSE).
