#!/usr/bin/env python3
import argparse
import datetime
import json
import pathlib
import platform
import re
import statistics
import subprocess
import sys
import time


REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
BASELINES_MD = REPO_ROOT / "docs" / "baselines.md"
BASELINES_START = "<!-- baselines:start -->"
BT = chr(96)


def code(s):
    return BT + str(s) + BT


def find_zig_cmd():
    try:
        res = subprocess.run(["zig", "version"], capture_output=True, text=True)
        if res.returncode == 0 and res.stdout.strip():
            return ["zig"], res.stdout.strip()
    except FileNotFoundError:
        pass
    res = subprocess.run(
        ["mise", "x", "zig@0.17.1", "--", "zig", "version"],
        capture_output=True,
        text=True,
        check=True,
    )
    return ["mise", "x", "zig@0.17.1", "--", "zig"], res.stdout.strip()


def git_info():
    rev = subprocess.run(
        ["git", "rev-parse", "--short", "HEAD"],
        cwd=REPO_ROOT,
        capture_output=True,
        text=True,
        check=True,
    ).stdout.strip()
    dirty = bool(
        subprocess.run(
            ["git", "status", "--porcelain"],
            cwd=REPO_ROOT,
            capture_output=True,
            text=True,
            check=True,
        ).stdout.strip()
    )
    return rev, dirty


def host_info():
    system = platform.system()
    machine = platform.machine()
    release = platform.release()
    cpu = platform.processor() or machine
    mem = ""
    if system == "Linux":
        try:
            for line in pathlib.Path("/proc/cpuinfo").read_text().splitlines():
                if line.startswith("model name"):
                    cpu = line.split(":", 1)[1].strip()
                    break
        except OSError:
            pass
        try:
            for line in pathlib.Path("/proc/meminfo").read_text().splitlines():
                if line.startswith("MemTotal:"):
                    kb = int(line.split()[1])
                    mem = f"{kb / (1024 * 1024):.0f} GiB RAM"
                    break
        except OSError:
            pass
        os_tag = f"{machine}-linux"
    elif system == "Darwin":
        try:
            cpu = subprocess.run(
                ["sysctl", "-n", "machdep.cpu.brand_string"],
                capture_output=True,
                text=True,
            ).stdout.strip() or cpu
            mem_b = int(
                subprocess.run(
                    ["sysctl", "-n", "hw.memsize"],
                    capture_output=True,
                    text=True,
                ).stdout.strip()
            )
            mem = f"{mem_b / (1024 ** 3):.0f} GiB RAM"
        except Exception:
            pass
        os_tag = f"{machine}-macos"
    else:
        os_tag = f"{machine}-{system.lower()}"
    parts = [cpu]
    if mem:
        parts.append(mem)
    parts.append(f"{system} {release}")
    return os_tag, ", ".join(parts)


def percentile(sorted_vals, pct):
    if not sorted_vals:
        return 0.0
    idx = (len(sorted_vals) - 1) * pct // 100
    return sorted_vals[idx]


def measure_cli_startup(binary_path, warmup=5, reps=50):
    for _ in range(warmup):
        subprocess.run(
            [str(binary_path), "--version"],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            check=True,
        )
    samples_ms = []
    for _ in range(reps):
        t0 = time.perf_counter_ns()
        subprocess.run(
            [str(binary_path), "--version"],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            check=True,
        )
        samples_ms.append((time.perf_counter_ns() - t0) / 1e6)
    samples_ms.sort()
    return {
        "p50_ms": percentile(samples_ms, 50),
        "p95_ms": percentile(samples_ms, 95),
        "mean_ms": statistics.fmean(samples_ms),
        "reps": reps,
    }


def parse_us(val, unit):
    v = float(val)
    if unit == "ms":
        return v * 1000.0
    return v


def fmt_us(us):
    if us >= 1000.0:
        return f"{us / 1000.0:.2f} ms"
    if us < 1.0:
        return f"{us:.2f} µs"
    return f"{us:.1f} µs"


def parse_bench_output(text):
    rows = {}
    patterns = [
        ("keystroke_multiline_draft", r"1\. keystroke_multiline_draft[^:]*:\s*p50=([\d.]+)(us|ms)\s+p95=([\d.]+)(us|ms)\s+mean=([\d.]+)(us|ms)"),
        ("spinner_only_frames", r"2\. spinner_only_frames[^:]*:\s*p50=([\d.]+)(us|ms)\s+p95=([\d.]+)(us|ms)\s+mean=([\d.]+)(us|ms)\s+rows/frame=([\d.]+)\s+bytes/frame=([\d.]+)"),
        ("streamed_markdown_reply", r"3\. streamed_markdown_reply[^:]*:\s*p50=([\d.]+)(us|ms)\s+p95=([\d.]+)(us|ms)\s+mean=([\d.]+)(us|ms)"),
        ("large_tool_card_toggle", r"4\. large_tool_card_toggle[^:]*:\s*p50=([\d.]+)(us|ms)\s+p95=([\d.]+)(us|ms)\s+mean=([\d.]+)(us|ms)\s+scanned/expand=(\d+)B"),
        ("journal_recovery", r"5\. journal_recovery[^:]*:\s*p50=([\d.]+)(us|ms)\s+p95=([\d.]+)(us|ms)\s+reads/open=(\d+)\s+allocs/open=(\d+)\s+bytes/open=(\d+)"),
        ("submit_to_provider", r"6\. submit_to_provider[^:]*:\s*p50=([\d.]+)(us|ms)\s+p95=([\d.]+)(us|ms)\s+allocs/turn=(\d+)\s+bytes/turn=(\d+)"),
        ("recall_search_unfiltered", r"search unfiltered:\s*p50=([\d.]+)(us|ms)\s+p95=([\d.]+)(us|ms)"),
        ("recall_search_filtered", r"search session\+kind:\s*p50=([\d.]+)(us|ms)\s+p95=([\d.]+)(us|ms)"),
        ("recall_search_index", r"search lexical index:\s*p50=([\d.]+)(us|ms)\s+p95=([\d.]+)(us|ms)\s+\(build=([\d.]+)(us|ms)\s+inc_1sess=([\d.]+)(us|ms)\)"),
        ("recall_expand_read_turn", r"expand readTurn:\s*p50=([\d.]+)(us|ms)\s+p95=([\d.]+)(us|ms)"),
        ("codemode_pure_js", r"pure_js_eval:\s*p50=([\d.]+)(us|ms)\s+p95=([\d.]+)(us|ms)\s+mean=([\d.]+)(us|ms)\s+allocs/exec=(\d+)\s+bytes/exec=(\d+)"),
        ("codemode_file_roundtrip", r"file_write_read:\s*p50=([\d.]+)(us|ms)\s+p95=([\d.]+)(us|ms)\s+mean=([\d.]+)(us|ms)"),
    ]
    for key, pat in patterns:
        m = re.search(pat, text)
        if not m:
            continue
        g = m.groups()
        entry = {
            "p50_us": parse_us(g[0], g[1]),
            "p95_us": parse_us(g[2], g[3]),
        }
        if key in ("keystroke_multiline_draft", "streamed_markdown_reply", "codemode_file_roundtrip"):
            entry["mean_us"] = parse_us(g[4], g[5])
        elif key == "spinner_only_frames":
            entry["mean_us"] = parse_us(g[4], g[5])
            entry["extra"] = f"{g[6]} rows/frame, {g[7]} B/frame"
        elif key == "large_tool_card_toggle":
            entry["mean_us"] = parse_us(g[4], g[5])
            entry["extra"] = f"scanned {int(g[6]):,} B/expand"
        elif key == "journal_recovery":
            entry["extra"] = f"{g[4]} reads, {g[5]} allocs, {int(g[6]):,} B"
        elif key == "submit_to_provider":
            entry["extra"] = f"{g[4]} allocs, {int(g[5]):,} B"
        elif key == "recall_search_index":
            build_us = parse_us(g[4], g[5])
            inc_us = parse_us(g[6], g[7])
            entry["extra"] = f"build {fmt_us(build_us)}, +1 sess {fmt_us(inc_us)}"
        elif key == "codemode_pure_js":
            entry["mean_us"] = parse_us(g[4], g[5])
            entry["extra"] = f"{g[6]} allocs, {g[7]} B"
        rows[key] = entry
    return rows


def pct_var(a, b):
    avg = (a + b) / 2.0
    if avg == 0:
        return "0%"
    diff = abs(a - b) / 2.0 / avg * 100.0
    return f"±{diff:.1f}%"


def load_previous_snapshot(md_text, os_tag):
    pattern = r"<!-- bench-json:(\{.*?\}) -->"
    for m in re.finditer(pattern, md_text):
        try:
            snap = json.loads(m.group(1))
        except json.JSONDecodeError:
            continue
        if snap.get("os_tag") == os_tag:
            return snap
    return None


def fmt_delta(cur_us, prev_us):
    if not prev_us:
        return "baseline"
    pct = (cur_us - prev_us) / prev_us * 100.0
    if abs(pct) < 2.0:
        return f"{pct:+.1f}% (flat)"
    if pct < 0:
        ratio = prev_us / cur_us if cur_us > 0 else 0
        return f"**{pct:+.1f}% ({ratio:.2f}× faster)**"
    return f"{pct:+.1f}%"


def render_entry(date_str, rev, dirty, os_tag, machine_desc, zig_ver, note, bin_bytes, cli_run1, cli_run2, run1, run2, prev_snap):
    rev_label = code(rev) + (" (dirty)" if dirty else "")
    labels = [
        ("cli_cold_start", f"CLI cold start ({code('--version')}, 50 reps)"),
        ("keystroke_multiline_draft", "1. Keystroke-to-frame (40 lines, 3,280 B, 200 reps)"),
        ("spinner_only_frames", "2. Spinner-only frames (200 entries, 500 reps)"),
        ("streamed_markdown_reply", "3. Streamed Markdown reply (48 chunks, 25 reps)"),
        ("large_tool_card_toggle", "4. Large tool-card toggle (400 lines, 100 toggles)"),
        ("journal_recovery", "5. Large journal recovery (1,001 records, 10 reps)"),
        ("submit_to_provider", "6. Submit-to-provider (200 msgs history, 40 reps)"),
        ("recall_search_unfiltered", "7a. Recall search unfiltered (1,092 records, 25 reps)"),
        ("recall_search_filtered", "7b. Recall search session+kind (25 reps)"),
        ("recall_search_index", "7c. Recall lexical index lookup (25 reps)"),
        ("recall_expand_read_turn", f"7d. Recall expand {code('readTurn')} (25 reps)"),
        ("codemode_pure_js", "8a. Codemode sandbox pure JS (100 reps)"),
        ("codemode_file_roundtrip", f"8b. Codemode {code('writeFile')}+{code('readFile')} (50 reps)"),
    ]

    r1 = dict(run1)
    r2 = dict(run2)
    r1["cli_cold_start"] = {"p50_us": cli_run1["p50_ms"] * 1000.0, "p95_us": cli_run1["p95_ms"] * 1000.0, "mean_us": cli_run1["mean_ms"] * 1000.0}
    r2["cli_cold_start"] = {"p50_us": cli_run2["p50_ms"] * 1000.0, "p95_us": cli_run2["p95_ms"] * 1000.0, "mean_us": cli_run2["mean_ms"] * 1000.0}

    prev_metrics = (prev_snap or {}).get("p50_us", {})
    cur_p50 = {}

    lines = [
        f"### {date_str} · {code(rev)} ({os_tag})",
        "",
        f"- **Revision:** {rev_label}",
        f"- **Machine:** {machine_desc}",
        f"- **Toolchain:** Zig {code(zig_ver)}, {code('ReleaseFast')}",
        f"- **Release binary:** {code(f'{bin_bytes:,}')} B ({bin_bytes / (1024 * 1024):.2f} MiB)",
    ]
    if note:
        lines.append(f"- **Note:** {note}")
    lines.append("")
    lines.append("| Benchmark | Run 1 (p50 / p95) | Run 2 (p50 / p95) | Var | Details | vs Prev |")
    lines.append("| --- | --- | --- | --- | --- | --- |")

    for key, label in labels:
        if key not in r1 or key not in r2:
            continue
        a, b = r1[key], r2[key]
        avg_p50 = (a["p50_us"] + b["p50_us"]) / 2.0
        cur_p50[key] = round(avg_p50, 3)
        c1 = f"{code(fmt_us(a['p50_us']))} / {code(fmt_us(a['p95_us']))}"
        c2 = f"{code(fmt_us(b['p50_us']))} / {code(fmt_us(b['p95_us']))}"
        var = pct_var(a["p50_us"], b["p50_us"])
        extra = a.get("extra", "—")
        delta = fmt_delta(avg_p50, prev_metrics.get(key))
        lines.append(f"| {label} | {c1} | {c2} | {var} | {extra} | {delta} |")

    snap = {
        "date": date_str,
        "rev": rev,
        "os_tag": os_tag,
        "bin_bytes": bin_bytes,
        "p50_us": cur_p50,
    }
    lines.append("")
    lines.append(f"<!-- bench-json:{json.dumps(snap, separators=(',', ':'))} -->")
    lines.append("")
    return "\n".join(lines)


def main():
    parser = argparse.ArgumentParser(description="Run simplex ReleaseFast benchmarks and record to docs/baselines.md")
    parser.add_argument("--record", action="store_true", help="Prepend dated entry into docs/baselines.md")
    parser.add_argument("--note", default="", help="Optional note describing the run or optimization")
    args = parser.parse_args()

    zig_cmd, zig_ver = find_zig_cmd()
    rev, dirty = git_info()
    os_tag, machine_desc = host_info()
    date_str = datetime.date.today().isoformat()

    print(f"Building ReleaseFast binary with Zig {zig_ver}...", file=sys.stderr)
    subprocess.run(zig_cmd + ["build", "-Doptimize=ReleaseFast"], cwd=REPO_ROOT, check=True)
    bin_path = REPO_ROOT / "zig-out" / "bin" / "simplex-agent"
    bin_bytes = bin_path.stat().st_size

    print("Measuring CLI cold start (2 consecutive runs)...", file=sys.stderr)
    cli_run1 = measure_cli_startup(bin_path)
    cli_run2 = measure_cli_startup(bin_path)

    print("Running zig build bench -Doptimize=ReleaseFast (Run 1)...", file=sys.stderr)
    out1 = subprocess.run(
        zig_cmd + ["build", "bench", "-Doptimize=ReleaseFast"],
        cwd=REPO_ROOT,
        capture_output=True,
        text=True,
        check=True,
    ).stdout
    print("Running zig build bench -Doptimize=ReleaseFast (Run 2)...", file=sys.stderr)
    out2 = subprocess.run(
        zig_cmd + ["build", "bench", "-Doptimize=ReleaseFast"],
        cwd=REPO_ROOT,
        capture_output=True,
        text=True,
        check=True,
    ).stdout

    run1 = parse_bench_output(out1)
    run2 = parse_bench_output(out2)

    existing = BASELINES_MD.read_text(encoding="utf-8") if BASELINES_MD.exists() else ""
    prev_snap = load_previous_snapshot(existing, os_tag)

    entry = render_entry(
        date_str, rev, dirty, os_tag, machine_desc, zig_ver, args.note,
        bin_bytes, cli_run1, cli_run2, run1, run2, prev_snap,
    )

    if args.record:
        if BASELINES_START not in existing:
            raise RuntimeError(f"Marker {BASELINES_START} not found in {BASELINES_MD}")
        updated = existing.replace(BASELINES_START, BASELINES_START + "\n\n" + entry.rstrip(), 1)
        BASELINES_MD.write_text(updated, encoding="utf-8")
        print(f"Recorded dated baseline to {BASELINES_MD}", file=sys.stderr)
    print(entry)


if __name__ == "__main__":
    main()

