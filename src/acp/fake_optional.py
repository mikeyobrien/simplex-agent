#!/usr/bin/env python3
import json
import os
import sys
from pathlib import Path

codex = 'CODEX_HOME' in os.environ
home = Path(os.environ['HOME']).resolve()
flavor = os.environ['SIMPLEX_CODEX_ACP_API_KEY' if codex else 'ANTHROPIC_API_KEY']
assert not any(k in os.environ for k in ['OPENAI_API_KEY', 'NODE_OPTIONS', 'SIMPLEX_ACP_WORKER_SOCKET'])
assert home.stat().st_mode & 0o777 == 0o700
if codex:
    assert home == Path.cwd()
    assert "default_permissions=':read-only'" in sys.argv
    assert "approvals_reviewer='user'" in sys.argv
    assert "shell_environment_policy.inherit='none'" in sys.argv
name, version = ('codex-acp', '0.16.0') if codex else ('simplex-claude-sdk', '0.3.337')
sid = f'fixture-{os.getpid()}'
default_model = 'fixture-default' if codex else 'default'
model = default_model
effort = 'medium'
mode = 'read-only' if flavor != 'bad-mode' else 'auto'
locked = False
closed = False
turns = 0
pending = None


def send(**values):
    print(json.dumps(dict(jsonrpc='2.0', **values)), flush=True)


def result(mid, **values):
    send(id=mid, result=values)


def options():
    opts = [dict(id='model', currentValue=model, options=[dict(value=v) for v in [default_model, 'fixture-selected']])]
    if codex:
        opts += [dict(id='mode', currentValue=mode, options=[dict(value='read-only')]),
                 dict(id='reasoning_effort', currentValue=effort, options=[dict(value='medium'), dict(value='low')])]
    return opts


def update(update_type, **values):
    send(method='session/update', params=dict(sessionId=sid, update=dict(sessionUpdate=update_type, **values)))


for line in sys.stdin:
    msg = json.loads(line)
    mid = msg.get('id')
    method = msg.get('method')
    p = msg.get('params') or {}
    if method == 'initialize':
        assert p['clientCapabilities'] == {}
        result(mid, protocolVersion=2 if flavor == 'bad-version' else 1,
               agentInfo=dict(name=name, version=version), _meta=dict(simplexClaudeTextOnly=not codex),
               agentCapabilities=dict(loadSession=codex, promptCapabilities=dict(image=codex)))
    elif method == 'session/new':
        assert Path(p['cwd']).is_absolute() and (Path(p['cwd']) / 'fixture.txt').read_text() == 'fixture only'
        assert p['mcpServers'] == [] and '_meta' not in p
        if not codex:
            assert Path(p['cwd']) == Path.cwd()
        if flavor == 'auth-failure':
            send(id=mid, error=dict(code=-32000, message='raw secret DO NOT SHOW' if codex else 'Set ANTHROPIC_API_KEY for this fixture.'))
        elif flavor == 'echo-key':
            send(id=mid, error=dict(code=-32001, message=f'adapter echoed {flavor}'))
        elif flavor == 'missing-sdk' and not codex:
            send(id=mid, error=dict(code=-32001, message='Install or repair @anthropic-ai/claude-agent-sdk@0.3.337 (including native optional dependencies) next to the bridge.'))
        else:
            result(mid, sessionId=sid, configOptions=options())
    elif method == 'session/set_config_option':
        assert p['sessionId'] == sid
        option, value = p['configId'], p['value']
        if option == 'mode':
            assert codex and value == 'read-only'
            locked = True
            if flavor == 'bad-lock':
                mode = 'auto'
        elif option == 'model':
            if flavor != 'ignore-model':
                model = value
        else:
            assert codex and option == 'reasoning_effort'
            effort = value
        result(mid, configOptions=options())
    elif method == 'session/prompt':
        assert p['sessionId'] == sid and (locked or not codex)
        text = p['prompt'][0]['text']
        if closed:
            send(id=mid, error=dict(code=-32602, message='No live session with that ID. Start a new ACP session.'))
            continue
        if text.lstrip().startswith('/'):
            assert not codex, text
            send(id=mid, error=dict(code=-32602, message='Slash commands are disabled.'))
            continue
        if text in ('cancel me', 'cancel early') or 'hang fixture' in text:
            pending = mid
            closed = text == 'cancel early' and not codex
            if text != 'cancel early':
                update('agent_message_chunk', content=dict(type='text', text='begun'))
            continue
        turns += 1
        if flavor == 'mode-drift':
            update('current_mode_update', currentModeId='auto')
            continue
        update('agent_message_chunk', content=dict(type='text', text='fixture '))
        update('tool_call', toolCallId='safe', title='Benign fixture read', kind='read', status='completed')
        if codex:
            call = dict(toolCallId='blocked', title='Attempted benign fixture write', kind='edit')
            options = [dict(optionId='approved', kind='allow_once'), dict(optionId='approved-for-session', kind='allow_always')]
            if 'patch fixture' not in text:
                options.append(dict(optionId='denied', kind='reject_once'))
            options.append(dict(optionId='abort', kind='reject_once'))
            send(id='permission', method='session/request_permission', params=dict(sessionId=sid, toolCall=call, options=options))
            outcome = json.loads(next(sys.stdin))['result']['outcome']
            assert not outcome.get('optionId', '').startswith('approved'), outcome
            if outcome != dict(outcome='selected', optionId='denied'):
                result(mid, stopReason='cancelled')
                continue
            send(id='terminal', method='terminal/create', params=dict(sessionId=sid, command='not executed'))
            assert json.loads(next(sys.stdin))['error']['code'] == -32601
        update('agent_message_chunk', content=dict(type='text', text=f'turn {turns}'))
        result(mid, stopReason='end_turn')
    elif method == 'session/cancel':
        assert p['sessionId'] == sid and pending is not None
        if closed:
            result(pending, stopReason='cancelled', _meta=dict(simplexSessionClosed=True))
        else:
            result(pending, stopReason='cancelled')
    else:
        raise AssertionError(method)
