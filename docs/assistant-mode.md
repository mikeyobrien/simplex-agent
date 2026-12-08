# Assistant mode: delegations above the composer

**Status: shipped.** Start with `simplex-agent assistant`. In Assistant mode, the user keeps talking to Simplex while delegated work and scheduled wakes run elsewhere. The main thread owns the conversation; a delegation owns a piece of work. The Work rail (`src/tui/side_rail.zig`) and Work inspector (`src/tui/delegation_ui.zig`) answer one question: **does anything need my attention?**

See also [Assistant & Isolation Boundaries](assistant-and-isolation.md) for role-scoped `AGENTS.md`/`USER.md`, isolation boundaries (`shared`, advisory `readonly`, `worktree`, `container`, and `remote` SSH profiles), trust invariants, and `agy` ACP workers, and [Scheduled Wakes & Backpressure Gates](wakes-and-loops.md) for timers, watch probes, and deterministic completion gates.

[Research and prior art](assistant/research.md) — timing evidence, related workflows, firsthand accounts, and proposed UX checks. See the [verified SGX field notes](assistant/sgx-field-notes.md) for product comparisons and firsthand accounts.

## Routing and steering

The foreground thread's primary job is staying unblocked and responsive to the user. Assistant mode routes **delegate-by-default**:

- **Answer inline** only for direct conversation, status checks, or a single quick, read-only, predictable lookup (treat 15 seconds as a ceiling for foreground work, not a delay before handing off).
- **Delegate immediately** via `delegate.start({ title, goal, place|cwd, isolation })` for any code edits, builds, tests, git commits/PRs, multi-step investigations, external fetches, or uncertain/long-running work — acknowledge the handoff immediately with its `[[delegation:<id>]]` token and return control to the composer without waiting for the worker to finish.
- Use `isolation: 'worktree'` for parallel code edits in Git repositories; omit `isolation` (or use `'shared'`) for non-Git target directories (requesting `worktree` on a non-Git target fails fast at `delegate.start` rather than queuing a doomed worker or silently downgrading the boundary).

A user can ask an unrelated question, request status, or steer a running task from the main thread. “Cold starts only” targets the relevant investigation; if two jobs fit, ask which one. Distinguish **instruction sent** from **worker acknowledged**. A result produced before a scope change must not silently count as the revised result. The main assistant can request rework against the new scope, including from another delegation, while keeping it under the original request.

## Work rail & compact attention summary

In the shipped TUI (Option D left Work rail in `src/tui/side_rail.zig`), **Work** docks on the left at **98 columns** and expands to the wide rail at **118 columns** to show **Needs You**, live progress, armed wakes, and recent outcomes. It hides automatically when no work is active or waiting on you. Press **`Ctrl+B`** to pin or collapse the rail, or **`Ctrl+T`** (or `/work`) to open the full grouped Work inspector at any width. Clicking a job in the wide rail opens a quick peek; **`Esc`** closes it without losing your draft.

In Work, press `[` for **Active** (work in progress or needing attention) or `]` for **Recent** (past outcomes). Use `j`/`k` to select an item and `Tab` to focus its preview. There, `j`/`k` scroll one line, `PgDn`/`PgUp` scroll a page, and `g`/`G` jump to the top/bottom. `Tab` returns to the list. Press `y` to copy the selected item’s full text and evidence, not just the visible lines.

Back in the composer, `Ctrl+W` deletes the previous word. With the foreground turn idle, press `Ctrl+D` on a draft or enter `/deepen <draft>` to refine it in a read-only turn. The rewrite stays in the composer for review; `Ctrl+Z` restores the original before you edit or submit it.

Below rail width (or in compact summaries), the attention summary follows the same single-line hierarchy without stacking progress lines:

~~~text
Single:   Work · Investigating cold starts · running 2h ›
Wide:     Work · 2 need you · 8 running │ Packages: 74/100 checked… ›
Narrow:   Work · 2 need you · 8 running ›
Compact:  Work · 2 need you ›
~~~

Choose the layout by available terminal columns, not device type. Fit complete labels: remove the ticker first, then secondary counts and the task name as necessary. The compact summary only surfaces items needing user input or active in-flight work (**needs you → running → waiting → queued**); **ready**, **failed**, **paused**, and **contact lost** stay with the Assistant to resolve rather than cluttering the user bar. “Needs you” means the user can actually unblock something, not merely that a worker emitted an update.

On wide viewports, an optional horizontal ticker cycles through recent **per-request** milestones in the space left after the fixed summary. Only the activity text moves. Pause motion while the user types; resume after an idle interval. If there is no room for a readable update, omit the ticker. No decision, error requiring action, or unread result should be discoverable only by watching text scroll.

Activate the whole row (tap/click or keyboard action) to open the work list. Put requests needing input first. Group by **user request**, not worker: “Package checks · 74/100 done · 2 need review” is one expandable entry, not 100 notifications. Counts in the row describe requests; child progress belongs in the group. Show unrelated requests separately. Opening the list never silently retargets the chat composer. Offer an explicitly targeted steer input (for example, “Steer package checks”); dismissing the view restores the chat draft, cursor and focus.

## Long-running work and return visits

Keep the task identity, latest meaningful progress, last contact, pending steering and unread outcome available across visits. Separate **running**, **waiting for a known condition** (show what or until when), **blocked on the user**, and **contact lost**. Elapsed time alone proves neither progress nor failure. Show the last known update rather than inventing a percentage or ETA.

Closing the client is not evidence that a worker kept running. If execution survives disconnect, reconcile with the worker on return; if work cannot continue, record **paused** rather than **running**. On return, offer a short “since you left” summary only when items actually **need you** (awaiting your decision); ready, failed, paused, and contact-lost states remain with the Assistant to resolve. A day of progress events should not replay as a day of chat messages.

## Who receives a delegation result?

Set a **recipient** on each delegation: who should receive the result next? This is not necessarily the person who requested the work or will ultimately benefit from it. Record **next action** separately: what should that recipient do with the result?

| Delegation | Recipient (shown as **For:**) | Next action |
|---|---|---|
| Research interruption timing | Main thread | Summarize the findings for the user, route them to another task, or request rework. |
| Find Linux traces | #7 Diagnose cold starts | Use the traces as evidence in the diagnosis. |
| Draft migration plan | User | Review the plan before implementation. |

Show the recipient and next action in the work list, not in the compact row above the composer. On completion, deliver to the named recipient. A main-thread result is a parked follow-on, not a raw report automatically posted to chat. A result for another delegation goes to that job under its stable handle; it does not create a separate user notification. A user-facing result becomes ready for review without taking focus. Count it as **needs you** only if the user's input is required to proceed.

## Completion without interruption

Keep **finished**, **seen**, and **handled** distinct. A worker finishing delivers evidence to its recipient; it does not accept the outcome on the recipient’s behalf. Opening an approval on a phone does not resolve it: keep **needs you** visible on return until the user decides or the request is withdrawn.

A completion for the main thread becomes a follow-on associated with its originating request. If the conversation is busy, park it and update the row in place. Never steal focus, move the cursor, submit the draft, or inject text into a turn in progress. At a clean turn boundary the main assistant can summarize the result, ask for a decision, or send it for rework. Collect child completions into one reviewable outcome per request; unrelated results remain individually accessible. Clear the row only when no work or decision is outstanding and no unread result remains.

Worker questions appear in the main conversation with the job number and title. Type `/answer #7 <your decision>` in the regular composer. You can omit the number when only one worker is waiting. With multiple pending questions, an untargeted `/answer` asks you to name a worker and sends nothing. Ordinary chat goes to the foreground as usual.

For a routine main-thread completion, the assistant reports the result with its delegation link in final prose. Only then does the item clear automatically; the linked transcript remains available. An interrupted report leaves the item Ready, and reopening the app lets the foreground report it again. Failures do not clear automatically.

## Inspecting a delegation from chat

**Decision: accepted for Assistant v1.** Reading a transcript is passive. Steering is one explicitly targeted instruction: send or cancel, then return to reading. No persistent worker composer or extra confirmation for an in-scope instruction. The main thread remains the conversation.

Assistant can cite a job in prose with `[[delegation:dlg_7k2]]`. Render a known, authorized reference as **↳ #7 Diagnose cold starts**. Click, tap, or activate it from transcript navigation to read the worker’s public transcript. **Back to message** (or Escape) returns to the exact reference without disturbing the chat draft. Reading is not approval or rework. To change this job, explicitly choose **Steer #7**. One instruction is sent, its field closes, and the transcript stays read-only; no second chat opens. See the [link contract and interaction checks](assistant/delegation-transcripts.md) and the [clickable prototype](assistant/delegation-transcripts.html).

## Assistant slash commands

Assistant mode registers these commands in `src/agent/commands.zig` (all available without spending a model turn for routine control):

| Command | Action |
| --- | --- |
| `/delegate <goal>` | Start a background delegation |
| `/work` (`Ctrl+T`) | Open the grouped delegation Work inspector |
| `/open <#N\|id>` | Inspect a delegation or wake packet transcript |
| `/steer <#N\|id> <instruction>` | Revise an armed wake or steer a running delegation |
| `/answer <#N\|id> <response>` | Answer a pending decision or approval on a delegation |
| `/done <#N\|id>` | Accept and mark a finished delegation handled |
| `/cancel <#N\|id>` | Cancel a delegation or disarm a wake |
| `/recap [space\|global]` | Summarize where you left off for a Space or globally |
| `/space ...`, `/spaces` | Manage registered Assistant Spaces in `spaces.json` (aliases: `/area`, `/project`, `/areas`) |
| `/wake ...`, `/handoff <goal>` | Set a wake: **Scheduled** for a timer (`inMs` / `at`), **Waiting** for other delegations (`after`), or **Watching** for a shell condition (`when: { cmd }`). Use `/handoff` for a fresh-context handoff (see [Scheduled Wakes & Backpressure Gates](wakes-and-loops.md)) |

## Interaction checks

- Finish “Find Linux traces” with the diagnosis job as recipient. The diagnosis receives the traces; the user sees neither a raw trace report in chat nor a new “needs you” item.

- Start a slow investigation, ask an unrelated question, then narrow the scope. The inline answer does not wait for the investigation; the steer has a visible acknowledgement state and the final summary reflects the revised scope.
- Fan out one package check to 100 workers. One progress row and one expandable request represent the batch; a hundred finishes do not create a hundred chat turns.
- Leave on Friday and return on Monday. The work list distinguishes a completed request, one waiting for approval and one whose worker stopped reporting. Only actionable blockers are labelled “needs you.”
- Resize to phone width while typing as a result arrives. The ticker disappears before the summary wraps, the result remains discoverable, and opening and closing the list restores exactly the same draft and cursor.
