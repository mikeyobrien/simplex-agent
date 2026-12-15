# Optional Claude Agent SDK ACP bridge

This is a text-only ACP v1 agent, separate from the Simplex binary. It requires
Node.js 18.14+ and exactly
[`@anthropic-ai/claude-agent-sdk@0.3.337`](https://www.npmjs.com/package/@anthropic-ai/claude-agent-sdk/v/0.3.337),
whose bundled Claude Code version is 2.1.337. It is not installed by the root
build. If you choose to use it, run `npm install --include=optional` from this
folder; the platform's native CLI is an optional dependency of the pinned SDK.
The bridge checks the installed SDK version before importing it. Run it as
`node /absolute/path/to/tools/claude-agent-sdk/bridge.mjs`, with the bridge process
already in the intended ACP working directory.

Supply a valid `ANTHROPIC_API_KEY` through the bridge process environment (not
in ACP params, command arguments, shell history, or repo config). This bridge
uses API-key auth; it does not log in, read a personal Claude login, inherit
provider/endpoint overrides, or pass the parent environment through wholesale.
It forwards proxy and CA settings (`HTTPS_PROXY`, `HTTP_PROXY`, `NO_PROXY` and
their lowercase forms, `SSL_CERT_FILE`, `NODE_EXTRA_CA_CERTS`) to the SDK.
It can incur Anthropic API charges when real prompts are submitted.

## ACP contract

- One UTF-8 JSON-RPC 2.0 message per line over stdio. `initialize` advertises
  ACP v1, `agentInfo.name = "simplex-claude-sdk"`, `agentInfo.version = "0.3.337"`
  and `_meta.simplexClaudeTextOnly = true`. Session loading, steering, image,
  audio and embedded resources are unsupported; there are no ACP auth methods.
- `session/new` requires `mcpServers: []` and an existing absolute directory
  whose spelling equals the bridge's `process.cwd()` (no alternate or normalized
  paths accepted). There is one live session per process; a successful new
  session replaces an idle one. An SDK subprocess starts on the first prompt,
  not on ACP initialization or session creation.
- The select config option `model` has `default`, `sonnet`, `opus`, and `haiku`.
  A client can designate one additional `claude-...` model ID by supplying
  `session/new` `_meta.simplexModel`. Use `session/set_config_option` with
  `configId: "model"` and an advertised `value` between turns. The default
  omits SDK `options.model`, or resets the live query with `setModel()`.
  Advertised choices are not a guarantee of account access.
- `session/prompt` accepts nonblank text blocks only, joins them with newlines,
  and rejects prompts beginning with a slash (after whitespace). It sends
  `agent_message_chunk` updates and an ACP stop reason. A second prompt during
  a turn is rejected, not queued. Denied tool attempts appear, where observable,
  as failed `tool_call` updates with a generic title and synthetic ID; no tool
  inputs, names, output, or permission requests are forwarded.
- `session/cancel` interrupts an active turn. The bridge waits for the SDK
  result and interrupt acknowledgement before accepting another prompt. If
  cancellation occurs before the SDK has started responding, or interruption
  fails, times out, or leaves queued input, the query is closed and the client
  must start a new session; the `cancelled` result then carries
  `_meta.simplexSessionClosed: true`. EOF and SIGINT/SIGTERM/SIGHUP close the
  query.

## Why these SDK options

One streaming-input `query()` keeps follow-up context in the same process, with
`persistSession: false` and no resume or transcript-store hooks. It uses a
private temporary Claude configuration directory, cleaned up on normal exit,
and excludes user/project/local settings, plugins, memory and instructions.
A custom text-only system prompt, an empty tool set, strict empty MCP
configuration, and disabled connectors, bundled skills and slash commands
remove tool-bearing surfaces. A catch-all `PreToolUse` hook denies every call;
`canUseTool` independently denies all requests. The hooks gate prompt delivery
on SDK confirmation that the hooks were registered and fail-closed behavior
is supported. Expansion and skill shell hooks also block, and advertised
unexpected capabilities close the query. There is no approval path.

These are restrictions on the SDK's agent interface, not an OS sandbox for
untrusted installations. Claude Code's managed/organization policy still
applies; it is not disabled or overridden. If policy and the text-only
restrictions are incompatible, do not use this bridge on that deployment.
The bridge doesn't forward raw SDK errors or child stderr; check the pinned
install, credentials, model access, and applicable policy when it reports an
error.

Implementation references: [TypeScript SDK options and Query](https://platform.claude.com/docs/en/agent-sdk/typescript),
[permissions and hooks](https://platform.claude.com/docs/en/agent-sdk/permissions),
[streaming input and interruption](https://platform.claude.com/docs/en/agent-sdk/streaming-vs-single-mode),
and [what SDK sandboxing covers](https://platform.claude.com/docs/en/agent-sdk/sdk-sandboxing).
The pinned package's `sdk.d.ts` specifies the hook failure/registration fields
and wire event shapes used by the bridge.

## Offline tests

From the repository root: `node --test tools/claude-agent-sdk/bridge.test.mjs`.
Tests use a scripted fake SDK and do not install packages, log in or contact
Anthropic.
