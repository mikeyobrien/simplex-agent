from __future__ import annotations

import json
import os
import shlex
import tempfile
from pathlib import Path

from harbor.agents.base import BaseAgent
from harbor.environments.base import BaseEnvironment
from harbor.models.agent.context import AgentContext

BIN_AMD64 = Path(os.environ.get("SIMPLEX_BIN_AMD64", "/tmp/simplex-bench/linux-amd64/bin/simplex-agent"))
BIN_ARM64 = Path(os.environ.get("SIMPLEX_BIN_ARM64", "/tmp/simplex-bench/linux-arm64/bin/simplex-agent"))


class _SimplexBaseAgent(BaseAgent):
    provider: str = "openai"
    default_model: str = "inkling-2-mini"
    default_base_url: str = "http://localhost:8010/v1"
    default_effort: str = "xhigh"

    def version(self) -> str | None:
        return "0.1.0"

    async def setup(self, environment: BaseEnvironment) -> None:
        arch_res = await environment.exec("uname -m")
        arch = (arch_res.stdout or "").strip()
        src = BIN_ARM64 if arch in ("aarch64", "arm64") and BIN_ARM64.exists() else BIN_AMD64
        if not src.exists():
            raise RuntimeError(
                f"Missing Linux simplex-agent binary at {src}. "
                "Cross-compile with: zig build -Dtarget=x86_64-linux-musl -Dcpu=baseline -Doptimize=ReleaseFast -p /tmp/simplex-bench/linux-amd64"
            )
        await environment.upload_file(src, "/usr/local/bin/simplex-agent")
        chmod_res = await environment.exec("chmod 755 /usr/local/bin/simplex-agent")
        if chmod_res.return_code != 0:
            raise RuntimeError(f"chmod simplex-agent failed: {chmod_res.stderr}")

    async def run(
        self,
        instruction: str,
        environment: BaseEnvironment,
        context: AgentContext,
    ) -> None:
        model = self.model_name or self.default_model
        if "/" in model:
            model = model.split("/", 1)[1]

        env: dict[str, str] = {
            "SIMPLEX_PROVIDER": self.provider,
            "SIMPLEX_MODEL": model,
            "SIMPLEX_EFFORT": os.environ.get("SIMPLEX_EFFORT", self.default_effort),
            "SIMPLEX_HOME": "/tmp/simplex-home",
            "NO_COLOR": "1",
        }
        if self.provider == "openai":
            env["SIMPLEX_BASE_URL"] = os.environ.get("SIMPLEX_BASE_URL", self.default_base_url)
            if os.environ.get("SIMPLEX_API_KEY"):
                env["SIMPLEX_API_KEY"] = os.environ["SIMPLEX_API_KEY"]

        with tempfile.NamedTemporaryFile("w", suffix=".txt", delete=False, encoding="utf-8") as tmp:
            tmp.write(instruction)
            prompt_local = Path(tmp.name)
        try:
            await environment.upload_file(prompt_local, "/tmp/simplex_prompt.txt")
        finally:
            prompt_local.unlink(missing_ok=True)

        cmd = (
            'export PATH="$HOME/.local/bin:/usr/local/bin:$PATH"; '
            'mkdir -p /tmp/simplex-home; '
            'PROMPT_CONTENT="$(cat /tmp/simplex_prompt.txt)"; '
            f'/usr/local/bin/simplex-agent --provider {shlex.quote(self.provider)} --prompt "$PROMPT_CONTENT"'
        )
        res = None
        try:
            res = await environment.exec(cmd, env=env)
        finally:
            self.logs_dir.mkdir(parents=True, exist_ok=True)
            if res is not None:
                (self.logs_dir / "simplex-stdout.txt").write_text(res.stdout or "", encoding="utf-8")
                (self.logs_dir / "simplex-stderr.txt").write_text(res.stderr or "", encoding="utf-8")
            try:
                journal_dump = await environment.exec(
                    'sh -c \'f=$(ls -t .simplex/sessions/*.jsonl 2>/dev/null | head -1); if [ -n "$f" ]; then cat "$f"; fi; rm -rf .simplex /tmp/simplex_prompt.txt\''
                )
                journal_text = journal_dump.stdout or ""
            except Exception:
                journal_text = ""
            rc = res.return_code if res is not None else -1
            if journal_text.strip():
                (self.logs_dir / "simplex-session.jsonl").write_text(journal_text, encoding="utf-8")
                self._populate_context_from_journal(journal_text, rc, context)
            else:
                context.metadata = {
                    "provider": self.provider,
                    "model": model,
                    "return_code": rc,
                }

    def _populate_context_from_journal(
        self, journal_text: str, return_code: int, context: AgentContext
    ) -> None:
        in_tok = 0
        out_tok = 0
        cache_tok = 0
        model_calls = 0
        bash_calls = 0
        codemode_calls = 0
        total_elapsed_ms = 0
        ttft_samples: list[int] = []

        for line in journal_text.splitlines():
            line = line.strip()
            if not line or not line.startswith("{"):
                continue
            try:
                rec = json.loads(line)
            except json.JSONDecodeError:
                continue
            ev = rec.get("event") or {}
            if "model_reply" in ev:
                mr = ev["model_reply"]
                model_calls += 1
                total_elapsed_ms += int(mr.get("elapsed_ms") or 0)
                if mr.get("ttft_ms") is not None:
                    ttft_samples.append(int(mr["ttft_ms"]))
                usage = mr.get("usage") or {}
                in_tok += int(usage.get("prompt_tokens") or 0)
                out_tok += int(usage.get("completion_tokens") or 0)
                cache_tok += int(usage.get("cached_tokens") or 0)
                if mr.get("kind") == "codemode":
                    codemode_calls += 1
            elif "bash_result" in ev:
                bash_calls += 1

        context.n_input_tokens = in_tok
        context.n_output_tokens = out_tok
        context.n_cache_tokens = cache_tok
        context.metadata = {
            "provider": self.provider,
            "return_code": return_code,
            "model_calls": model_calls,
            "codemode_calls": codemode_calls,
            "bash_calls": bash_calls,
            "total_model_elapsed_ms": total_elapsed_ms,
            "avg_ttft_ms": round(sum(ttft_samples) / len(ttft_samples)) if ttft_samples else None,
        }


class SimplexNativeAgent(_SimplexBaseAgent):
    provider = "openai"
    default_model = "inkling-2-mini"

    @staticmethod
    def name() -> str:
        return "simplex-native"
