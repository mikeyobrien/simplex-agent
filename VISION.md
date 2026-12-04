# simplex

Build a bare-minimum agent that can act on a request and use past events as context.

A configurable chat LLM drives the agent loop directly. On each step it either answers the user or calls the named `codemode` tool with JavaScript source. Assistant text is never executable.

A codemode script can call host functions and use their results to choose its next call within the same execution. The agent sends the script’s result back to the model as a tool result tied to the original call ID.

Codemode exposes exactly two host functions, neither declared as a separate model-facing tool.

- **`bash`** runs a shell command and returns its exit status, stdout, and stderr.
- **`recall`** searches the local event log by meaning and returns relevant past events.
