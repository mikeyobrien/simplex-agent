# simplex

simplex is a terminal-based agent written in Zig. Its public repository and executable use the name `simplex-agent`.

## Getting started

Install [Zig 0.17.1](https://ziglang.org/download/), then build and run from the repository root.

```sh
zig build
zig build run
```

Zig downloads the pinned QuickJS-ng source on the first build with an empty cache. Subsequent builds reuse the cached source.

The compiled executable is available at `zig-out/bin/simplex-agent`.

Configure the model endpoint with `SIMPLEX_BASE_URL`, `SIMPLEX_MODEL`, and optionally `SIMPLEX_AGENT_API_KEY`.

The agent writes prompts, replies, commands, and captured output to per-session JSONL files under `.simplex/sessions/<uuidv7>.jsonl` in the launch directory, spilling large or binary command output losslessly to `.simplex/blobs/<sha256>`. Multiple sessions can run concurrently in the same workspace. On restart, a Bash call with no recorded result in an inactive session is reported by session ID and offset as **outcome unknown** and is never rerun automatically. Inspect the workspace before retrying it yourself.
