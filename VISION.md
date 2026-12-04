# simplex

Build a bare-minimum agent that can act on a request and use past events as context.

Simplex runs in two modes behind one terminal UI and one append-only workspace journal, and can switch between them mid-session:

## Native mode

A configurable chat LLM drives Simplex's own agent loop directly. On each step it either answers the user or calls the named `codemode` tool with JavaScript source. Assistant text is never executable.

A codemode script can call host functions and use their results to choose its next call within the same execution. The agent sends the script’s result back to the model as a tool result tied to the original call ID.

Codemode exposes minimal host functions, none declared as separate model-facing tools:

- **`bash`** runs a shell command and returns its exit status, stdout, and stderr.
- **`recall`** searches the local event log by meaning and returns relevant past events.
- **`mcp`** lazily discovers and invokes configured MCP servers on demand.

## ACP mode

Simplex acts as a frontend TUI for an external Agent Client Protocol (ACP) agent such as `agy acp`.

The ACP agent owns its model loop while routing execution through Simplex's own `codemode`, `park`, and recall tools over stdio via `simplex-agent mcp serve` (with Antigravity built-in execution tools disabled). Simplex keeps the experience uniform: it renders streaming prose in CodeShape, displays live tool cards, and mirrors turns, tool calls, and token telemetry into the local event log for `/recall`, `/hotspots`, and `/stats`.
