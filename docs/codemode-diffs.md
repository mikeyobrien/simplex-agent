# Workspace diffs on codemode cards

**Status:** Proposed; performance has not been measured in Simplex.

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
