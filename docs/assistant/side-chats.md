# Side-chats

**Status: draft.** A sidebar section for scratch conversations that merge back into the main Assistant thread. This sits next to the Work rail in [Assistant mode](../assistant-mode.md). It does not change `delegations.jsonl`, worktrees, or the foreground session chain.

A side-chat is where an idea is fleshed out. The main thread stays the orchestrator. Opening a delegation today is a read-only peek (`DelegationThread` in `src/tui/app.zig`); steering sends one instruction and does not start a second chat (`docs/assistant/delegation-transcripts.md`). Side-chats are that missing second chat, and they are not jobs.

## 1. Goal, non-goals, flow

**Goal.** From the main thread or the rail, open a scratch conversation, iterate, then merge a brief the foreground assistant can act on.

**Out of scope.** Side-chats do not create `dlg_*` jobs, worktrees, or branches. They do not call `delegate.start`, run bash, or write files. They do not sync GitHub issues. They do not replace `/deepen` (a read-only rewrite of the shared draft) or the Work inspector (`Ctrl+T`, `/work`).

**Flow.**

1. **Open.** In the main composer, `/side` or `/side <seed>` (a new `Command` arm in `src/agent/commands.zig`). Or select **New side chat** in the rail. The chat pane switches the way `App.active_thread` switches for a delegation peek, and the main draft, cursor, and scroll anchor are kept (`closeDelegationThread` already restores a `ChatReturnAnchor`).
2. **Iterate.** The composer talks to the side-chat. Replies stream in that pane. Jobs in the rail keep updating. `Esc` returns to the main thread and leaves the side-chat in `drafting`.
3. **Merge.** `/merge` drafts a brief, leaves it in the side composer for an edit, and posts it only after a second confirm. The pane returns to the main thread. The foreground assistant sees one user message and orchestrates from there, including any `delegate.start` it decides to call.

## 2. Sidebar section

The rail is `src/tui/side_rail.zig`. It docks on the left in Assistant mode at 98 columns (`compact_min`) and goes wide at 118 (`wide_min`). `View` paints an Assistant row, a rule, then `Group` sections `needs_you`, `active`, and `recent` (`max_recent` is 5), then a footer (`Ctrl+T Work · Ctrl+B Hide`). Rows are a `WorkEntry` or chrome. `dock()` hides the rail when `need_you`, `ambient`, and `armed_count` are all zero unless visibility is `.pinned`.

Add a `side` group and a `Row.side_chat` variant that is not a `WorkEntry`. Job actions (`side_rail.Action`: run, snooze, steer, answer, cancel, drop) must not bind to it. A `drafting` or `ready_to_merge` side-chat counts as busy in `dock()`, so the rail stays up with no jobs. `merged` and `discarded` do not.

Wide rail, 34 columns, same clipping rules as today (`min_width` 18, chat keeps `min_chat_cols` 50):

```
▎ ⋔ Assistant                 main
 ─────────────────────────────────
 NEEDS YOU                      1
 ◆ #3 Approve spark-2
   #3 · Proceed with restart?
 ACTIVE                         1
 ● #8 Diagnose cold starts
 SIDE                           2
 ✎ Cache warming            draft
 ⇢ PR split                 merge
 RECENT                         1
 ✓ #2 Leak retest
 Ctrl+T Work · Ctrl+B Hide
```

Compact mode has no section headers today. A side row is still one line: glyph, title, and a one-word state. Detail expands only while that row is selected, matching active jobs.

| State | Rail | Meaning |
| --- | --- | --- |
| `drafting` | `✎`, subtitle `draft` | Open. Further turns allowed. |
| `ready_to_merge` | `⇢`, subtitle `merge` | Brief exists. Editable until confirm. Subtitle is `merge` so it does not read as `JobState.ready` ("ready" / "Ready for review"). |
| `merged` | dim, subtitle `merged` | Brief is on the main thread. Read-only. Kept like recent jobs, capped at 5. |
| `discarded` | omitted | Hidden. File kept. A later `/side restore <id>` can bring it back. |

Glyphs `● ◌ ◆ ✓ ×` stay owned by `glyph()` for `JobState`. Side-chats use `✎` and `⇢` only.

**Keys.** No new Ctrl chord. `Ctrl+B` toggles the rail, `Ctrl+T` opens Work, `Ctrl+D` deepens, `Ctrl+Z` undoes a deepen, `Ctrl+W` deletes a word, `Ctrl+G` opens the editor, `Ctrl+O` toggles tools, `Ctrl+A`/`Ctrl+E`/`Ctrl+N`/`Ctrl+P` move the cursor (`src/tui/terminal.zig`). Inside a side-chat: Enter sends, `/merge` and `/discard` act on that chat, `Esc` returns to main without merging. Clicking the Assistant row still selects main (`rail.selected == null`).

The footer stays Work and Hide. **New side chat** is the first row of the SIDE section, not a third footer action (`footerActionAt` is a half-width split).

## 3. Data model and persistence

A side-chat is not a `JobRecord`. `Store.createJob` allocates `dlg_<n>` (`src/assistant/store.zig`), and worktrees use `simplex/dlg_*` (`src/assistant/worktree_gc.zig`). Reusing that id space would put scratch chats into `workProjection`, the scheduler, and GC.

| Field | Role |
| --- | --- |
| `id` | `sc_<n>`, allocated by the daemon, never `dlg_*`. |
| `title` | First line of the seed, clipped to `max_title_len` (72). |
| `state` | `drafting`, `ready_to_merge`, `merged`, `discarded`. |
| `parent_session_id` | Foreground `SessionWriter.currentSessionId()` at open. |
| `parent_offset` | Journal offset of the last foreground record included. |
| `created_at_ms`, `updated_at_ms` | Rail order. Newest drafting chat first. |
| `merged_entry_id` | `SurfaceHub` transcript id of the posted brief, once merged. |

**Fork point.** Opening copies the foreground fork chain through `parent_offset`. `loadLatestSessionFork` (`src/journal/fork.zig`) already walks `session_start.forked_from` to depth 16 and keeps 40 messages. The side-chat stores that same projection, frozen. Later main-thread turns are not pulled in. The copy is the fork projection (`ForkedEntry`: user, assistant, handback, queued delegation, external-trigger display line), not the raw provider log.

**Where it lives.** The Assistant directory is `~/.simplex/assistant` or `--assistant-dir` (`openControlDir`). The foreground journal is `<assistant_dir>/.simplex/sessions/<uuid>.jsonl` (`SessionWriter.openLazyAt` from `src/main.zig`). Session ids are UUIDv7. `listSessionIds` sorts them, and `findLatestConversationSession` walks from the end, so the latest file with conversation input becomes the next foreground transcript. A side-chat file in that directory would take over the main thread on restart. `checkStableRollback` also scans every file there.

Store side-chats beside the job log, not inside it:

- `<assistant_dir>/side-chats.jsonl` — append-only index (created, retitled, state, fork point, `merged_entry_id`).
- `<assistant_dir>/side-chats/sc_<n>.jsonl` — append-only turns.

Do not bump `schema_version` or `delivery_schema` on `delegations.jsonl`. An older daemon ignores the extra files. Reload the index on startup the way `Store` replays its log. A turn is durable only after its record is appended. A stream in flight at crash is dropped, same as `SurfaceHub` streaming text, which is memory-only (`max_streaming_text_bytes`).

## 4. What merge means

Merge posts **one** user message onto the shared foreground transcript. It does not copy the scratch into `Session.history` turn by turn, and it does not create a job.

Three shapes:

| Option | What lands on the main thread | Cost |
| --- | --- | --- |
| Full transcript | Every side turn, in order. | Faithful, and it floods every attached client. It also blows the 40-message fork window the next time the foreground reloads. Side replies would look like the main assistant had already decided. |
| Condensed summary | One model-written paragraph. | Short. Also lossy, and a summary can invent a decision the user never accepted. |
| Structured brief | One message: **Goal**, **Decisions**, **Open questions**, **Acceptance**. | One extra confirm. The foreground assistant can delegate against acceptance criteria. The scratch stays addressable. |

**Recommendation: the structured brief.** The section names mirror `HandoffPacket` (`goal`, `context`, `stop_condition` in `src/assistant/wake_types.zig`) without storing a packet on a job. Attaching a real `handoff_packet` would queue a worker. `/merge` asks the side-chat model for the four sections, shows them in the side composer, and posts only after confirm. This is the same pause `/deepen` uses: the rewrite sits in the composer until the user accepts it.

Posted text uses the trigger display shape from `createExternalTrigger` (`"{s}: {s}"` in `src/assistant/runner.zig`):

```
side: Cache warming

Goal: ...
Decisions: ...
Open questions: ...
Acceptance: ...
Transcript: sc_4
```

Journal it with `SessionWriter.appendUserRequest` and `UserRequestSource.prompt`, so `Session.attachFork` puts it in model history (`src/agent/chat.zig`). Do not use `appendExternalTriggerGoal`. That writes `external_trigger_goal`, which the fork renders on screen and leaves out of `Session.history`. The test name in `daemon_engine.zig` is the contract: an attributed trigger goal survives restart and is not model history.

**Orchestration.** Merge does not call `assistant trigger`. That RPC is advisory, creates a `dlg_*` job, defaults isolation to `readonly`, sets the recipient to `user`, and never starts a foreground turn (`docs/assistant-daemon.md`). The brief is for the foreground assistant.

Post with a new hub append that broadcasts `entry_append` and does not clear `DraftState`. `submit()` today clears the one shared composer; merge must not wipe a draft someone is typing. Then:

- Foreground `TurnWorker` idle and the shared draft empty: start the turn (`startForegroundTurn`).
- Worker busy, or the draft non-empty: queue it (`enqueueUserMessage` / `pending_submits` in `src/assistant/daemon_engine.zig`) and leave the draft. The brief is visible on every client. The turn starts at the next idle boundary.

Merge never steers a running job and never injects into a turn that is already streaming.

## 5. Model and context

**Model.** Each side turn uses the daemon's current selection, the same `model` and `effort` `SurfaceHub` puts on the snapshot and `set_model` updates. `/model` on any client applies to the next side turn. v1 does not pin a model on the side-chat.

**Context.** The frozen fork from section 3, plus the side-chat's own turns. No live tail of the main thread, no other side-chats, no untrusted trigger payload (the fork only has the `source: goal` display line).

**Tools.** `Session.tools` is empty. The foreground uses `assistant_tools` (`src/agent/tools.zig`), whose `codemode` description exposes `delegate.start`, `bash`, `readFile`, `writeFile`, `recall`, and `mcp`. An empty tool list means a side-chat cannot spawn jobs. The system prompt says this is a scratch conversation: decide and write the brief, do not claim that work has started.

**Worker.** The daemon has one foreground `TurnWorker`. A side-chat must use a second, chat-only worker owned by `DaemonEngine`, so the main thread stays responsive while a scratch reply streams. v1 runs one side-chat turn at a time. Other side-chats queue. The main worker is independent.

## 6. Jobs, the bus, clients, GitHub

**Jobs.** No `dlg_*`, no `parent_id` into `Store`, no `IsolationMode`, no worktree, no `[[delegation:]]` link. A merged brief may lead the main assistant to call `delegate.start`. That job is a normal delegation with its own recipient (`RecipientKind` is `main_thread`, `delegation`, or `user`). The side-chat is not the parent.

**Bus.** TUI, web, and CLI share one `SurfaceHub` on `control.sock` (`max_subscribers` 64). User rows are one transcript. External triggers show up as `source: goal` (`github-webhook: …` in the control-socket tests) because `createExternalTrigger` prefixes the source. That prefix is a display attribution, and those rows are not a second conversation.

Side-chat turns stay off that transcript. They travel as new frames (`side_chat_append`, `side_chat_stream`, `side_chat_update`) and an additive `side_chats` array on the snapshot. Clients that do not know the frames ignore them. Only the confirmed brief is an `entry_append` on the main bus, prefixed `side: <title>`. The side composer is per side-chat. It must not reuse the single shared `DraftState`, or a main-thread keystroke and a side-chat keystroke would clobber each other.

**Clients.** v1 is the TUI. Another attached surface sees the brief appear like any user message, and sees side-chat frames only if it understands them. The web client (`src/assistant/web_assets/app.js`) can gain the section later; until then unknown snapshot fields must not break it.

**GitHub.** There is no issue sync. `assistant trigger --source github` only sets the attribution string on an external job. A merged brief is foreground user text, so it does not open or update an issue. If a brief should become an issue, the main assistant delegates that as ordinary work.

## 7. Rollout

Each slice is one PR. Behavior the slice does not mention stays as it is.

**1. Store and control ops.** Index plus transcript files. Ops: `side_open`, `side_submit`, `side_list`, `side_discard`. No TUI.

Acceptance: restart the daemon and the chat is still `drafting` with its turns. `loadLatestSessionFork` returns the same foreground parent as before the side-chat existed. `delegations.jsonl` is byte-identical. No `dlg_*` id is allocated.

**2. Rail and chat-only turns.** `Row.side_chat`, `/side`, pane switch, second worker, empty tool list.

Acceptance: open from `/side` and from the rail. `Esc` restores the main draft and cursor. A side turn cannot call `codemode`. A running job still updates `ACTIVE` while the side pane is open. With no jobs and one drafting chat, the rail stays visible at ≥98 columns.

**3. Merge.** Brief, confirm, `user_request`, queue rule from section 4.

Acceptance: after confirm, `Session.history` contains the brief and the journal has a `user_request`, not an `external_trigger_goal`. Every subscriber gets one `entry_append`. No trigger job is created. A busy foreground turn is not interrupted; the brief waits. A non-empty shared draft is not cleared. `/discard` removes the row and keeps the file.

**4. Link and web, separate PR.** Render `[[side:sc_4]]` with the same open/read/return rules as `[[delegation:dlg_7k2]]`. Web paints the section from `side_chats`.

Acceptance: an unknown id is non-interactive. Opening the link is read-only and does not merge. A web client from before this slice still attaches.

## 8. Open questions

1. Should a side-chat follow the live `/model` selection (recommended), or pin the model from the moment it was opened?
2. If the main thread moves while a side-chat is open, is the frozen fork enough, or should the pane show a one-line "main thread has moved" banner?
3. Is the tool list empty for good, or should a later slice allow read-only `recall` / `readFile` while `delegate.start`, bash, and writes stay unavailable?
4. Is the confirm step always required, or is `/merge` immediate when the user has just accepted the last reply?
5. After merge, should the row stay under SIDE (capped at 5) or leave the rail immediately and remain only via `[[side:]]`?
6. What cap feels right for `drafting` + `ready_to_merge`? This draft uses 8, so the section cannot outgrow Work.
7. When the shared draft is non-empty, should merge wait (recommended), or is there a case for starting orchestration anyway?
8. Is the web rail in slice 4, or do you want it in the TUI slice?
