# Workspace diffs on codemode cards

**Status:** Standalone prototype measured; not wired into codemode or enabled.

Show users the net file changes between the start and end of one codemode call, including edits made through Bash. This is a review aid, not an audit of who wrote each file or a way to undo changes.

## Prior art

| Project | What it does | What to borrow |
| --- | --- | --- |
| [OpenCode workspace snapshots](https://github.com/anomalyco/opencode/blob/dev/packages/core/src/snapshot.ts) | Captures working trees in a separate Git repository and compares trees for changed files and patches. It applies source-repo ignore rules when reporting changes and caps untracked file size during capture. | Snapshot outside the user's Git index. Use its [snapshot benchmarks](https://github.com/anomalyco/opencode/blob/dev/packages/core/perf/snapshot.bench.ts) as a fixture template. OpenCode's [Code Mode snapshots](https://github.com/anomalyco/opencode/blob/dev/packages/core/src/codemode/snapshots.ts) are a separate feature for suspended program state. |
| [Codex turn diff tracker](https://github.com/openai/codex/blob/main/codex-rs/core/src/turn_diff_tracker.rs) | Tracks committed apply_patch edits, caches rendered diffs, and gives content-exact diff computation a 100 ms timeout. It does not provide general shell-write tracking. | Cache rendered patches and set an explicit computation budget; do not assume Codex's timeout is the right budget for Simplex. |
| [Pi edit tool](https://github.com/badlogic/pi-mono/blob/main/packages/coding-agent/src/core/tools/edit.ts) | Computes a display diff for structured edits before writing. The [edit renderer](https://github.com/badlogic/pi-mono/blob/main/packages/coding-agent/src/core/tools/renderers/edit.ts) shows it in the tool card. | Put the diff on the card that ran the edit, without requiring a separate review screen. |
| [Claude Code checkpoints](https://code.claude.com/docs/en/checkpointing#bash-command-changes-not-tracked) | Tracks edits through its file tools. Shell changes to a previously tracked file can be covered; files changed only by Bash are not tracked. | State the coverage boundary explicitly. Structured edit tracking alone would miss Simplex's Bash-first workflow. |

## First prototype

- **Capture per call.** Opt in for Git workspaces. On the worker, capture immediately before running the script and again after it settles. Compare the captured working-tree content, not the current worktree against HEAD. Use Git for the first prototype, with a private snapshot store and index; leave the user's index, refs, and working files unchanged. Scope capture to the workspace, include tracked files even if dirty and eligible non-ignored untracked files, and exclude Simplex's own state. Do not follow symlinks outside the workspace or descend into submodules.
- **Summarize on the parent card.** Publish a collapsed summary such as **Workspace changes during this call · 3 files · +42 −11**. Opening the card requests a bounded unified patch from the frozen before/after pair, not from the live worktree. Compute it off the TUI thread and cache it for that card. Keep binary or oversized files as file-level entries when possible; label incomplete coverage, capped output, and unavailable capture distinctly from a confirmed empty diff.
- **Keep it separate from tool execution.** Capture and preview failures must not change the script's result, replay it, or weaken journal ordering. A failed or cancelled script can still leave changes; show them if both snapshots are available, otherwise label the preview unavailable. Bound capture time, temporary storage, and preview size. Keep snapshot content local and session-scoped; do not write patches into the journal or include them in model context or recall in v1.

A before/after comparison cannot attribute concurrent editor or background-job writes. Files changed and restored within the call will not appear, and writes after the end capture are not included. Snapshot walks are not atomic; report detected capture races as incomplete. Undo, per-command attribution, non-Git workspaces, and persistent diff history are out of scope.

## Verification before enabling by default

- **Dirty baseline:** Start with staged and unstaged user edits to the same file. Change another line in a codemode call. The card shows only the new edit; the real Git index remains byte-for-byte unchanged. Change the file again before expanding the card and verify the preview still shows the captured pair.
- **Coverage and failure:** Exercise no-op, add, delete, binary, oversized, ignored, and non-UTF-8 paths or contents. Verify no-op and missing coverage are distinguishable. Exercise cancellation and capture failure after a partial edit; verify the tool outcome is unchanged and no command is retried.
- **Performance:** Measure no-op capture overhead first, then a one-file edit, 100-file edit, and large generated-file rewrite. Run on fixed Git fixtures at 1,000, 20,000, and 100,000 tracked files and compare with preview disabled. Record p50/p95 added call latency, time to first expanded patch, peak memory and snapshot storage, and keystroke-to-frame latency while computing a patch. Re-expanding an unchanged card should not recompute its diff. Set default budgets from those results rather than assuming Git capture is cheap.

## Prototype findings

The standalone macOS/Linux engine is in [src/agent/workspace_diff.zig](../src/agent/workspace_diff.zig). Each call owns one mode-0700 bare Git store, two frozen trees, and a cached preview. Source Git only enumerates tracked and eligible untracked paths; the engine reads working-tree bytes directly and builds a fresh private index for each tree. The source index, refs, and working files are not updated. Callers must provide a private parent outside the captured workspace, keep the workspace and parent directory handles alive, and serialize access to each session.

Current experimental limits: 5 seconds per capture, 2 seconds per summary or patch, a 32 MiB listing ceiling, and a 128 MiB budget for unique blob payload plus per-blob overhead (not a physical-disk quota). Files over 1 MiB through 16 MiB are fingerprinted for binary-style, file-level entries; larger files are omitted and flagged as incomplete. Listing/index metadata, import staging files, and compressed objects also occupy disk during capture. Preview stops at complete lines within both 32 KiB and 400 lines; the independent summary still counts the entire captured delta. Patches are byte strings and must be sanitized before rendering. The engine does not apply Git clean filters or read global Git configuration; repo-local ignore rules apply. Read-time race detection is best effort, not a guarantee of a coherent filesystem snapshot.

Reproduce the fixtures (Zig and Git required):

    python3 tools/bench_workspace_diff.py --files 1000 20000 --iterations 10
    python3 tools/bench_workspace_diff.py --files 100000 --iterations 5 --capture-ms 15000

The harness creates and stages deterministic disposable repositories. Each scenario starts with a new store for each sample. Disabled runs perform only the fixture edit. Added call time includes store initialization, both captures, and the collapsed summary, minus the same edit with capture disabled; it excludes fixture setup, first expansion, and store cleanup. Preview time is measured separately. These are local warm-filesystem measurements, not production SLAs.

### Results

Apple M4 Max, macOS 27.2.1, Apple Git 2.54.0, Zig 0.17.1 ReleaseFast. All timings below are milliseconds, p50 / p95 (nearest rank).

| Tracked | Scenario | Disabled | Added call time | First patch |
| ---: | --- | ---: | ---: | ---: |
| 1,000 | No-op | 0 / 0 | 110.2 / 112.1 | 0 / 0 |
| 1,000 | One file | 0.046 / 0.065 | 129.8 / 156.8 | 6.9 / 9.4 |
| 1,000 | 100 files | 4.1 / 4.9 | 140.5 / 206.0 | 10.5 / 12.1 |
| 1,000 | 4 MiB rewrite | 0.307 / 0.406 | 139.0 / 187.3 | 7.0 / 9.3 |
| 20,000 | No-op | 0 / 0 | 1119.4 / 1286.1 | 0 / 0 |
| 20,000 | One file | 0.046 / 0.082 | 1132.5 / 1164.1 | 6.8 / 8.3 |
| 20,000 | 100 files | 3.8 / 13.7 | 1137.5 / 1219.3 | 10.0 / 12.9 |
| 20,000 | 4 MiB rewrite | 0.302 / 0.658 | 1130.7 / 1161.3 | 6.6 / 8.8 |
| 100,000 | No-op | 0 / 0 | 6769.2 / 10185.0 | 0 / 0 |
| 100,000 | One file | 0.056 / 0.106 | 6026.0 / 6695.1 | 7.3 / 7.5 |
| 100,000 | 100 files | 3.9 / 20.6 | 6097.0 / 6683.4 | 10.8 / 12.5 |

The 1,000- and 20,000-file cases used 10 samples per scenario; the 100,000-file cases used five, so their p95 is the observed maximum. A separate 100,000-file run hit the 5-second capture budget; the table uses 15 seconds there for measurement only.

- One-file previews were 170–174 bytes / 9 lines; 100-file previews stopped at 400 lines and 7,601–7,781 bytes while the summary still counted all 100 files. The 4 MiB rewrites produced a 3-line binary-style entry without storing the generated content. Re-expansion reused the same cached allocation and took less than the timer's 1 µs resolution.
- Retained snapshot stores peaked at approximately 103 KiB, 1.72 MiB, and 8.56 MiB for the three fixture sizes. These retained sizes exclude transient capture staging and the private index. Separate RSS samples reported peaks of 13.1/5.8 MiB (harness/largest Git child) at 1,000 files, 24.8/9.2 MiB at 20,000, and 39.9/26.5 MiB in a single 100,000-file no-op run. Harness RSS includes edit buffers, allocator, and benchmark bookkeeping; process peaks are not necessarily simultaneous.
- Keep this opt-in. Full-tree capture dominates the cost even when nothing changes; charging it to every call is not justified by the measured latency. Before default enablement, evaluate incremental capture or a repository-size gate, enforce a session-wide retained-store budget, and measure actual keystroke-to-frame latency and cancellation behavior once the worker and card are wired. This standalone benchmark does not exercise the TUI event loop.
