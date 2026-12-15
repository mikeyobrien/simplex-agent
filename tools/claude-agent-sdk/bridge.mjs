#!/usr/bin/env node
import { randomUUID } from 'node:crypto';
import { mkdtempSync, readFileSync, realpathSync, rmSync, statSync } from 'node:fs';
import { createRequire } from 'node:module';
import { tmpdir } from 'node:os';
import { dirname, isAbsolute, join } from 'node:path';
import { createInterface } from 'node:readline';
import { fileURLToPath, pathToFileURL } from 'node:url';

const SDK = '@anthropic-ai/claude-agent-sdk';
const VERSION = '0.3.337';
const MODELS = [
  { value: 'default', name: 'Claude SDK default' },
  { value: 'sonnet', name: 'Claude Sonnet' },
  { value: 'opus', name: 'Claude Opus' },
  { value: 'haiku', name: 'Claude Haiku' },
];
const DENIED = 'Tools are disabled in the Simplex Claude text-only bridge.';
const AUTH = 'Claude authentication failed. Set a valid ANTHROPIC_API_KEY in the bridge process environment and retry.';
const SETUP = 'Claude SDK could not start safely. Check the pinned SDK installation, native CLI, and applicable Claude Code policy.';
const TURN = 'Claude SDK could not complete the prompt. Check model access and connectivity, then start a new ACP session.';

class RpcError extends Error {
  constructor(code, message) {
    super(message);
    this.code = code;
  }
}
const invalid = (message) => new RpcError(-32602, message);
const unavailable = (message) => new RpcError(-32001, message);
const authError = () => new RpcError(-32000, AUTH);
const object = (v) => v !== null && typeof v === 'object' && !Array.isArray(v);

function classifiedError(error, fallback) {
  if (error instanceof RpcError) return error;
  const values = [error?.error, error?.startup_failure_reason, error?.code];
  if (values.some((v) => ['authentication_failed', 'org_signin_ended', 'gateway_signin_required', 'org_config_refused'].includes(v)) ||
      [error?.status, error?.api_error_status].includes(401)) return authError();
  // Some CLI launch/SDK errors only have text. Use it for classification, never as output.
  const diagnostic = [error?.message, error?.result, ...(Array.isArray(error?.errors) ? error.errors : [])];
  if (diagnostic.some((v) => typeof v === 'string' &&
      /not logged in|invalid api key|authentication failed|please run \/login|missing credentials/i.test(v))) return authError();
  if (error?.startup_failure_reason === 'cwd_unavailable') return unavailable('Claude cannot access the working directory. Restart the bridge in an existing directory.');
  if (error?.startup_failure_reason === 'sandbox_required_unavailable') return unavailable('Claude Code requires a working sandbox. Configure the required sandbox before retrying.');
  if (error?.startup_failure_reason) return unavailable(SETUP);
  if (error?.error === 'model_not_found') return unavailable('The selected Claude model is unavailable. Try the default model or check account access.');
  if (error?.error === 'rate_limit' || error?.api_error_status === 429) return unavailable('Claude rate limited the request. Wait before starting a new session.');
  return unavailable(fallback);
}

function configOptions({ model, customModel }) {
  const options = customModel ? [...MODELS, { value: customModel, name: customModel }] : MODELS;
  return [{ id: 'model', category: 'model', name: 'Model', type: 'select', currentValue: model, options }];
}

function promptText(blocks) {
  if (!Array.isArray(blocks) || !blocks.length || blocks.some((b) => b?.type !== 'text' || typeof b.text !== 'string')) {
    throw invalid('Only text prompt blocks are supported.');
  }
  const text = blocks.map(({ text }) => text).join('\n');
  if (!text.trim()) throw invalid('A non-empty text prompt is required.');
  if (text.trimStart().startsWith('/')) throw invalid('Slash commands are disabled.');
  return text;
}

// ACP allows one active turn. This mailbox feeds a streaming-input SDK Query
// without buffering additional turns, ending stdin, or resuming from disk.
function mailbox() {
  let deliver;
  let item;
  let closed = false;
  return {
    async *messages() {
      while (!closed) {
        const value = item ?? await new Promise((resolve) => { deliver = resolve; });
        item = undefined;
        deliver = undefined;
        if (!closed) yield value;
      }
    },
    send(value) { if (deliver) deliver(value); else item = value; },
    close() { closed = true; item = undefined; deliver?.(); },
  };
}

function sdkOptions(s, reportDenial, environment) {
  const deny = (id) => {
    // Best-effort reporting must never get in the way of a denial.
    try { reportDenial(id); } catch { /* fail closed */ }
  };
  return {
    cwd: s.cwd,
    ...(s.model === 'default' ? {} : { model: s.model }),
    env: environment(),
    executable: 'node',
    abortController: s.abort,
    tools: [],
    allowedTools: [],
    permissionMode: 'default',
    strictMcpConfig: true,
    mcpServers: {},
    plugins: [],
    settingSources: [],
    skills: [],
    systemPrompt: 'You are a text-only assistant. Answer in text without using tools or commands.',
    settings: {
      autoMemoryEnabled: false,
      autoDreamEnabled: false,
      claudeMdExcludes: ['**/*'],
      disableBundledSkills: true,
      disableClaudeAiConnectors: true,
      enabledPlugins: {
        'cc-plugin-agents-md@builtin': false,
        'cc-plugin-privacy@builtin': false,
        'cc-plugin-plugin-authoring@builtin': false,
        'cc-plugin-verbs@builtin': false,
      },
    },
    extraArgs: { 'disable-slash-commands': null },
    persistSession: false,
    includePartialMessages: true,
    stderr() {}, // May contain ANSI escapes, paths, credentials, etc.
    hooks: {
      PreToolUse: [{ onFailure: 'block', hooks: [async (input, id) => {
        deny(id ?? input?.tool_use_id);
        return { hookSpecificOutput: { hookEventName: 'PreToolUse', permissionDecision: 'deny', permissionDecisionReason: DENIED } };
      }] }],
      UserPromptExpansion: [{ onFailure: 'block', hooks: [async () => ({
        decision: 'block', reason: 'Prompt expansion is disabled.',
        hookSpecificOutput: { hookEventName: 'UserPromptExpansion', suppressOriginalPrompt: true },
      })] }],
      PreSkillShellCommand: [{ onFailure: 'block', hooks: [async (input, id) => {
        deny(id ?? input?.tool_use_id);
        return { hookSpecificOutput: { hookEventName: 'PreSkillShellCommand', permissionDecision: 'deny', permissionDecisionReason: DENIED } };
      }] }],
    },
    canUseTool: async (_name, _input, opts) => {
      deny(opts?.toolUseID);
      return { behavior: 'deny', message: DENIED };
    },
  };
}

function stopReason(message) {
  if (['aborted_streaming', 'aborted_tools'].includes(message.terminal_reason)) return 'cancelled';
  if (message.stop_reason === 'max_tokens') return 'max_tokens';
  if (message.terminal_reason === 'prompt_too_long' || message.stop_reason === 'model_context_window_exceeded') return 'max_tokens';
  if (message.subtype === 'error_max_turns' || message.terminal_reason === 'max_turns') return 'max_turn_requests';
  if (message.stop_reason === 'refusal') return 'refusal';
  if (message.subtype === 'success' && message.is_error === false) return 'end_turn';
  return null;
}

// Dependency injection is available to in-process tests only. The executable
// always resolves the official pinned package; no SDK path comes from ACP/env.
export function startBridge({ input, output, loadSdk, environment, cwd = process.cwd(), cancelMs = 3000 }) {
  let initialized = false;
  let closed = false;
  let creating = false;
  let session;
  const lines = createInterface({ input, crlfDelay: Infinity });
  const send = (msg) => { if (!closed) output.write(JSON.stringify({ jsonrpc: '2.0', ...msg }) + '\n'); };
  const update = (s, data) => send({ method: 'session/update', params: { sessionId: s.id, update: data } });

  function complete(s, result, error) {
    const turn = s.turn;
    if (!turn) return;
    clearTimeout(turn.cancelTimer);
    s.turn = undefined;
    if (error) turn.reject(error); else turn.resolve(result);
  }

  function closeSession(s, error = unavailable('Claude session closed. Start a new ACP session.')) {
    if (!s || s.dead) return;
    s.dead = true;
    s.mailbox?.close();
    try { s.query?.close(); } catch { /* abort is the fallback */ }
    s.abort?.abort();
    complete(s, s.turn?.cancelled ? { stopReason: 'cancelled', _meta: { simplexSessionClosed: true } } : null, s.turn?.cancelled ? null : error);
  }

  function close() {
    if (closed) return;
    closed = true;
    lines.close();
    input.pause();
    closeSession(session);
  }

  function denied(s, upstreamId) {
    const turn = s.turn;
    if (!turn || s.dead || turn.cancelled) return;
    const id = typeof upstreamId === 'string' && upstreamId ? upstreamId : '';
    if (turn.denials.has(id)) return;
    turn.denials.add(id);
    update(s, { sessionUpdate: 'tool_call', toolCallId: randomUUID(), title: DENIED, kind: 'other', status: 'failed' });
  }

  function text(s, turn, value) {
    if (!turn.cancelled && typeof value === 'string' && value) {
      turn.sentText = true;
      update(s, { sessionUpdate: 'agent_message_chunk', content: { type: 'text', text: value } });
    }
  }

  function handle(s, message) {
    if (message.type === 'system' && message.subtype === 'init') {
      // Observational backstop in addition to restrictions applied at launch.
      if (message.permissionMode !== 'default' ||
          [message.tools, message.mcp_servers, message.plugins, message.skills].some((list) => !Array.isArray(list) || list.length !== 0)) {
        closeSession(s, unavailable('Claude SDK reported unsafe session capabilities. The text-only session was closed.'));
      }
      return;
    }
    const t = s.turn;
    if (!t) return;
    if (message.type === 'result') {
      for (const entry of message.permission_denials ?? []) denied(s, entry.tool_use_id);
      if (t.cancelled) {
        t.cancelResult = true;
        if (t.interrupted) complete(s, { stopReason: 'cancelled' });
        return;
      }
      const reason = t.maxOutputTokens ? 'max_tokens' : stopReason(message);
      if (!reason) return closeSession(s, classifiedError(message, TURN));
      if (!t.sentText && reason === 'end_turn') text(s, t, message.result);
      return complete(s, { stopReason: reason });
    }
    if (t.cancelled) return;
    if (message.type === 'system' && message.subtype === 'permission_denied') denied(s, message.tool_use_id);
    if (message.parent_tool_use_id != null) return;
    if (message.type === 'stream_event') {
      t.started = true;
      const e = message.event;
      if (e.type === 'message_start') {
        t.partials.clear();
        t.completed = [];
      } else if (e.type === 'content_block_start' && e.content_block?.type === 'tool_use') {
        denied(s, e.content_block.id);
      } else if ((e.type === 'content_block_start' && e.content_block?.type === 'text') ||
                 (e.type === 'content_block_delta' && e.delta?.type === 'text_delta')) {
        const chunk = e.type === 'content_block_start' ? e.content_block.text : e.delta.text;
        let block = t.partials.get(e.index);
        if (!block) {
          block = { text: '' };
          t.partials.set(e.index, block);
          t.completed.push(block);
        }
        block.text += chunk;
        text(s, t, chunk);
      }
    } else if (message.type === 'assistant') {
      if (message.error === 'max_output_tokens') { t.maxOutputTokens = true; return; }
      if (message.error) return closeSession(s, classifiedError(message, TURN));
      t.started = true;
      for (const block of message.message?.content ?? []) {
        if (block.type === 'tool_use') denied(s, block.id);
        if (block.type === 'text') {
          // The pinned SDK emits a completed assistant block after its deltas.
          const partial = t.completed.shift()?.text ?? '';
          if (block.text.startsWith(partial)) text(s, t, block.text.slice(partial.length));
        }
      }
    }
  }

  async function launch(s) {
    s.mailbox = mailbox();
    s.abort = new AbortController();
    try {
      s.query = s.sdk({ prompt: s.mailbox.messages(), options: sdkOptions(s, (id) => denied(s, id), environment) });
      // Gating input on the initialize reply makes an unsupported or ignored
      // hook a setup error before any user's text is sent to the CLI.
      const ready = s.query.initializationResult();
      void (async () => {
        try {
          for await (const message of s.query) {
            if (s.dead) break;
            handle(s, message);
          }
          closeSession(s, unavailable(s.ready ? TURN : SETUP));
        } catch (error) {
          closeSession(s, classifiedError(error, s.ready ? TURN : SETUP));
        }
      })();
      const info = await ready;
      if (info?.hook_on_failure_supported !== true || info.hooks_applied !== true) throw unavailable(SETUP);
      s.ready = true;
    } catch (error) {
      closeSession(s, classifiedError(error, SETUP));
    }
  }

  function cancel(s) {
    const t = s.turn;
    if (!t || t.cancelled) return;
    t.cancelled = true;
    // Before any response there may still be a queued SDK input. An interrupt
    // does not remove it; close instead of risking a late/cross-turn response.
    if (!t.started) return closeSession(s);
    t.cancelTimer = setTimeout(() => closeSession(s), cancelMs);
    void (async () => {
      try {
        const receipt = await s.query.interrupt();
        if (s.turn !== t) return;
        if (receipt?.still_queued?.length) return closeSession(s);
        t.interrupted = true;
        if (t.cancelResult) complete(s, { stopReason: 'cancelled' });
      } catch {
        if (s.turn === t) closeSession(s);
      }
    })();
  }

  async function dispatch(method, p) {
    if (method === 'initialize') {
      if (p.protocolVersion !== 1) throw invalid('This bridge supports ACP v1 only.');
      initialized = true;
      return {
        protocolVersion: 1,
        agentInfo: { name: 'simplex-claude-sdk', version: VERSION },
        agentCapabilities: { loadSession: false, promptCapabilities: { image: false, audio: false, embeddedContext: false }, mcpCapabilities: { http: false, sse: false } },
        _meta: { simplexClaudeTextOnly: true },
        authMethods: [],
      };
    }
    if (!['session/new', 'session/prompt', 'session/cancel', 'session/set_config_option'].includes(method)) {
      throw new RpcError(-32601, 'Method not supported by the text-only bridge.');
    }
    if (!initialized) throw unavailable('Initialize ACP v1 first.');
    if (method === 'session/new') {
      if (creating || session?.turn || session?.configuring) throw unavailable('The bridge is busy.');
      const cwdError = () => invalid('Session cwd must be the existing absolute bridge process cwd.');
      if (p.cwd !== cwd || !isAbsolute(cwd)) throw cwdError();
      // Equality of spelling is required; equality of identity also rejects a
      // launch directory that was removed or replaced since the bridge started.
      try {
        const bound = statSync('.', { bigint: true });
        const requested = statSync(cwd, { bigint: true });
        if (!requested.isDirectory() || requested.dev !== bound.dev || requested.ino !== bound.ino) throw cwdError();
      } catch {
        throw cwdError();
      }
      if (!Array.isArray(p.mcpServers) || p.mcpServers.length !== 0) throw invalid('mcpServers must be empty.');
      const model = p._meta?.simplexModel === undefined ? 'default' : p._meta.simplexModel;
      if (typeof model !== 'string' || !/^(?:default|sonnet|opus|haiku|claude-[a-zA-Z0-9][a-zA-Z0-9.-]{0,94})$/.test(model)) {
        throw invalid('Use default, sonnet, opus, haiku, or a Claude model ID in _meta.simplexModel.');
      }
      creating = true;
      try {
        const sdk = await loadSdk();
        if (closed) return;
        closeSession(session);
        const customModel = MODELS.some(({ value }) => value === model) ? undefined : model;
        session = { sdk, cwd, model, customModel, id: randomUUID() };
        return { sessionId: session.id, configOptions: configOptions(session) };
      } catch (error) {
        throw classifiedError(error, SETUP);
      } finally {
        creating = false;
      }
    }
    const s = session;
    if (!s || p.sessionId !== s.id || s.dead) {
      if (method === 'session/cancel') return {};
      throw invalid('No live session with that ID. Start a new ACP session.');
    }
    if (method === 'session/cancel') { cancel(s); return {}; }
    if (creating || s.turn || s.configuring) throw unavailable('The bridge is busy.');
    if (method === 'session/set_config_option') {
      if (p.configId !== 'model' || !configOptions(s)[0].options.some(({ value }) => value === p.value)) {
        throw invalid('Choose an advertised value for the model option.');
      }
      s.configuring = true;
      try {
        if (s.query && s.model !== p.value) {
          if (p.value === 'default') await s.query.setModel();
          else await s.query.setModel(p.value);
        }
        s.model = p.value;
        return { configOptions: configOptions(s) };
      } catch (error) {
        closeSession(s);
        throw classifiedError(error, TURN);
      } finally {
        s.configuring = false;
      }
    }
    const content = promptText(p.prompt);
    return new Promise((resolve, reject) => {
      s.turn = { resolve, reject, denials: new Set(), partials: new Map(), completed: [] };
      const turn = s.turn;
      void (async () => {
        try {
          if (!s.query) await launch(s);
          if (!s.dead && s.turn === turn) s.mailbox.send({ type: 'user', message: { role: 'user', content }, parent_tool_use_id: null });
        } catch (error) {
          closeSession(s, classifiedError(error, SETUP));
        }
      })();
    });
  }

  lines.on('line', (line) => {
    if (closed) return;
    let msg;
    try { msg = JSON.parse(line); } catch {
      send({ id: null, error: { code: -32700, message: 'Parse error' } });
      return;
    }
    const id = msg?.id;
    if (!object(msg) || msg.jsonrpc !== '2.0' || typeof msg.method !== 'string' ||
        !(id === undefined || id === null || typeof id === 'string' || Number.isSafeInteger(id))) {
      send({ id: null, error: { code: -32600, message: 'Invalid request' } });
      return;
    }
    if (id === undefined && msg.method !== 'session/cancel') return;
    void (async () => {
      try {
        if (msg.params !== undefined && !object(msg.params)) throw invalid('params must be an object.');
        const result = await dispatch(msg.method, msg.params ?? {});
        if (id !== undefined) send({ id, result });
      } catch (error) {
        const { code, message } = error instanceof RpcError ? error : new RpcError(-32603, 'Bridge internal error');
        if (id !== undefined) send({ id, error: { code, message } });
      }
    })();
  });
  lines.once('close', close);
  input.once('error', close);
  output.once('error', close);
  return { close };
}

async function loadOfficialSdk() {
  try {
    const entry = createRequire(import.meta.url).resolve(SDK);
    const pkg = JSON.parse(readFileSync(join(dirname(entry), 'package.json'), 'utf8'));
    if (pkg.name !== SDK || pkg.version !== VERSION) throw new Error();
    const { query } = await import(pathToFileURL(entry).href);
    if (typeof query !== 'function') throw new Error();
    return query;
  } catch {
    throw unavailable('Install or repair @anthropic-ai/claude-agent-sdk@0.3.337 (including native optional dependencies) next to the bridge.');
  }
}

function run() {
  let configDir;
  const environment = () => {
    const apiKey = process.env.ANTHROPIC_API_KEY?.trim() ?? '';
    if (!apiKey) throw authError();
    configDir ??= mkdtempSync(join(tmpdir(), 'simplex-claude-sdk-'));
    const env = {};
    for (const key of ['PATH', 'HOME', 'USERPROFILE', 'APPDATA', 'LOCALAPPDATA', 'SystemRoot', 'WINDIR', 'TEMP', 'TMP', 'TMPDIR', 'LANG', 'LC_ALL',
      'HTTPS_PROXY', 'HTTP_PROXY', 'NO_PROXY', 'https_proxy', 'http_proxy', 'no_proxy', 'SSL_CERT_FILE', 'NODE_EXTRA_CA_CERTS']) {
      if (process.env[key] !== undefined) env[key] = process.env[key];
    }
    return {
      ...env,
      ANTHROPIC_API_KEY: apiKey,
      CLAUDE_CONFIG_DIR: configDir,
      CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC: '1',
      CLAUDE_CODE_STARTUP_FAILURE_RESULTS: '1',
      DISABLE_AUTOUPDATER: '1',
      DISABLE_TELEMETRY: '1',
    };
  };
  const bridge = startBridge({ input: process.stdin, output: process.stdout, loadSdk: loadOfficialSdk, environment });
  for (const signal of ['SIGINT', 'SIGTERM', 'SIGHUP']) process.once(signal, bridge.close);
  process.once('exit', () => {
    if (configDir) {
      try { rmSync(configDir, { recursive: true, force: true }); } catch { /* best effort */ }
    }
  });
}

function isEntrypoint(argvPath) {
  if (!argvPath) return false;
  try {
    return realpathSync(argvPath) === realpathSync(fileURLToPath(import.meta.url));
  } catch {
    return pathToFileURL(argvPath).href === import.meta.url;
  }
}

if (isEntrypoint(process.argv[1])) run();
