# MCP Support with Code Mode

Simplex integrates Model Context Protocol (MCP) servers through its QuickJS `codemode` sandbox, modelled after Pi's lazy/on-demand discovery philosophy (`pi-mcp-adapter` + Pi 1.0 Code Mode).

## Design Goals

1. **Zero upfront schema tax.** Simplex keeps `codemode` as the single model-facing tool. Configured MCP servers are summarized in a single line of the system prompt (`MCP servers: postgres (12 tools), linear (18 tools).`) rather than dumping thousands of tokens of JSON schemas into every request.
2. **Lazy lifecycle and offline discovery.** Servers default to `lifecycle = "lazy"` (dormant at startup, spun up only on a tool call, a cold tool description, or a resource operation, disconnected after `idleTimeoutSec`). A local metadata cache (`~/.simplex/mcp-cache.json`) lets `mcp.servers()`, `mcp.search()`, and `mcp.describe()` run instantly without launching subprocesses.
3. **Programmatic orchestration and filtering.** Scripts inside QuickJS can search tools, inspect schemas, chain multiple MCP calls with `bash()` and `recall()`, filter large payloads in JS, and return only the condensed answer to the model.
4. **Crash-safe journaling and lossless blobs.** Tool calls and resource operations write a durable `mcp_call` event before dispatch and a linked `mcp_result` event before returning to JS. Response text larger than 32 KiB spills losslessly to `.simplex/blobs/` while keeping inline previews bounded.

## QuickJS Host API

Inside a `codemode` script, `mcp` provides async host methods alongside `bash()` and `recall()`:

- `mcp.servers()` → `[{ name, status, lifecycle, toolCount, transport }]`
  - Reads configuration and cached metadata only; never starts dormant servers.
- `mcp.search(query, options?)` → `[{ server, tool, description, score }]`
  - `options`: `{ server?: string, limit?: number }` (default `limit = 8`).
  - Lexical search across the cached catalog (and any currently connected server catalogs); never wakes dormant servers.
- `mcp.describe(server, tool)` → `{ server, tool, description, inputSchema }`
  - Returns cached schema when available; connects lazily and populates the cache if the server has no warm cache entry.
- `mcp.call(server, tool, args?)` → `{ ok, isError, text, structuredContent, content, textBytes, textTruncated, textBlob, elapsedMs }`
  - Lazily connects if dormant, validates `allowTools` / `denyTools`, journals `mcp_call`, sends JSON-RPC `tools/call`, spills >32 KiB or non-UTF-8 text to `.simplex/blobs/`, journals `mcp_result`, and returns the result object.
- `mcp.resources(server?)` → `[{ server, uri, name, description?, mimeType?, ... }]`
  - Lists resources from one configured server or, if omitted, all configured servers. Connects on demand, skips servers that don't advertise resources, and follows pagination. Listing rejects on server errors or if the per-server limit (32 pages or 16 MiB) is exceeded; use a server name to isolate a failing catalog.
- `mcp.readResource(server, uri)` → `{ ok, isError, contents, text, textBytes, textTruncated, textBlob, elapsedMs }`
  - Sends the URI to the named server; Simplex does not open the URI locally. `contents` preserves MCP text and base64 `blob` entries. `text` is a joined text preview, with the same spill behavior as tool calls. Resource access uses the server's permissions; `allowTools` and `denyTools` apply only to tool calls.

## Configuration

Simplex loads and merges MCP server definitions in precedence order (later overrides earlier by server name):

1. Global: `$SIMPLEX_HOME/mcp.json` or `~/.simplex/mcp.json`
2. Workspace compatibility fallback: `<workspace>/.mcp.json`
3. Workspace local: `<workspace>/.simplex/mcp.json`

```json
{
  "mcpServers": {
    "postgres": {
      "command": "npx",
      "args": ["-y", "@modelcontextprotocol/server-postgres"],
      "env": { "DATABASE_URL": "${DATABASE_URL}" },
      "lifecycle": "lazy",
      "idleTimeoutSec": 600,
      "callTimeoutSec": 60,
      "allowTools": ["query", "describe_table"],
      "denyTools": []
    },
    "linear": {
      "url": "https://mcp.linear.app/mcp",
      "headers": { "Authorization": "Bearer ${LINEAR_API_KEY}" },
      "lifecycle": "lazy",
      "idleTimeoutSec": 600
    }
  }
}
```

- `${VAR}` references inside `env` and `headers` are expanded from the process environment at connection time and are never persisted to caches or session logs.
- Lifecycles:
  - `lazy` (default): connect on demand, close after `idleTimeoutSec`.
  - `keep-alive`: connect on demand, keep alive until session exit or `/mcp stop`.
  - `eager`: connect at startup.

## Metadata Cache

`~/.simplex/mcp-cache.json` (or `$SIMPLEX_HOME/mcp-cache.json`) stores per-server tool catalogs keyed by server name and a SHA-256 fingerprint of the server's structural configuration (`command`, `args`, `url`, `env` keys, `allowTools`, `denyTools`). Changing server configuration invalidates that server's cached metadata automatically.

Discovery shares one `callTimeoutSec` budget across up to 32 `tools/list` pages. Simplex replaces the catalog only when the server finishes within those limits. If the server repeats a cursor, requests a 33rd page, or times out, the previous catalog stays available. Run `/mcp status` to see the reason.

## Architecture (`src/mcp/`)

```text
src/mcp/
├── config.zig            # Layered mcp.json loading, ${ENV} interpolation, config fingerprint
├── cache.zig             # mcp-cache.json persistence and lexical search
├── protocol.zig          # JSON-RPC 2.0 framing, initialize, tools/list, tools/call, resources/list, resources/read
├── transport_stdio.zig   # pgid=0 subprocess, NDJSON stdio, stderr ring buffer, cancel/timeout
├── transport_http.zig    # (M2) Streamable HTTP (POST + SSE + Mcp-Session-Id)
└── manager.zig           # Mutex-protected session pool, lazy connect, idle reaper, blob spill
```

## Durability, Cancellation, and TUI

- **Journal (`src/journal/event_log.zig`):** `mcp_call` and `mcp_result` mirror `bash_call` and `bash_result`. An interrupted `mcp_call` without a matching `mcp_result` is reported on startup and never automatically retried.
- **Cancellation:** `Ctrl+C` sends JSON-RPC `notifications/cancelled` for the in-flight request and terminates a non-responsive stdio server's process group (`-pid`, `SIGTERM` → `SIGKILL`) so control returns immediately.
- **TUI (`src/tui/tool_card.zig`):** Nested MCP operations render live under the parent `λ` card with the `◇` glyph (`◇ server.tool  {...}  42ms`), expandable with `Ctrl+O`.
- **Slash commands (`src/agent/commands.zig`):**
  - `/mcp` or `/mcp status` — show configured servers, lifecycle, state, and cached tool counts.
  - `/mcp tools [server]` — list cached tools without waking dormant servers.
  - `/mcp refresh [server]` — update cached tools, then close any lazy session opened just for the refresh, even on failure. A failed server keeps its previous catalog. The summary names up to eight failures and distinguishes connection errors from `tools/list` errors. An unknown name starts no servers.
  - `/mcp stop [server]` — stop running server process(es).
  - `/stats [session|project|global]` — show overall MCP reliability and per-server successes, failures, and unresolved calls for the lifetime, 30-day, and 7-day windows.
