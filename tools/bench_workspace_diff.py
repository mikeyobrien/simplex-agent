#!/usr/bin/env python3
import argparse
import json
import math
import os
from pathlib import Path
import subprocess
import tempfile


def percentile(values, p):
    return sorted(values)[math.ceil(len(values) * p) - 1]


def fixture(root, count, env):
    def git(*args):
        subprocess.run(["git", "-C", str(root), *args], check=True, env=env)

    git("init", "--quiet", "--template=")
    for shard in range(math.ceil((count - 1) / 1000)):
        directory = root / f"d{shard:03d}"
        directory.mkdir()
        for i in range(shard * 1000, min((shard + 1) * 1000, count - 1)):
            text = "first\noriginal\nthird\n" if i < 100 else f"first\nfixture-{i:06d}\nthird\n"
            (directory / f"{i:06d}.txt").write_text(text, encoding="ascii")
    (root / "generated").write_bytes(b"a" * (4 * 1024 * 1024))
    git("add", ".")


def main():
    parser = argparse.ArgumentParser(description="Benchmark fresh per-call workspace capture on disposable Git fixtures")
    parser.add_argument("--files", type=int, nargs="+", default=[1000, 20000, 100000])
    parser.add_argument("--iterations", type=int, default=10)
    parser.add_argument("--binary", type=Path)
    parser.add_argument("--capture-ms", default=5000, type=int)
    args = parser.parse_args()
    if args.iterations < 1 or args.capture_ms < 1 or min(args.files) < 101:
        parser.error("expected positive iterations and at least 101 files")
    repo = Path(__file__).resolve().parents[1]
    env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
    env.update(GIT_CONFIG_NOSYSTEM="1", GIT_CONFIG_GLOBAL=os.devnull)
    with tempfile.TemporaryDirectory(prefix="simplex-workspace-bench-") as directory:
        private = Path(directory)
        binary = args.binary.resolve() if args.binary else private / "workspace-diff-bench"
        if not args.binary:
            subprocess.run(["zig", "build-exe", "src/workspace_diff_bench.zig", "-lc", "-O", "ReleaseFast", f"-femit-bin={binary}"], cwd=repo, check=True)
        for count in args.files:
            with tempfile.TemporaryDirectory(dir=private) as workspace:
                fixture(Path(workspace), count, env)
                for scenario in ("noop", "one", "hundred", "generated"):
                    text = subprocess.check_output([binary, workspace, private, scenario, str(args.iterations), str(args.capture_ms)], text=True, env=env)
                    samples = [json.loads(line) for line in text.splitlines()]
                    result = {"tracked": count, "scenario": scenario, "samples": len(samples), "capture_ms": args.capture_ms}
                    for key in ("disabled_us", "added_us", "preview_us", "cached_us"):
                        values = [s[key] for s in samples]
                        result[key] = [percentile(values, p) for p in (0.50, 0.95)]
                    for key in ("store_bytes", "payload_budget_bytes", "preview_bytes", "preview_lines", "files", "oversized", "truncated", "bench_rss_bytes", "git_rss_bytes"):
                        result[key] = max(s[key] for s in samples)
                    print(json.dumps(result), flush=True)


if __name__ == "__main__":
    main()
