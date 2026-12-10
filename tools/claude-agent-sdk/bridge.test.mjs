import assert from 'node:assert/strict';
import { spawn } from 'node:child_process';
import { mkdtempSync, rmSync, symlinkSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { createInterface } from 'node:readline';
import { PassThrough } from 'node:stream';
import { test } from 'node:test';
import { fileURLToPath } from 'node:url';
import { startBridge } from './bridge.mjs';

const cwd = process.cwd();
const secret = 'TEST-SECRET /private/path https://private.example.invalid \u001b[31m';
const agent = { name: 'simplex-claude-sdk', version: '0.3.337' };
const ready = { hook_on_failure_supported: true, hooks_applied: true };
const init = { type: 'system', subtype: 'init', tools: [], mcp_servers: [], plugins: [], skills: [], permissionMode: 'default' };
const result = (extra = {}) => ({ type: 'result', subtype: 'success', is_error: false, stop_reason: 'end_turn', ...extra });
const assistant = (...content) => ({ type: 'assistant', parent_tool_use_id: null, message: { content } });
const tblock = (text) => ({ type: 'text', text });
const evt = (event) => ({ type: 'stream_event', event, parent_tool_use_id: null });

function queue() {
  const values = [];
  const waiters = [];
  return {
    put(v) { if (waiters.length) waiters.shift()(v); else values.push(v); },
    get() { return values.length ? Promise.resolve(values.shift()) : new Promise((resolve) => waiters.push(resolve)); },
  };
}

// A scripted duplex Query: the tests independently observe exactly what the
// bridge sent, and then emit each provider frame/control receipt deliberately.
function fakeSdk({ initialize = () => ready, onInterrupt = () => undefined } = {}) {
  const calls = queue();
  const sessions = [];
  return {
    calls, sessions,
    sdk({ prompt, options }) {
      assert.equal(typeof prompt, 'object');
      const out = queue();
      const receives = queue();
      let closed = false;
      const s = {
        options, receives, out, models: [],
        interrupts: 0, closes: 0,
        get closed() { return closed; },
      };
      const q = (async function* () {
        for (;;) {
          const frame = await out.get();
          if (closed || frame === null) return;
          if (frame instanceof Error) throw frame;
          yield frame;
        }
      })();
      q.initializationResult = async () => initialize();
      q.setModel = async (...args) => { s.models.push(args); };
      q.interrupt = async () => { s.interrupts++; return onInterrupt(s); };
      q.close = () => { s.closes++; closed = true; out.put(null); };
      s.inputDone = (async () => { for await (const input of prompt) receives.put(input); })();
      sessions.push(s);
      calls.put(s);
      return q;
    },
  };
}

function client(input, output) {
  let next = 0;
  const pending = new Map();
  const updates = queue();
  const observed = [];
  createInterface({ input: output }).on('line', (line) => {
    const frame = JSON.parse(line);
    assert.equal(frame.jsonrpc, '2.0');
    assert.doesNotMatch(line, /TEST-SECRET|private\/path|private\.example/);
    observed.push(frame);
    if (frame.method === 'session/update') updates.put(frame.params);
    else if (pending.has(frame.id)) {
      pending.get(frame.id)(frame);
      pending.delete(frame.id);
    }
  });
  function write(value) { input.write(JSON.stringify({ jsonrpc: '2.0', ...value }) + '\n'); }
  return {
    observed, updates,
    ask(method, params) {
      const id = ++next;
      return new Promise((resolve) => { pending.set(id, resolve); write({ id, method, params }); });
    },
    notify(method, params) { write({ method, params }); },
    writeRaw(line) { input.write(line + '\n'); },
    end() { input.end(); },
  };
}

function harness(test, fake = fakeSdk(), overrides = {}) {
  const input = new PassThrough();
  const output = new PassThrough();
  const c = client(input, output);
  const bridge = startBridge({ input, output, cwd, loadSdk: () => fake.sdk, environment: () => ({}), ...overrides });
  test.after(() => { bridge.close(); input.destroy(); output.end(); });
  return { ...c, fake, bridge };
}

function askNew(c, options = {}) {
  return c.ask('session/new', { cwd, mcpServers: [], ...options });
}
async function makeSession(c, options) {
  assert.deepEqual((await c.ask('initialize', { protocolVersion: 1 })).result.agentInfo, agent);
  const response = await askNew(c, options);
  assert.ok(response.result, JSON.stringify(response));
  return response.result;
}
function askPrompt(c, sessionId, text = 'Hello') {
  return c.ask('session/prompt', { sessionId, prompt: [tblock(text)] });
}
function assertError(frame, code, message) {
  assert.equal(frame.error?.code, code, JSON.stringify(frame));
  if (message) assert.match(frame.error.message, message);
}
const opts = { timeout: 3000 };

test('ACP v1 advertises only the text route and enforces exact cwd, no MCP, no images or slash commands', opts, async (ctx) => {
  const c = harness(ctx);
  assertError(await askNew(c), -32001, /Initialize/);
  assertError(await c.ask('initialize', { protocolVersion: 2 }), -32602, /ACP v1/);
  const init = (await c.ask('initialize', { protocolVersion: 1 })).result;
  assert.equal(init.protocolVersion, 1);
  assert.deepEqual(init.agentInfo, agent);
  assert.equal(init._meta.simplexClaudeTextOnly, true);
  assert.deepEqual(init.agentCapabilities, { loadSession: false, promptCapabilities: { image: false, audio: false, embeddedContext: false }, mcpCapabilities: { http: false, sse: false } });
  for (const bad of ['.', cwd + '/.', cwd + '/definitely-missing']) assertError(await askNew(c, { cwd: bad }), -32602, /cwd/);
  assertError(await askNew(c, { mcpServers: [{ name: 'anything' }] }), -32602, /empty/);
  assertError(await askNew(c, { _meta: { simplexModel: '../unexpected' } }), -32602, /Claude model ID/);
  const { sessionId, configOptions } = (await askNew(c)).result;
  assert.equal(configOptions[0].id, 'model');
  assert.equal(configOptions[0].currentValue, 'default');
  assertError(await c.ask('session/load', { sessionId }), -32601);
  assertError(await c.ask('session/steer', { sessionId }), -32601);
  assertError(await askPrompt(c, sessionId, ' \t\n/model sonnet'), -32602, /Slash commands/);
  assertError(await c.ask('session/prompt', { sessionId, prompt: [tblock('First'), { type: 'image' }] }), -32602, /Only text/);
  assertError(await c.ask('session/prompt', { sessionId, prompt: [] }), -32602, /Only text/);
  assert.equal(c.fake.sessions.length, 0);
});

test('streamed blocks are emitted as text before the result, without duplication, across two turns in one SDK query', opts, async (ctx) => {
  const c = harness(ctx);
  const { sessionId } = await makeSession(c);
  const first = c.ask('session/prompt', { sessionId, prompt: [tblock('First'), tblock('多行')] });
  const s = await c.fake.calls.get();
  assert.deepEqual(await s.receives.get(), { type: 'user', message: { role: 'user', content: 'First\n多行' }, parent_tool_use_id: null });
  assert.equal(Object.hasOwn(s.options, 'model'), false);
  assert.equal(s.options.cwd, cwd);
  assert.equal(s.options.persistSession, false);
  assert.equal(s.options.includePartialMessages, true);
  assert.equal(Object.hasOwn(s.options, 'resume'), false);
  assert.equal(Object.hasOwn(s.options, 'continue'), false);
  s.out.put(init);
  s.out.put(evt({ type: 'message_start' }));
  s.out.put(evt({ type: 'content_block_start', index: 0, content_block: tblock('') }));
  s.out.put(evt({ type: 'content_block_delta', index: 0, delta: { type: 'text_delta', text: 'Hel' } }));
  assert.deepEqual(await c.updates.get(), { sessionId, update: { sessionUpdate: 'agent_message_chunk', content: tblock('Hel') } });
  assertError(await askPrompt(c, sessionId, 'Overlapping'), -32001, /busy/);
  s.out.put(evt({ type: 'content_block_delta', index: 0, delta: { type: 'text_delta', text: 'lo' } }));
  s.out.put(assistant(tblock('Hello')));
  s.out.put(evt({ type: 'content_block_delta', index: 1, delta: { type: 'thinking_delta', thinking: secret } }));
  s.out.put({ ...assistant(tblock(secret)), parent_tool_use_id: 'subagent' });
  s.out.put(assistant(tblock('!')));
  s.out.put(result({ result: 'Hello!' }));
  assert.deepEqual((await first).result, { stopReason: 'end_turn' });
  const second = askPrompt(c, sessionId, 'Follow-up');
  assert.equal((await s.receives.get()).message.content, 'Follow-up');
  s.out.put(result({ result: 'Follow-up reply' }));
  assert.deepEqual((await second).result, { stopReason: 'end_turn' });
  assert.deepEqual(c.observed.flatMap((f) => f.params?.update.content?.text ?? []), ['Hel', 'lo', '!', 'Follow-up reply']);
  assert.equal(c.fake.sessions.length, 1);
});

test('advertised model selection is retained, and default is sent to the SDK by omission', opts, async (ctx) => {
  const c = harness(ctx);
  const custom = 'claude-sonnet-4-6';
  const { sessionId, configOptions } = await makeSession(c, { _meta: { simplexModel: custom } });
  assert.equal(configOptions[0].currentValue, custom);
  const select = (value) => c.ask('session/set_config_option', { sessionId, configId: 'model', value });
  assertError(await select('not-advertised'), -32602, /advertised/);
  const prompt = askPrompt(c, sessionId);
  const s = await c.fake.calls.get();
  assert.equal(s.options.model, custom);
  await s.receives.get();
  s.out.put(result());
  await prompt;
  assert.equal((await select('opus')).result.configOptions[0].currentValue, 'opus');
  assert.equal((await select('default')).result.configOptions[0].currentValue, 'default');
  assert.equal((await select(custom)).result.configOptions[0].currentValue, custom);
  assert.deepEqual(s.models, [['opus'], [], [custom]]);
  const nextSession = (await askNew(c)).result;
  assert.ok(s.closed);
  assert.notEqual(nextSession.sessionId, sessionId);
  assertError(await askPrompt(c, sessionId), -32602, /No live session/);
});

test('SDK options close tool and ambient capabilities; all denial surfaces emit only sanitized failed tool updates', opts, async (ctx) => {
  const c = harness(ctx);
  const { sessionId } = await makeSession(c);
  const prompt = askPrompt(c, sessionId);
  const s = await c.fake.calls.get();
  await s.receives.get();
  const options = s.options;
  assert.deepEqual(options.tools, []);
  assert.deepEqual(options.allowedTools, []);
  assert.deepEqual(options.settingSources, []);
  assert.deepEqual(options.plugins, []);
  assert.deepEqual(options.skills, []);
  assert.deepEqual(options.settings, {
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
  });
  assert.equal(options.strictMcpConfig, true);
  assert.deepEqual(options.mcpServers, {});
  assert.equal(options.permissionMode, 'default');
  assert.notEqual(options.allowDangerouslySkipPermissions, true);
  assert.equal(options.extraArgs['disable-slash-commands'], null);
  options.stderr(secret);
  const [pre] = options.hooks.PreToolUse;
  assert.equal(pre.onFailure, 'block');
  const r = await pre.hooks[0]({ tool_name: secret, tool_input: secret, tool_use_id: secret });
  assert.equal(r.hookSpecificOutput.permissionDecision, 'deny');
  assert.equal((await options.canUseTool(secret, { secret }, { toolUseID: secret })).behavior, 'deny');
  const [expand] = options.hooks.UserPromptExpansion;
  assert.equal(expand.onFailure, 'block');
  assert.equal((await expand.hooks[0]()).decision, 'block');
  const [shell] = options.hooks.PreSkillShellCommand;
  assert.equal(shell.onFailure, 'block');
  assert.equal((await shell.hooks[0]({ tool_use_id: secret })).hookSpecificOutput.permissionDecision, 'deny');
  s.out.put(evt({ type: 'content_block_start', index: 0, content_block: { type: 'tool_use', id: secret, name: secret, input: secret } }));
  s.out.put({ type: 'system', subtype: 'permission_denied', tool_use_id: 'different', tool_name: secret });
  s.out.put(result({ permission_denials: [{ tool_use_id: 'another', tool_input: secret }, { tool_use_id: secret }] }));
  assert.equal((await prompt).result.stopReason, 'end_turn');
  const updates = c.observed.filter((f) => f.method).map((f) => f.params.update);
  assert.equal(updates.length, 3);
  for (const u of updates) {
    assert.equal(u.sessionUpdate, 'tool_call');
    assert.equal(u.status, 'failed');
    assert.equal(u.kind, 'other');
    assert.match(u.title, /Tools are disabled/);
    assert.deepEqual(Object.keys(u).sort(), ['kind', 'sessionUpdate', 'status', 'title', 'toolCallId']);
  }
  assert.equal(new Set(updates.map((u) => u.toolCallId)).size, 3);
});

test('SDK setup, hook support, unexpected capabilities and auth failures produce only actionable ACP errors', opts, async (ctx) => {
  const missing = harness(ctx, fakeSdk(), { loadSdk: () => { throw new Error(secret); } });
  await missing.ask('initialize', { protocolVersion: 1 });
  assertError(await askNew(missing), -32001, /pinned SDK/);
  for (const initialize of [() => ({ hooks_applied: true }), () => ({ ...ready, hooks_applied: false }), () => { throw new Error(secret); }]) {
    const c = harness(ctx, fakeSdk({ initialize }));
    const { sessionId } = await makeSession(c);
    const p = askPrompt(c, sessionId);
    const s = await c.fake.calls.get();
    assertError(await p, -32001, /could not start safely/);
    assert.ok(s.closed);
    await s.inputDone;
  }
  for (const [frame, code, message] of [
    [{ ...init, tools: ['unexpected'] }, -32001, /unsafe session capabilities/],
    [{ ...assistant(tblock(secret)), error: 'authentication_failed' }, -32000, /ANTHROPIC_API_KEY/],
    [result({ is_error: true, result: 'Invalid API key ' + secret }), -32000, /ANTHROPIC_API_KEY/],
    [result({ subtype: 'error_during_execution', is_error: true, errors: [secret], startup_failure_reason: 'sandbox_required_unavailable' }), -32001, /sandbox/],
    [new Error(secret), -32001, /could not complete/],
  ]) {
    const c = harness(ctx);
    const { sessionId } = await makeSession(c);
    const prompt = askPrompt(c, sessionId);
    const s = await c.fake.calls.get();
    await s.receives.get();
    s.out.put(frame);
    assertError(await prompt, code, message);
    assert.ok(s.closed);
    assert.equal(c.observed.filter((f) => f.method).length, 0);
  }
});

test('maps SDK limits and refusal to standard ACP stop reasons', opts, async (ctx) => {
  const c = harness(ctx);
  const { sessionId } = await makeSession(c);
  for (const [frame, stopReason] of [
    [result({ stop_reason: 'max_tokens' }), 'max_tokens'],
    [result({ stop_reason: 'refusal' }), 'refusal'],
    [result({ subtype: 'error_max_turns', is_error: true }), 'max_turn_requests'],
  ]) {
    const p = askPrompt(c, sessionId);
    const s = c.fake.sessions[0] ?? await c.fake.calls.get();
    await s.receives.get();
    s.out.put(frame);
    assert.equal((await p).result.stopReason, stopReason);
  }
  const p = askPrompt(c, sessionId);
  const s = c.fake.sessions[0];
  await s.receives.get();
  s.out.put({ ...assistant(tblock(secret)), error: 'max_output_tokens' });
  s.out.put(result({ subtype: 'error_during_execution', is_error: true }));
  assert.equal((await p).result.stopReason, 'max_tokens');
});

test('cancellation waits for the SDK interrupt receipt and result; a clean interruption keeps context', opts, async (ctx) => {
  const requested = queue();
  const c = harness(ctx, fakeSdk({ onInterrupt: () => new Promise((resolve) => requested.put(resolve)) }));
  const { sessionId } = await makeSession(c);
  const p = askPrompt(c, sessionId);
  const s = await c.fake.calls.get();
  await s.receives.get();
  s.out.put(assistant(tblock('Partial')));
  await c.updates.get();
  c.notify('session/cancel', { sessionId });
  const receipt = await requested.get();
  s.out.put(assistant(tblock('Not forwarded')));
  s.out.put(result({ subtype: 'error_during_execution', terminal_reason: 'aborted_streaming', is_error: true }));
  assertError(await askPrompt(c, sessionId, 'Too early'), -32001, /busy/);
  receipt({ still_queued: [] });
  assert.deepEqual((await p).result, { stopReason: 'cancelled' });
  assert.deepEqual(c.observed.flatMap((f) => f.params?.update.content?.text ?? []), ['Partial']);
  const followup = askPrompt(c, sessionId, 'Now safe');
  assert.equal((await s.receives.get()).message.content, 'Now safe');
  s.out.put(result());
  assert.equal((await followup).result.stopReason, 'end_turn');
  assert.equal(s.interrupts, 1);
});

test('early cancellation or nonresponsive interruption closes the query instead of letting queued work run', opts, async (ctx) => {
  for (const started of [false, true]) {
    const c = harness(ctx, fakeSdk({ onInterrupt: () => new Promise(() => {}) }), { cancelMs: 15 });
    const { sessionId } = await makeSession(c);
    const p = askPrompt(c, sessionId);
    const s = await c.fake.calls.get();
    await s.receives.get();
    if (started) { s.out.put(assistant(tblock('Starting'))); await c.updates.get(); }
    c.notify('session/cancel', { sessionId });
    assert.deepEqual((await p).result, { stopReason: 'cancelled', _meta: { simplexSessionClosed: true } });
    assert.equal(s.interrupts, Number(started));
    assert.equal(s.closes, 1);
    assert.ok(s.options.abortController.signal.aborted);
    await s.inputDone;
    assertError(await askPrompt(c, sessionId), -32602, /No live session/);
  }
});

test('EOF closes the active query and its streaming input exactly once', opts, async (ctx) => {
  const c = harness(ctx);
  const { sessionId } = await makeSession(c);
  void askPrompt(c, sessionId);
  const s = await c.fake.calls.get();
  await s.receives.get();
  c.end();
  await s.inputDone;
  assert.equal(s.closes, 1);
  assert.ok(s.options.abortController.signal.aborted);
  c.bridge.close();
  assert.equal(s.closes, 1);
});

test('executable uses JSON-only stdio, has no SDK requirement for initialize, and closes on signal', opts, async (ctx) => {
  const child = spawn(process.execPath, [fileURLToPath(new URL('./bridge.mjs', import.meta.url))], {
    cwd, env: {}, stdio: ['pipe', 'pipe', 'pipe'],
  });
  ctx.after(() => child.kill('SIGKILL'));
  let stderr = '';
  child.stderr.setEncoding('utf8').on('data', (text) => { stderr += text; });
  const c = client(child.stdin, child.stdout);
  c.writeRaw('{malformed');
  assert.deepEqual((await c.ask('initialize', { protocolVersion: 1 })).result.agentInfo, agent);
  assertError(c.observed[0], -32700, /Parse error/);
  const ended = new Promise((resolve) => child.once('close', (code, signal) => resolve({ code, signal })));
  assert.ok(child.kill('SIGTERM'));
  assert.deepEqual(await ended, { code: 0, signal: null });
  assert.equal(stderr, '');
});

test('executable starts when invoked through a symlink path', opts, async (ctx) => {
  const dir = mkdtempSync(join(tmpdir(), 'simplex-bridge-link-'));
  ctx.after(() => rmSync(dir, { recursive: true, force: true }));
  const link = join(dir, 'bridge.mjs');
  symlinkSync(fileURLToPath(new URL('./bridge.mjs', import.meta.url)), link);
  const child = spawn(process.execPath, [link], { cwd, env: {}, stdio: ['pipe', 'pipe', 'pipe'] });
  ctx.after(() => child.kill('SIGKILL'));
  const c = client(child.stdin, child.stdout);
  assert.deepEqual((await c.ask('initialize', { protocolVersion: 1 })).result.agentInfo, agent);
  const ended = new Promise((resolve) => child.once('close', (code, signal) => resolve({ code, signal })));
  assert.ok(child.kill('SIGTERM'));
  assert.deepEqual(await ended, { code: 0, signal: null });
});
