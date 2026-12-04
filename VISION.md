# simple-agent

Build a bare-minimum agent that can act on a request and use past events as context.

A configurable LLM serves as the agent’s decider. It can answer the user, submit a codemode block, or select skills and context to inject before its next decision. Skills supply instructions for a task. Context supplies facts, such as a workspace note or an earlier event.

A codemode block can call tools and use their results to choose its next call within the same execution. The agent returns the block’s result to the decider for its next decision.

Codemode exposes exactly two tools.

- **`bash`** runs a shell command and returns its exit status, stdout, and stderr.
- **`recall`** searches the local event log by meaning and returns relevant past events.
