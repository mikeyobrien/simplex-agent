import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, HTTPServer


def main():
    binary = Path(sys.argv[1] if len(sys.argv) > 1 else 'zig-out/bin/simplex-agent').resolve()
    requests = []

    class Provider(BaseHTTPRequestHandler):
        def do_POST(self):
            request = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
            requests.append(request)
            if request.get('stream'):
                response = {'model': 'fixture', 'choices': [{'delta': {'content': 'ok'}}]}
                body = f'data: {json.dumps(response)}\n\ndata: [DONE]\n\n'.encode()
                content_type = 'text/event-stream'
            else:
                response = {'model': 'fixture', 'choices': [{'message': {'role': 'assistant', 'content': 'ok'}}]}
                body = json.dumps(response).encode()
                content_type = 'application/json'
            self.send_response(200)
            self.send_header('Content-Type', content_type)
            self.send_header('Content-Length', str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *_):
            pass

    with tempfile.TemporaryDirectory() as tmp, HTTPServer(('127.0.0.1', 0), Provider) as server:
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            root = Path(tmp).resolve()
            home = root / 'simplex-home'
            state = home / 'assistant'
            checkout = root / 'assistant-repo'
            subdir = checkout / 'nested'
            alpha, beta = root / 'alpha', root / 'beta'
            state.mkdir(parents=True)
            subdir.mkdir(parents=True)
            for repo, marker in ((alpha, 'alpha-only'), (beta, 'beta-only'), (checkout, 'workspace-root')):
                repo.mkdir(exist_ok=True)
                subprocess.run(['git', 'init', '-q', repo], check=True)
                (repo / 'AGENTS.md').write_text(marker)
            (alpha / '.simplex').mkdir()
            (alpha / '.simplex/config.json').write_text(json.dumps({'assistant': {'workspace': str(beta)}}))
            (home / 'AGENTS.md').write_text('global-rules')
            (state / 'AGENTS.md').write_text('personal-rules')
            (state / 'extra.md').write_text('explicit-extra')
            (subdir / 'AGENTS.md').write_text('workspace-subdir')
            (subdir / 'extra.md').write_text('explicit-extra')
            env = {
                'PATH': os.environ['PATH'],
                'HOME': tmp,
                'SIMPLEX_HOME': str(home),
                'SIMPLEX_BASE_URL': f'http://127.0.0.1:{server.server_port}/v1',
                'SIMPLEX_API_KEY': 'test-key',
                'SIMPLEX_ORCHESTRATOR': 'on',
                'SIMPLEX_AGENTS_FILE': 'extra.md',
            }

            def run(cwd, *args):
                return subprocess.run([binary, *args], cwd=cwd, env=env, capture_output=True, text=True, timeout=10)

            def get_prompt(repo, *flags):
                count = len(requests)
                result = run(repo, *flags, '--provider', 'openai', '--model', 'fixture', '-p', 'hello')
                assert result.returncode == 0, result.stderr
                assert len(requests) == count + 1, result.stdout
                return next(msg['content'] for msg in requests[-1]['messages'] if msg['role'] == 'system')

            first = get_prompt(alpha, 'assistant')
            second = get_prompt(beta, 'assistant')
            assert first == second
            assert first.startswith('You are Simplex Assistant.')
            assert first.index('global-rules') < first.index('personal-rules') < first.index('explicit-extra')
            assert 'alpha-only' not in first and 'beta-only' not in first

            custom_state = root / 'custom-state'
            custom_state.mkdir()
            (custom_state / 'AGENTS.md').write_text('custom-personal-rules')
            custom = get_prompt(alpha, 'assistant', '--assistant-dir', str(custom_state))
            assert 'custom-personal-rules' in custom and '\n\npersonal-rules' not in custom
            assert (custom_state / 'delegations.jsonl').exists()
            assert (state / 'delegations.jsonl').exists()
            assert not (beta / '.simplex').exists()

            result = run(alpha, 'config', 'set', 'assistant.workspace', str(subdir))
            assert result.returncode == 0, result.stderr
            result = run(alpha, 'config', 'set', 'thinking', 'on')
            assert result.returncode == 0, result.stderr
            configured = get_prompt(beta, 'assistant')
            assert configured == get_prompt(alpha, 'assistant')
            assert configured.index('global-rules') < configured.index('workspace-root') < configured.index('workspace-subdir') < configured.index('explicit-extra')
            assert all(marker not in configured for marker in ('personal-rules', 'alpha-only', 'beta-only'))
            assert not (subdir / '.simplex').exists()

            del env["SIMPLEX_AGENTS_FILE"]
            plain = get_prompt(alpha)
            assert 'alpha-only' in plain and 'global-rules' in plain
            assert 'Simplex Assistant' not in plain and 'personal-rules' not in plain
        finally:
            server.shutdown()
            thread.join()
    print('Assistant CLI instruction scope verified across both launch repositories.')


if __name__ == '__main__':
    main()
