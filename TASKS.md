# MCP support with codemode

**Done when:** Simplex discovers and calls configured MCP servers lazily inside QuickJS `codemode` via `mcp.servers()`, `mcp.search()`, `mcp.describe()`, and `mcp.call()` with zero upfront schema bloat, durable `mcp_call`/`mcp_result` journal records, lossless >32 KiB blob spilling, live nested `◇` TUI cards, and `/mcp` slash commands.

## M1: Stdio MCP, lazy lifecycle, metadata cache, and QuickJS integration

- [x] **1. Implement `src/mcp/config.zig` and `src/mcp/cache.zig`.** Load layered `~/.simplex/mcp.json`, `<workspace>/.mcp.json`, and `<workspace>/.simplex/mcp.json` with `${ENV}` expansion, `allowTools`/`denyTools` filtering, lifecycle settings (`lazy`/`keep-alive`/`eager`), and SHA-256 config fingerprinting. Persist `~/.simplex/mcp-cache.json` and support offline lexical `search` and `describe`. **Check:** unit tests verify precedence merging, env expansion without leaking secrets into cache, fingerprint invalidation on arg change, and offline keyword search ranking without spawning processes.
- [x] **2. Implement `src/mcp/protocol.zig`, `src/mcp/transport_stdio.zig`, and `src/mcp/manager.zig`.** Implement JSON-RPC 2.0 `initialize`/`notifications/initialized`/`tools/list`/`tools/call`/`notifications/cancelled`, `pgid=0` stdio subprocess transport with poll-based cancellation and stderr ring buffer, lazy connection pool with idle reaping, and 32 KiB inline + `.simplex/blobs/` lossless spilling. **Check:** integration tests against a fake local stdio MCP server verify lazy connect on first call, cache-backed `search`/`describe` without spawning, tool allow/deny enforcement, >32 KiB blob spill, `Ctrl+C` cancellation terminating a slow call promptly, and clean error reporting when a server crashes.
- [x] **3. Add durable `mcp_call` and `mcp_result` events to `src/journal/event_log.zig`.** Persist `mcp_call` before dispatch and linked `mcp_result` before returning to JS, and detect unresolved `mcp_call` offsets on startup (surfaced without automatic retry). **Check:** journal recovery test interrupts an `mcp_call` before `mcp_result` and verifies startup reports the unresolved offset while preserving earlier records.
- [x] **4. Expose `mcp` host namespace in QuickJS `codemode`.** Extend `src/quickjs/qjs_shim.{h,c}` and `src/agent/codemode.zig` with synchronous `mcp.servers()`, `mcp.search()`, `mcp.describe()`, and `mcp.call()`, wired to the session's `McpManager`, journal, and nested TUI observer. **Check:** end-to-end `codemode` test runs a single JS script that searches, describes, calls, and filters a fake stdio MCP server, returning only the filtered result and persisting linked `mcp_call`/`mcp_result` records.
- [x] **5. Wire `/mcp` slash commands, nested `◇` tool cards, prompt inventory, and runtime lifecycle.** Add `◇` glyph in `src/tui/tool_card.zig`, append a 1-line MCP server inventory to the system prompt when configured, add `/mcp [status|tools|refresh|stop]` in `src/agent/commands.zig`, and initialize/reap/close `McpManager` in `src/main.zig`. **Check:** `zig build lint-check`, `zig build test`, `zig build`, and live preview `/mcp` verification all pass.

## M2: Remote Streamable HTTP transport (follow-up)

- [ ] **6. Implement `src/mcp/transport_http.zig`.** Support Streamable HTTP (`POST` JSON-RPC, SSE response streams, `Mcp-Session-Id`, `${ENV}` header expansion) through the same `McpManager` interface. **Check:** local HTTP test server verifies `initialize`, `tools/list`, `tools/call`, SSE streaming responses, and session header propagation.

## M3: Resources, stats, and hotspots (follow-up)

- [ ] **7. Add MCP resources, `/stats` MCP metrics, and hotspot tracking.** Expose `mcp.resources()` / `mcp.readResource()`, include MCP reliability & server breakdowns in `/stats`, and surface recurring MCP error patterns in `/hotspots`. **Check:** unit tests verify resource reads, `/stats` aggregation, and hotspot citations without exposing raw payloads.

## Follow-up: codemode workspace diffs

- [ ] **Prototype and benchmark per-call workspace diffs.** See [the design and prior art](docs/codemode-diffs.md). **Check:** an already-dirty file shows only the call-window delta without changing the real index; large-repo no-op and edit fixtures quantify latency and preview limits before default enablement.

## Follow-up: Rex file links

- [ ] **Verify click routing and prototype Rex file links.** See [the Rex integration design](docs/rex-integration.md). **Check:** a physical click opens exactly one right-hand editor pane at the requested line; drag, web links, and non-Rex behavior are unchanged.
