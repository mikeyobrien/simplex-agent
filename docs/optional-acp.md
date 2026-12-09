# Optional Claude SDK and Codex ACP backends

The normal Simplex binary does not install, discover, or download either adapter. Configure absolute adapter paths in the Simplex process environment, then select a qualified model. Set secrets in that environment, not in config, command-line arguments, or project files.

| Provider | Required software and environment | First selection |
| --- | --- | --- |
| `claude-sdk` | [Simplex bridge](../tools/claude-agent-sdk/README.md), Node ≥18.14, [Anthropic Agent SDK 0.3.337](https://registry.npmjs.org/@anthropic-ai%2fclaude-agent-sdk/0.3.337) with native optional dependencies. Set `SIMPLEX_CLAUDE_SDK_NODE=/absolute/path/to/node`, `SIMPLEX_CLAUDE_SDK_BRIDGE=/absolute/path/to/bridge.mjs`, and `ANTHROPIC_API_KEY`. | `simplex-agent -m claude-sdk/default` |
| `codex-acp` | [Zed codex-acp 0.16.0](https://github.com/zed-industries/codex-acp/releases/tag/v0.16.0) for your architecture and OS. Set `SIMPLEX_CODEX_ACP_BIN=/absolute/path/to/codex-acp` and `SIMPLEX_CODEX_ACP_API_KEY` to an OpenAI API key. | `simplex-agent -m codex-acp/default` |

The official Claude Agent SDK [TypeScript reference](https://platform.claude.com/docs/en/agent-sdk/typescript), [streaming guide](https://platform.claude.com/docs/en/agent-sdk/streaming-vs-single-mode), and [permissions reference](https://platform.claude.com/docs/en/agent-sdk/permissions) describe `query()`, partial events, and tool restrictions. See the bridge README for setup and tests.

The Codex route is Zed's ACP executable, **not** the Codex CLI or app-server. The [adapter README and source](https://github.com/zed-industries/codex-acp/tree/bb590500e8646f6daf879b8b3c6a659fbd29017d) are pinned at `bb590500e8646f6daf879b8b3c6a659fbd29017d`. The adapter embeds [OpenAI Codex rust-v0.137.0](https://github.com/openai/codex/tree/f221438b691b8f749d98f22077c93ebe01923fbe/codex-rs); see the [configuration schema](https://github.com/openai/codex/blob/f221438b691b8f749d98f22077c93ebe01923fbe/codex-rs/core/config.schema.json) and [approval presets](https://github.com/openai/codex/blob/f221438b691b8f749d98f22077c93ebe01923fbe/codex-rs/utils/approval-presets/src/lib.rs). Simplex uses the configured Responses provider with an environment key and the OpenAI API endpoint, not ACP `authenticate` (the adapter's API-key auth method writes a credential). No ChatGPT subscription login or Codex CLI credentials are used. Native `chatgpt/…` is unchanged.

## Selection and sessions

Use `-m`, `SIMPLEX_MODEL=claude-sdk/sonnet`, or the existing JSON model setting, e.g. `{"model":"codex-acp/default"}`. In a normal TUI, use `/model claude-sdk/default` or `/model codex-acp/default`, and `/models <provider>` after selection to discover adapter-advertised IDs. Model discovery does not start optional adapters. For an Assistant daemon, supply variables and selection to the daemon itself, not merely an attached client. Headless `-p` works too.

Both routes retain context across successful turns in the same adapter process. Switching away, cancellation, an adapter failure, `/acp reset`, or restarting Simplex discards provider-side context. These routes do not call `session/load` or send previous Simplex transcript text, including imported forks. Simplex can still keep its local journal. No mid-turn ACP steering, Simplex system/profile prompt injection, recall/codemode bridge, MCP, or `/deepen` on these routes. Claude accepts only text and does not expose effort; Codex images and effort options depend on advertised capabilities.

## Permissions and isolation

- **Claude:** text-only. Tools and MCP are disabled. The bridge rejects tool attempts through hooks and a permission callback.
- **Codex:** starts in a private temporary home with a minimal environment and receives the workspace via ACP `session/new.cwd`. No prompt is sent until the read-only, network-restricted tool preset is confirmed. **Read-only is not a filesystem-read jail**; Codex reads are not restricted to the workspace. The adapter itself needs OpenAI API connectivity. Simplex does not use the normal Codex home or load the project's Codex config at startup. It rejects host-level Codex config files it cannot verify. Use only trusted adapter binaries and workspaces.
- **Approvals:** Simplex has no interactive ACP approval UI for these routes and never grants approval. Codex permission requests receive ACP cancellation and show a denied tool event when tied to the active session. Reverse filesystem and terminal requests are unsupported. Use a different workflow if interactive escalation is required. Existing agy behavior is unchanged.
- **Delegation:** From a foreground that can submit delegations, set `model: 'claude-sdk/sonnet'` or `model: 'codex-acp/default'`, `isolation: 'read-only'`, and a local `cwd`. Shared, worktree, container, and remote boundaries are rejected. Use Claude for supplied text, not file reads. Attempts launch fresh processes with current Simplex job context/revision and use plain-text replies as reports. They cannot call `delegate.*`, split, ask for approvals, or edit via Simplex tools. Use foreground-advertised model IDs for non-default workers, which revalidate at startup.

Offline tests use disposable fake adapters and a fake Claude SDK, not real credentials or provider services. Sandbox behavior and credentialed connectivity require separate verification.
