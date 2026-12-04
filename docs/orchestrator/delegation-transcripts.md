# Delegation references and transcript peek

[Orchestrator design](../orchestrator-mode.md) · [Clickable prototype](delegation-transcripts.html) (open the local HTML file in a browser; it contains example data only).

A handback should be understandable without reading the worker log. When the user wants evidence, let them open the delegation from the sentence that cites it. Opening is navigation, not a new chat turn, approval, steer, or request to resume the worker.

## What the agent emits

Give the agent stable delegation IDs alongside the names and statuses it is allowed to reference. It can emit an inline reference in an ordinary assistant answer:

~~~text
The extra time is in cache initialization. See [[delegation:dlg_7k2]] for the trace.
~~~

Render the reference as a single focusable link, for example **↳ #7 Diagnose cold starts**. The renderer gets the handle and title from the delegation record, not from the model. The short handle is for conversation; the stored ID is for navigation across renames, rework, and restarts. Repeated references to the same task can have different return locations. The surrounding text remains ordinary Markdown.

Only recognize the exact token in assistant prose, not in quoted material, code spans/blocks, user input, or tool output. Resolve it through the current workspace's authorized delegation registry, never as a file path, URL, shell command, or tool call. An unknown, expired or inaccessible ID gives the same non-interactive “delegation unavailable” label. Malformed tokens stay literal. Only public transcript events belong in this view: use the same redaction and access checks as the worker's own user-facing view, not raw provider payloads, private reasoning, or unfiltered terminal escapes. Recheck access when opening, not just when drawing the link.

## Open, read, return

- **Open:** clicking or tapping anywhere on the visible label, or pressing Enter on a focused link in transcript navigation, opens a read-only view. Ordinary typing and Tab completion in the composer must not be intercepted. Use rendered terminal cell ranges for hit testing across wraps, wide glyphs, and resize; do not print a terminal file hyperlink. If space is tight, keep the handle and a short title; never make the icon the only target.
- **Read:** show the canonical handle/title, state, and user-visible events in order. A completed handback opens at its outcome with preceding evidence scrollable; a running job shows its latest recorded event, not a fabricated answer. Opening while a worker is finishing must not rerun it. Keep the reader's place if new events arrive while they are scrolling up. On a phone-width terminal use the whole transcript area, rather than squeezing two panes side by side.
- **Return:** the heading includes a visible **Back to message** action; Escape does the same. Save the origin message ID, occurrence within the message, and relative scroll position. On return, restore that anchor even after reflow, plus the untouched draft, cursor and selection. If the message no longer exists, fall back to the parent request. A direct open from the work list returns to that list instead. Normal completions can still park while the user is reading.
- **State:** reading may mark evidence seen. It must not acknowledge a steering instruction, accept a result, or resolve a pending approval. The transcript is not an implicit steer input.

## Steering without opening a second chat

**Decision: accepted for orchestrator v1.** Keep the transcript read-only by default. One explicit steer action opens one instruction field. Sending returns a receipt and closes the field; it does not start a worker chat.

The transcript opens for reading. **Steer #7** is a separate, deliberate action; it reveals one labeled instruction field for that job. Send once to collapse it, or cancel with no effect. Escape cancels the field first and leaves the transcript open. Don't refocus the field, show a reply composer, or ask for a second confirmation on an ordinary in-scope steer. Questions and ongoing conversation still belong in the main thread.

A steer uses the same ordered task history as a main-thread steer, not a side conversation. Show a receipt (sent versus worker acknowledged), not a conversational reply. Reading or steering does not approve a proposed fix. If an instruction needs new authority or affects other jobs, the orchestrator handles that decision in the main thread.

## Interaction checks

1. Cite one job in two messages. Open the second reference, read the trace, resize, then return. Land on the second occurrence, not the first or the end of chat; preserve an unrelated draft and its cursor.
2. Open a live job while a decision is pending. Scroll back; a new event should not move the reader. Closing the view leaves the decision pending.
3. Render a literal token in code, and a forged ID in assistant prose. Neither becomes a path, action, or link to another workspace. Revoking access after render yields the same unavailable state on open.

**Prototype boundary:** the HTML example demonstrates inline rendering, repeated links, literal code, an unavailable reference, keyboard/touch activation, and return navigation. It uses a fixture registry and preclassified prose/code segments, not a Markdown parser. The one-shot steer and sent receipt use session-only fixture data; there is no dispatch or simulated worker acknowledgement. Durable log lookup, terminal cell hit testing, live event updates, and integration with Simplex's transcript navigation require the delegation runtime.
