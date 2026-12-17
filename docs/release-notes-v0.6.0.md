# Simplex Agent v0.6.0

Work across code, live previews, and a full shell from one calm workspace. Simplex v0.6.0 unifies the Assistant web app around a three-zone ADE shell with a composable Right-Dock (**Files**, **Diffs**, **Ghostty Terminal**, **Side** `/btw`, **Browser**, **Split**, and **Prototypes**), a native Zig PTY bridge running Ghostty VT WebAssembly directly in the browser, canonical URL deep-links, and a native Codex App-Server backend.

## Highlights

- **Ghostty VT WASM Terminal & Native Zig PTY Bridge** — Open a live interactive shell inside the Right-Dock (**Ctrl+`**) or side-by-side with the Live Browser in **Split** mode. Powered by embedded Ghostty VT WebAssembly (`/terminal/ghostty-vt.wasm`) over a binary PTY WebSocket (`/ws/terminal`) with multi-session management, human/agent control takeover, automatic local-port detection pills, clickable OSC-8 and `file:line` references, one-click Send-to-Chat (**Cmd/Ctrl+Shift+L**), and a mobile touch accessory keybar.
- **Three-Zone ADE Web App & Contextual Right-Dock** — Navigate work through the rebuilt Brief-Rail sidebar, keep ephemeral RAM-only `/btw` side chats separate from the main transcript, inspect workspace files and diffs in-place, drive interactive Live Browser sessions, and preview local prototypes with zero viewport overflow across desktop, foldable, and mobile screens.
- **Canonical URL Router & SPA Deep-Link Fallback** — Share and reload direct links to Work views (`/work`, `/work/recent`, `/spaces/<slug>`), delegations using collision-free idiomatic slugs (`/work/<title-slug>--<id>`), and Review Sheet tabs (`/work/<title-slug>--<id>/review/<tab>`). The Zig web server serves the SPA shell for safe HTML routes while preserving strict 404s for `/api`, `/ws`, `/prototypes`, and missing asset paths, with service worker cache precaching updated to `v11`.
- **Native Codex App-Server Backend & Security Guardrails** — Run Codex natively through the App-Server JSON-RPC client with Simplex MCP `recall` and `codemode` integration, alongside worker security guards and destructive-command hooks.
- **Hardened Software Factory Gate & Biome Frontend Toolchain** — Enforces static/asset/scrollbar audits, independent XSS/CSP security invariants, Zig lint/build/test gates, real headless Chromium E2E + axe accessibility checks, and Biome 2.6.11 frontend formatting and linting in CI.

## Upgrading an Assistant daemon

Let active work finish, pause submissions and scheduled dispatch, and take a consistent backup of the Assistant state and configuration. Stop the old daemon before starting v0.6.0. Verify the expected jobs, web shell reload, and terminal/browser panels after restart.

[Full changelog](https://github.com/mikeyobrien/simplex-agent/compare/v0.5.0...v0.6.0)
