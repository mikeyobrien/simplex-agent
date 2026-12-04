# Orchestrator research: delegation without supervision overhead

[Orchestrator mode design](../orchestrator-mode.md) · Research notes, not a feature specification.

**Question:** Can someone hand work off, keep thinking about their original goal (or leave entirely), and get the right decision back without managing a fleet? Three patterns recur: route by the work required, keep status available without demanding attention, and deliver results to whoever can act on them. The useful unit is a user request or decision, not a worker or notification.

[SGX follow-up: verified workflows and firsthand accounts](sgx-field-notes.md)

## Foreground timing: the interface has a clock; the decider doesn't need one

| Source | Finding and limit | Implication for Simplex |
|---|---|---|
| [Nielsen, Response Times: The 3 Important Limits](https://www.nngroup.com/articles/response-times-3-important-limits/) | Approximately 0.1, 1 and 10 seconds distinguish perceived immediacy, uninterrupted thought, and sustained attention **while waiting on an interface**. Not an agent-loop benchmark. | Acknowledge input and keep the composer available. Don't convert the figures into “delegate after two seconds.” |
| [Adamczyk & Bailey, *If not now, when?*](https://doi.org/10.1145/985692.985727) | Interruption cost depends on where the interruption falls within the user's task. A pause in keystrokes is not proof that the task has ended. | Park completions. Update the row quietly; surface a result at a turn boundary or when asked. |
| [TimeBench](https://arxiv.org/abs/2311.17667) | Finds gaps in temporal reasoning on benchmark questions. It does **not** measure predictions of an agent's own wall-clock runtime. | Don't ask the decider for an ETA or treat a model's duration guess as a routing signal. |
| [Adaptive-RAG](https://aclanthology.org/2024.naacl-long.389/) | Routes questions between direct answers, single retrieval and iterative retrieval. Evidence from QA, not a validation of coding-agent routing. | Distinguish recorded evidence, a named foreground-safe lookup, and work requiring investigation or an external wait. |
| [Vidur](https://arxiv.org/abs/2405.05465) | Models inference latency using profiling and deployment conditions. A tool-using loop adds further waits and retries. | Measure actual provider, queue and tool latency. Use the runtime, not the prompt, to enforce foreground policy. |

**Routing example:** “Why did the build fail?” is inline if a stored diagnostic explains it. The same words call for delegation if all we have is an exit code and someone must reproduce the failure. Reading recorded build status and running the build are both one tool call; only the former is a bounded lookup. Treat the design's **15 seconds as a soft runtime budget to test**, not a researched optimum. If a short task becomes an investigation, promote the existing run; don't restart it or interrupt a useful answer already streaming.

## Agent products: three complementary precedents

| Prior art | What it actually does | What to borrow or test |
|---|---|---|
| [Firstmate](https://github.com/kunchenguid/firstmate) | One liaison supervises workers in separate sessions and worktrees. **Scout** returns findings; **ship** delivers authorized changes. A [community task panel](https://github.com/koradon/claude-mod-firstmate-tasks) adds a clickable above-prompt summary of in-flight work and pending decisions; a separate [fleet lamp](https://github.com/jayjongcheolpark/firstmate-mods) experiments with an even smaller indicator. | Closest precedent for our row. A label should say what the user authorized: “Diagnose startup” is not permission to fix it. Try a static summary before animation. Add-ons show that people wanted this affordance, not that a ticker beats a badge. |
| [Claude Projects](https://support.claude.com/en/articles/9517075-what-are-projects) | Classic Projects shares instructions and knowledge across chats. The **new Projects beta**, by contrast, describes one project conversation, parallel cloud threads, and a summary of what's done or waiting on the user. | Closest conversation model. Keep the project as the place to return to; show where work runs when that affects permissions or whether it survives closing the laptop. Don't assume classic Projects runs background jobs. |
| [Cursor Agents Window](https://cursor.com/blog/cursor-3) and [Cloud Agents](https://cursor.com/docs/cloud-agent) | Bring parallel sessions into a workspace and support handoff between cloud and local work. | Keep a direct path from the summary to the evidence, diff, or worker. The user may want to stay on one goal and inspect the trace while the investigation runs. |

Other useful comparisons:

- [Claude Code agent teams](https://code.claude.com/docs/en/agent-teams) distinguish the coordinating lead from independently addressable teammates. Let “narrow it to Linux” work from the main thread and allow an explicit steer to a stable task handle when needed. This is separate from Claude Projects.
- [Codex's original async workflow](https://openai.com/index/introducing-codex/) separates dispatch, execution and review. [Conductor](https://docs.conductor.build/) makes isolated workspaces, diffs and merge explicit. A chat summary shouldn't be the only way to inspect or take over the work.
- [Gas Town](https://github.com/steveyegge/gastown) uses a Mayor to coordinate workers and convoys to group work; [Beads](https://github.com/steveyegge/beads) tracks dependencies and claimable work. Borrow the grouping but also reconcile the results. Collapsing 100 outputs into one folder still leaves the user 100 things to review.

## Established open-source workflows

| Workflow | User experience worth preserving | Simplex analogue |
|---|---|---|
| [Zulip topics](https://zulip.com/help/follow-a-topic) and [resolution](https://zulip.com/help/resolve-a-topic) | Return to a named subject instead of replaying a stream. Following, reading and resolving serve different purposes. | Group by request; distinguish **seen** from **handled**. Opening an approval on a phone should not clear it from the desktop. |
| [Magit](https://magit.vc/) status buffer | Expand the item you're looking at and act on the selected hunk rather than describing its location again ([user example](https://news.ycombinator.com/item?id=9594825)). | Select a job, inspect its evidence and steer that job in place. Make the target explicit without retargeting the chat draft. |
| [tmux detach/reattach](https://github.com/tmux/tmux/wiki/Getting-Started) | Disconnecting a client need not stop the job. [One user's Friday build](https://news.ycombinator.com/item?id=26689415) was still accessible when they reattached on Monday. | Make closing the view and stopping the job distinct. Report paused, completed, waiting, or last contact as observed; don't promise persistence the executor can't provide. |

## What practitioners liked and disliked

These are public, self-selected accounts, not customer interviews or prevalence estimates. Product docs above describe intended behavior; a community extension shows what someone built; a reported issue describes one experience, not every version.

| Firsthand account | Signal for the design |
|---|---|
| A [Firstmate user](https://news.ycombinator.com/item?id=49187254) was pleasantly surprised by how well orchestration worked even with less capable agents. A [Gas Town-inspired developer](https://news.ycombinator.com/item?id=48827746) borrowed the Mayor idea for an existing Jira workflow. Conversely, [another developer](https://news.ycombinator.com/item?id=50737761) found splitting and merging work for a dozen-plus agents mentally exhausting. | The liaison earns its place by removing coordination work, not by increasing the number of workers a user can see. |
| A [Claude Projects user](https://news.ycombinator.com/item?id=50377512) liked returning to a main orchestrator chat with repository context intact but found local execution and permissions hard to see. | Show the condition that matters: “Running locally · pauses if this machine sleeps” or “Waiting for permission,” not just “running.” |
| One [Cursor user](https://news.ycombinator.com/item?id=48567240) valued local/cloud handoff and following up by phone, but found mobile more limited. [Another daily user](https://news.ycombinator.com/item?id=44362112) found parallel agents distracting and preferred to read related docs or review code while one task ran. | A free composer is permission to switch goals, not a demand to multitask. Keep the one-job case good, including on a narrow viewport. |
| A [Codex user](https://news.ycombinator.com/item?id=44499649) liked leaving a task to run but disliked long async revision cycles; they often finished the last bit themselves. A [mobile agent user](https://news.ycombinator.com/item?id=46502127) liked notifications but could review only two or three streams comfortably. [Another practitioner](https://news.ycombinator.com/item?id=47495915) preferred small reviewable chunks of one task. | State “done when” before dispatch. Make takeover as easy as rework. Review capacity is not a worker concurrency limit. |
| In a [Codex CLI issue](https://github.com/openai/codex/issues/15723), a user reported having to poll or ask for an update because the parent didn't wake on background completion. | Wake the **recipient**, not necessarily the human. Evidence for another investigation goes straight there; only an actionable blocker raises “needs you.” |
| A [Zulip user](https://news.ycombinator.com/item?id=21818407) could catch up by topic after weeks away. [Another](https://news.ycombinator.com/item?id=46957276) used unread messages as reminders because merely looking could clear a notification. | A since-you-left digest helps re-entry, but isn't a durable decision list. An unresolved request stays actionable after it has been viewed. |

## What to validate in Simplex

1. **Routing and responsiveness.** Compare routing by work shape alone against the same routing with soft runtime promotion. Measure decider overhead, time until the next message is *acted on*, and how often trivial work creates a job the user must track.
2. **Static row versus ticker.** Start with pinned attention counts; compare optional wide-screen activity text against the static row. Can someone spot a blocker and finish an unrelated draft without losing their place? On a phone, drop the ticker before the summary wraps. No essential information should require watching it scroll.
3. **Handback under fan-out.** Finish three workers: one sends evidence to another job, one contributes a completed result, one needs approval. Compare “3 completed” with a single request-level summary containing evidence and the decision. Check that the user can steer or take over without opening three transcripts. Repeat with 100 workers under one request.
4. **Friday to Monday.** Start locally, inspect a pending decision on a phone without answering, then return on desktop. Can the user tell what survived, what changed, and exactly what still needs them? Seen must not mean resolved; stale contact must not masquerade as progress.
