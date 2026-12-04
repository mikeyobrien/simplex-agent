# Rex integration: open workspace file links in splits

**Status:** Proposed. Split placement and literal argument passing verified on Rex 0.1.0-preview.25 (API revision 24). Physical click routing is not yet verified.

## Research

- Rex supplies `$REX_BLOCK` and `$REX_SERVER` in this environment. `rex --autostart=false block inspect --json -- "$REX_BLOCK"` returned the placed terminal block. CLI presence or `$TERM` alone is not proof that Simplex is in Rex.
- `rex split` accepts a block anchor, direction, working directory, focus flag, and JSON output. A disposable right split opened a file whose name contained spaces, a semicolon, and brackets as a single literal argument with `--shell=none`. The response gave the requested anchor and the new block ID.
- Rex advertises `client.url.open`, documented as opening a URL with the client computer's default application. It is not a split operation. No dedicated file-link-to-split action was found in the inspected action lists. `rex api describe session.new_split` documents explicit placement and returns created block IDs; focus and close APIs also exist.
- Simplex emits OSC 8 links in `src/codeshape/highlight.zig` and receives SGR mouse events. `src/tui/app.zig` currently uses press, drag, and release for selection. `src/main.zig` currently routes these events while the worker is idle. Neither implementation alone proves that a physical click on OSC 8 reaches Simplex.

## V1: CLI-backed adapter

1. **Resolve the host.** Lazily validate the inherited block against the inherited Rex server; use a bounded CLI timeout and disable autostart. Do not fall back to the focused pane or a different server when validation fails. Keep ordinary link behavior when Rex support is unavailable or disabled.
2. **Route activation after a physical-client spike.** In a disposable pane, render an ordinary web OSC 8 link and an explicit workspace file link; compare delivered press/release events with mouse reporting enabled, with and without OSC 8 on the file span. Include drag and the client's link modifier, and record the client/version. Prefer a documented native split hook if verified. Otherwise, in active Rex mode only, render eligible file links as styled spans with Simplex-owned hit targets and suppress OSC 8 for those spans to avoid double activation. If that still cannot deliver clicks reliably, ship a keyboard or command path first, not a claim of click support.
3. **Keep hit testing and launching separate.** Attach typed link targets to final rendered cell ranges, using the same wrapping, display widths, and viewport mapping as selection. Activate only on release on the same target after a press without drag; discard stale targets after resize, scroll, or layout changes. Keep web links, selection, and non-Rex rendering unchanged. Route an open-file intent from the TUI to the runtime and run the adapter off the UI thread. Provide a keyboard-accessible open action using the same validation path.
4. **Validate the target.** Start with explicit local file URIs and optional positive `#L<number>` fragments. Decode once, reject invalid encoding, controls, nonlocal authorities and unsupported fragments, and require an existing regular file canonically inside the workspace. Reject symlink escapes and recheck at activation. Do not infer bare paths from Bash output in v1. The user's explicit activation is required; a model or tool result cannot launch an editor merely by emitting a link.
5. **Launch via argv.** Use a user-configured editor argv profile with a known line-number convention; keep the existing shell-based prompt editor separate. Run `rex --autostart=false --timeout 3s split -b BLOCK --split=right --focus=true --shell=none --cwd WORKSPACE --json -- EDITOR ...` with argument boundaries intact and option termination where supported. File links cannot choose the executable, flags, or shell. Require the pane to share the workspace filesystem; do not guess remote path mappings. Report errors in the TUI; if creation times out and the outcome is unknown, do not retry automatically.

## First-class follow-up

Keep Rex code behind a runtime adapter accepting an open-file intent and returning a result or owned block ID. Keep host detection, rendering, and editor configuration distinct. Once the CLI path is proven, evaluate API revision negotiation, typed `session.new_split` requests, focus and reuse of Simplex-owned editor panes, and lifecycle notifications. Do not close or repurpose unrelated panes. Consider a native Rex action only after verifying how supported clients route it and how its target is scoped.

## Acceptance checks

- Use a fake launcher to verify one split request anchored to the inherited block, literal argv for spaces and shell metacharacters, and a correct line argument for the configured editor. Stale anchors, remote URIs, workspace escapes, and malformed fragments must not launch anything.
- Verify wrapped labels, wide Unicode, scroll and resize, click versus drag, and keyboard activation. A web-link click must not launch an editor. Outside Rex, OSC 8 and selection stay unchanged.
- In a supported Rex client, physically click a file link, verify exactly one focused right pane at the requested line, and confirm selection and web links still work. Record the tested client and version. A successful programmatic split is not evidence that a physical click works.
