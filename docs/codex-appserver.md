# Native Codex App-Server Backend

Simplex includes a native single-binary Zig client for OpenAI Codex's \`codex app-server\` (JSON-RPC 2.0 over stdio), exposed under the \`codex/\` provider prefix (distinct from \`codex-acp/\`).

## Prerequisites & Setup

1. Install Codex CLI so \`codex\` is available on \`PATH\` or at \`~/.local/bin/codex\`, or set \`SIMPLEX_CODEX_BIN=/absolute/path/to/codex\`.
2. Sign in with \`codex login\` so Codex's OAuth credentials in \`~/.codex/auth.json\` (or \`$CODEX_HOME/auth.json\`) are valid.

Simplex spawns \`codex app-server\` with an allowlisted environment that preserves \`HOME\`, \`CODEX_HOME\`, \`PATH\`, locale, XDG, and proxy/TLS certificate variables while stripping unrelated secrets (such as AWS, Anthropic, or GitHub tokens).

## Usage

- **Interactive TUI:** \`simplex-agent -m codex/gpt-6.3-astra\` or \`simplex-agent -m codex/default\`
- **Headless mode:** \`simplex-agent -m codex/gpt-6.3-astra -p "Summarize recent session findings"\`
- **In-session switching & discovery:**
  - \`/models codex\` discovers advertised models via \`model/list\`
  - \`/model codex/<id>\` or \`/model codex/default\` switches models
  - \`/think <effort>\` updates reasoning effort on subsequent turns
  - \`/acp reset\` resets the active Codex thread and process
- **Assistant delegation workers:**
  - \`delegate.models({ provider: "codex" })\` lists advertised Codex models
  - \`delegate.start({ model: "codex/gpt-6.3-astra", isolation: "read-only" | "worktree" | "shared", cwd: "..." })\`

## Architecture & Automatic Simplex MCP Recall Wiring

- **Direct Zig JSON-RPC 2.0 client (\`src/codex_appserver/\`):**
  - \`src/codex_appserver/protocol.zig\` encodes and decodes \`initialize\`, \`initialized\`, paginated \`model/list\`, \`thread/start\`, \`turn/start\`, \`turn/steer\`, \`turn/interrupt\`, streaming notifications (\`item/agentMessage/delta\`, \`item/reasoning/*\`, \`item/started\`, \`item/completed\`, \`thread/tokenUsage/updated\`, \`turn/completed\`), and server approval requests.
  - \`src/codex_appserver/client.zig\` manages the \`codex app-server\` child process group via \`stdio_rpc.Transport\` and Simplex's \`external/bridges.BridgeServers\`.
- **Automatic MCP injection:**
  - Simplex passes \`-c mcp_servers.simplex.*\` overrides pointing at the running \`simplex-agent mcp serve\` binary with \`cwd\` set to the active workspace and bridge socket env vars attached.
  - Interactive and headless sessions expose \`recall_search\`, \`recall_read_event\`, \`recall_read_turn\`, \`codemode\`, and \`park\` natively to Codex models.
  - Assistant delegation workers attach the job-scoped \`codemode\` bridge so \`recall()\`, \`readFile()\`, \`writeFile()\`, \`bash()\`, and \`delegate.*\` enforce the job's isolation boundary.
- **Sandbox & approval mapping:**
  - \`isolation: "read-only"\` maps to Codex \`sandbox: "read-only"\`; \`shared\`, \`worktree\`, and interactive/headless sessions map to \`sandbox: "workspace-write"\`.
  - Any unexpected server approval or elicitation request is declined cleanly without hanging the turn.
- **Journal mirroring:**
  - Turns run through \`src/acp/turn.zig\`, streaming prose, reasoning, and tool cards to the TUI while mirroring \`user_request\`, \`model_reply\` (including token usage deltas), and bracketed \`mcp_call\`/\`mcp_result\` and \`bash_call\`/\`bash_result\` records into \`.simplex/sessions/*.jsonl\` (with >32 KiB output spilled to \`.simplex/blobs/\`).

## Offline Verification

Unit and integration tests use the deterministic offline fake server in \`src/codex_appserver/fake_appserver.py\` and run under \`zig build test\`.
