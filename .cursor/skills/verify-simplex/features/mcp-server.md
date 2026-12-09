# Stdio MCP Server

`simplex-agent mcp serve` exposes Simplex's sandboxed QuickJS `codemode` runner and workspace journal `recall_*` tools over JSON-RPC 2.0 on stdio so external MCP clients (IDE agents, harnesses, or sub-agents) can call them directly.

## Sub-features

- `mcp-handshake` completes JSON-RPC 2.0 `initialize` and `notifications/initialized` over stdio.
- `mcp-tools-list` advertises `codemode`, `recall_search`, `recall_read_event`, and `recall_read_turn`.
- `mcp-codemode-exec` runs JavaScript through `codemode` with `bash`, `readFile`, and `writeFile` inside the workspace.
- `mcp-recall-search` queries workspace `.simplex/sessions/` journals via `recall_search` and returns matching hits.

## How to get to it (user POV)

- Register `simplex-agent mcp serve` as a stdio MCP server in an MCP client (for example `.mcp.json` or Cursor/Claude MCP config) with the target repository as `cwd`.
- Send newline-delimited JSON-RPC 2.0 messages (`initialize`, `notifications/initialized`, `tools/list`, `tools/call`) on stdin and read JSON-RPC 2.0 responses on stdout.

## Driving it with control-simplex

Preconditions:

- An isolated run `<id>` is live (`$CTRL doctor --run-id <id>` returns `"ok": true`).
- The seeded workspace contains `notes.txt` (`Quarterly plan\nDraft budget\n`).
- For `mcp-recall-search`, at least one headless turn has already run in the workspace (see [Headless CLI & CodeMode](./headless-codemode.md)) so `.simplex/sessions/` holds a journal.

- **Initialize, list tools, and run `codemode`.** Drive a full stdio session that initializes, lists tools, and executes `bash` + `readFile` via `codemode`. Run `$CTRL mcp --run-id <id> --evidence mcp-codemode --request '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}' --request '{"jsonrpc":"2.0","method":"notifications/initialized"}' --request '{"jsonrpc":"2.0","id":2,"method":"tools/list"}' --request '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"codemode","arguments":{"code":"const b = await bash(\"printf mcp-bash-ok\"); return { out: b.stdout, notes: readFile(\"notes.txt\").trim() };"}}}'`. Exit code is `0`; response `id: 1` returns server capabilities, `id: 2` lists `codemode` and `recall_search`, and `id: 3` returns `mcp-bash-ok` and `Quarterly plan`.
- **Query workspace journals with `recall_search`.** After running a headless prompt in the workspace, search for its needle via MCP. Run `$CTRL mcp --run-id <id> --evidence mcp-recall --request '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}' --request '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"recall_search","arguments":{"query":"Summarize notes","limit":5}}}'`. Exit code is `0` and response `id: 2` returns at least one matching journal event referencing `Summarize notes`.

## Gotchas

- `notifications/initialized` is a JSON-RPC notification (no `id`) and produces **no** response line. Expect `response_count == request_count - 1` when including it.
- Keep stdin open until responses arrive: `simplex-agent mcp serve` cancels pending work and exits as soon as stdin hits EOF. Always use `control-simplex mcp` (or a bidirectional stdio client) instead of piping input and closing stdin immediately.
- Keep stdout clean: `mcp serve` speaks newline-delimited JSON-RPC on stdout; any diagnostics go to stderr.
- Calling `recall_search` on a brand-new workspace before any Simplex turn has run returns zero hits because `.simplex/sessions/` does not exist yet. Run a headless turn first if proving a non-empty search hit.
