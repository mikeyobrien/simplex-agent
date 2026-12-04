# simplex

Build a bare-minimum agent that can act on a request and use past events as context.

A configurable chat LLM drives the agent loop directly. On each step it either answers the user or submits a codemode block.

A codemode block can call tools and use their results to choose its next call within the same execution. The agent returns the block’s result to the model for its next step.

Codemode exposes exactly two tools.

- **`bash`** runs a shell command and returns its exit status, stdout, and stderr.
- **`recall`** searches the local event log by meaning and returns relevant past events.
