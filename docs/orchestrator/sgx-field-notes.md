# SGX field notes: delegation, steering and handback

[Orchestrator research index](research.md). This is the follow-up to the four-agent SGX web research run on earlier products and non-agent workflows; KiroCrew and Grok Bot were covered separately. The saved report was used as a lead list, not as independent evidence. The product behaviors below were checked against the linked project sources; the design implications are proposals for Simplex.

**Finding:** a good coordinator removes relay work. A worker finishing, its recipient accepting the result, a user seeing it, and a human needing to decide are four different events. One “done” badge cannot stand for all four.

## What to borrow

| Precedent | What the source supports | What to test in Simplex |
|---|---|---|
| [Firstmate](https://github.com/kunchenguid/firstmate) + [community task panel](https://github.com/koradon/claude-mod-firstmate-tasks) | Scout tasks deliver findings; ship tasks deliver authorized changes. The clickable above-prompt summary is a community add-on, not the core product. | Make the authorized outcome clear before dispatch. Test a static decision count before animating progress. |
| [Infinitary](https://github.com/infinitary-labs/infinitary-apps) | A desktop agent studio with a mobile companion. | When checking in away from the desktop, can the user resolve a blocker rather than just see it? |
| [Lavish](https://github.com/kunchenguid/lavish-axi) | Reviewers can give feedback on HTML artifacts. The artifact supplies the location of the requested edit. | Let a steer point at the finding or diff it concerns; don’t make users describe its location again. |
| [Claude Projects](https://support.claude.com/en/articles/9517075-what-are-projects) | Classic Projects shares knowledge and instructions across chats. The newer beta describes one project conversation and parallel cloud threads. | Preserve a place to return to, but tell the user what is actually running and where. |
| [Claude Code teams](https://code.claude.com/docs/en/agent-teams) | A lead coordinates teammates; the user can also address a teammate directly. | Keep both lead-mediated and explicitly targeted steering; don’t silently redirect the main composer. |
| [Cursor Agents Window](https://cursor.com/blog/cursor-3) | The workspace supports parallel agents and handoff between local and cloud execution. | Expose execution location when it changes permissions, persistence, or the takeover path. |
| [Original async Codex](https://openai.com/index/introducing-codex/) | Independent tasks return changes or answers for inspection. | Finishing execution is not the same event as the recipient accepting the result. |
| [Conductor](https://docs.conductor.build/) | Workspaces, review and merge are explicit parts of the workflow. | The short handback should link straight to a diff or evidence, not force the user to read a transcript. |
| [Gas Town](https://github.com/steveyegge/gastown) / [Beads](https://github.com/steveyegge/beads) | The Mayor coordinates workers; convoys group tasks. Beads tracks dependencies and identifies ready work. | When a dependency finishes, notify its downstream job. A grouped queue still fails if the user must relay every result. |
| [Zulip](https://zulip.com/help/resolve-a-topic) | Resolution is an explicit topic action, not simply reading a message. | Viewing a pending decision on a phone must not clear it on desktop. |
| [Magit](https://magit.vc/) ([user workflow](https://news.ycombinator.com/item?id=9594825)) | From the status buffer a user can expand a file and stage selected chunks. | Selection should give steering an explicit target without changing the user’s draft. |
| [tmux](https://github.com/tmux/tmux/wiki/Getting-Started) | Detach from a session and reconnect to the still-running process; this is not a guarantee against host shutdown. | Distinguish closing the view, pausing execution, and losing contact. |
| [Org capture](https://orgmode.org/manual/Capture.html) / [agenda](https://orgmode.org/manual/Agenda-Views.html) | Capture records an item without requiring immediate triage; agenda views collect work for later. | Park a follow-on now and surface it at a better boundary. This is a UI analogy, not an agent implementation. |

## Likes and dislikes

These are self-selected public accounts, not evidence of how often users prefer a workflow. The Cursor accounts in particular point in opposite directions.

- A Codex user liked working on something else while the agent ran, but found repeated async revisions costly and often preferred to finish the last edits themselves. [Firsthand account](https://news.ycombinator.com/item?id=44499649).
- A daily Cursor user found background agents useful in some contexts but often distracting. Reading related docs while one task runs can be more valuable than starting another task. [Firsthand account](https://news.ycombinator.com/item?id=44362112).
- Another Cursor user liked local/cloud handoff and checking work from a phone, while finding the mobile UI more limited. [Firsthand account](https://news.ycombinator.com/item?id=48567240).
- A Claude Projects user valued picking up the main chat again but found local execution and permissions opaque. [Firsthand account](https://news.ycombinator.com/item?id=50377512).
- One mobile user put their review capacity at two or three concurrent agents. That is a personal constraint, not a system-wide concurrency limit. [Firsthand account](https://news.ycombinator.com/item?id=46502127).
- A Rust Zulip user could return after weeks away and catch up by topic instead of reading the entire stream. [Firsthand account](https://news.ycombinator.com/item?id=21818407).
- Another Zulip user relied on unread messages as reminders: a glance could otherwise make a decision hard to find again. [Firsthand account](https://news.ycombinator.com/item?id=46957276).
- A tmux user described starting a build Friday and reattaching Monday. Their valued outcome was continuity, not a play-by-play notification feed. [Firsthand account](https://news.ycombinator.com/item?id=26689415).
- A developer who tried a dozen-plus agents reported exhaustion from sizing tasks and merging the results. A collapsible list does not remove that work. [Firsthand account](https://news.ycombinator.com/item?id=50737761).

## Two acceptance tests

1. **Handback without human relaying.** One worker returns Linux traces to the diagnosis job; another contributes a passing check; a third proposes a fix outside the approved scope. Only the fix should raise **needs you**. Compare a completion feed with a parent summary that names the evidence and decision. Count needless transcript opens and missed blockers.
2. **Re-entry without losing a decision.** Peek at that fix on a phone without approving it. On desktop the decision must remain actionable, the chat draft intact, and the evidence one selection away. Compare a static row and a ticker; measure whether users find the blocker and resume their draft, not whether they notice motion.

## Limits

Documentation describes intended behavior, not the reliability of a particular deployment. An above-prompt add-on is evidence that someone built one, not that a ticker improves flow. The [Infinitary README](https://github.com/infinitary-labs/infinitary-apps) explicitly credits the creator of Firstmate. That establishes shared authorship, not that Infinitary replaces Firstmate.
