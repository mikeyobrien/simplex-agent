# Web PWA Bridge, Auth & Live WebSocket

The Assistant Web PWA serves an authenticated loopback browser UI and HTTP/WebSocket bridge over the daemon's `SurfaceHub`, exchanging a bearer token for an `HttpOnly` session cookie and enforcing CSWSH origin parity.

## Sub-features

- `web-url-discovery` prints the loopback pairing URL (`#token=...`) via `simplex-agent assistant web-url --json`.
- `web-shell` serves the PWA HTML shell (`GET /`) with the sign-in gate, left rail, conversation stream, Work dashboard, and composer markup.
- `web-auth-security` rejects unauthenticated requests (`401`), rejects query-string tokens (`?token=...` -> `401`), exchanges valid tokens at `POST /api/auth` for an `HttpOnly; SameSite=Strict` `simplex_session` cookie, and rejects cross-origin cookie POST/WS requests (`403`).
- `web-api-and-ws` serves `/api/snapshot` and `/api/models`, upgrades `/ws` with a valid session cookie, delivers the initial `snapshot` frame, and broadcasts live `draft_update` / `submit` events.
- `web-browser-boot-and-auth` drives the live PWA in headless Chrome/Chromium over CDP, verifying zero console/page/network errors on boot, unauthenticated `#authGate` enforcement, `/#token=...` hash scrubbing, `HttpOnly; SameSite=Strict` cookie issuance, and session persistence across reload.
- `web-browser-interactive-and-sync` submits prompts via `#composerInput`, proves live WebSocket-to-DOM updates, `.tool-step-group` auto-folding and `.tool-card` toggling, mid-turn cancel via `#stopBtn`, Work dashboard `needs_you` quick-choice approval, and bidirectional `control.sock` <-> browser draft and turn sync.
- `web-browser-pwa-and-viewports` verifies `/manifest.webmanifest` schema and decoded PNG/SVG icons, `/sw.js` activation and shell cache (with zero `/api/*` caching), offline reload recovery, `#reconnectBanner` + `#failedQueueDock` retry delivery, and desktop (`1440x900`) + mobile (`390x844`) layout/drawer sanity with PNG screenshots.
- `web-client-unit-suite` verifies PWA frontend state transitions (`app.test.mjs`) under Node's test runner.

## How to get to it (user POV)

- Run `simplex-agent assistant daemon --web [--web-bind 127.0.0.1] [--web-port <port>]` (or `simplex-agent assistant --web`).
- Run `simplex-agent assistant web-url [--assistant-dir <dir>] [--json]` to retrieve the pairing URL.
- Open `http://127.0.0.1:<port>/#token=<token>` in a browser (or sign in via `#authTokenInput` / `Sign in` button in `#authGate`), navigate between `#navAssistant` (`Assistant`) and `#navWork` (`Work`), and message via `#composerInput` / `#sendBtn`.

## Driving it with control-simplex

Preconditions:

- An isolated run `<id>` is live (`$CTRL doctor --run-id <id>` returns `"ok": true`).
- The daemon is listening on `127.0.0.1:<web_port>` with an auto-generated `0600` token at `/tmp/simplex-verify-<id>/assistant/web.token`.

- **Discover pairing URL.** Run `$CTRL cli --run-id <id> --evidence web-url -- assistant web-url --assistant-dir /tmp/simplex-verify-<id>/assistant --json`. Exit code is `0` and JSON includes `"ok": true`, `"web_url"` starting with `http://127.0.0.1:`, and `"pairing_url"` ending with `#token=...`.
- **Fetch PWA HTML shell.** Run `$CTRL web get / --run-id <id> --auth none --evidence web-index`. HTTP status is `200`, `content_type` is HTML, and body contains `<title>Simplex</title>`, `id="authGate"`, `id="workDashboard"`, and `id="composerInput"`.
- **Verify auth rejection (unauthenticated & query-string token).** Run `$CTRL web get /api/snapshot --run-id <id> --auth none --evidence web-unauth` and `$CTRL web get /api/snapshot --run-id <id> --auth query --evidence web-query-token`. Both return HTTP `401`.
- **Verify cookie auth & CSWSH cross-origin protection.** Run `$CTRL web get /api/snapshot --run-id <id> --auth cookie --evidence web-cookie-snapshot` (status `200`, `set_cookie` contains `simplex_session=` with `HttpOnly; SameSite=Strict`, JSON contains `daemon.pid` and `model`). Then test cross-origin cookie POST: `$CTRL web post /api/submit --run-id <id> --auth cookie --origin https://evil.example --body '{"text":"blocked"}' --evidence web-cswsh-post`. Status is `403`.
- **Verify `/api/models` and live `/ws` WebSocket sync.** Run `$CTRL web get /api/models --run-id <id> --auth bearer --evidence web-models` (status `200`). Then open a cookie-authenticated WebSocket, read the initial `snapshot`, and send a `draft_update`: `$CTRL web ws-smoke /ws --run-id <id> --auth cookie --evidence web-ws-live --send '{"op":"draft_update","text":"Draft via PWA WS","cursor":16,"client_id":"verify-ws"}'`. Output shows `"upgraded": true`, first frame `type == "snapshot"`, and a subsequent `draft_update` frame echoing `"Draft via PWA WS"`.
- **Run full headless-browser PWA verification (all 6 suites + screenshots).** Run `$CTRL web-browser --run-id <id> --evidence web-pwa-browser` (requires local Chrome/Chromium and Node >= 22; pass `--suite auth,boot,interactive,sync,viewports,pwa` or a subset to scope the run, and `--browser <path>` or `SIMPLEX_VERIFY_BROWSER` to override binary discovery). Exit code is `0`, JSON reports `"ok": true, "passed": 6, "failed": 0` covering:
  - `auth`: unauthenticated `/` shows `#authGate` (`401` on `/api/auth/check`), `/#token=...` scrubs URL hash, sets `HttpOnly; SameSite=Strict` `simplex_session`, hides `#authGate`, and survives reload.
  - `boot`: authenticated load reaches `Connected` with zero uncaught page errors, zero console/log errors, and zero failed/4xx+ network responses.
  - `interactive`: 3 consecutive `codemode` tool calls + streamed reply auto-fold into `.tool-step-group` and expand/toggle `.tool-card`; slow turn with live reasoning cancels cleanly via `#stopBtn` (`[cancelled]`); `delegate.start` -> `delegate.question` (`needs_you`) renders in `#navWork` Work dashboard and resolves to `ready` via a choice followed by `Send answer`.
  - `sync`: bidirectional `draft_update` sync between `control.sock` and `#composerInput`, plus `control.sock` `submit` streaming live into `#streamInner` without reload.
  - `viewports`: desktop (`1440x900`) and mobile (`390x844`) render with zero horizontal overflow (`scrollWidth <= innerWidth`), mobile drawer opens/closes via `#railToggleBtn` / `#railBackdrop`, and PNG screenshots are saved under `/tmp/simplex-verify-evidence-<id>/screenshots/`.
  - `pwa`: `/manifest.webmanifest` schema + decoded PNG/SVG icons, `/sw.js` `activated` in loopback secure context with `simplex-shell-*` cache and zero `/api/*` entries, offline shell fetch & reload recovery, and `#reconnectBanner` + `#failedQueueDock` `Retry` delivery.
- **Run PWA client tests.** Run `node --test src/assistant/web_assets/app.test.mjs`. All tests pass (`fail 0`).

## Gotchas

- Never pass `?token=...` expecting auth to succeed: query-string tokens are intentionally rejected with `401` so secrets never enter HTTP logs.
- Repeated failed `POST /api/auth` attempts trigger per-IP rate limiting (`429 Too Many Requests`). Only test invalid-token failures sparingly on a single daemon instance.
- Cookie-authenticated `POST` and `/ws` upgrades enforce `Origin` == `Host`. When driving from `control-simplex web` with `--auth cookie`, omit `--origin` (defaults to matching loopback URL) unless intentionally proving `403` CSWSH rejection.
- `control-simplex web-browser` requires a local Chromium/Chrome binary (auto-discovered via `--browser`, `SIMPLEX_VERIFY_BROWSER`, `CHROME_BIN`, standard macOS `/Applications` paths, `PATH`, or `ms-playwright` cache) and Node.js >= 22; if none is installed, it exits `2` with actionable install instructions while `control-simplex web` remains usable for protocol-only checks.
- Each `web-browser` invocation launches Chrome with a fresh ephemeral `--user-data-dir` and tears down only its own browser PID, leaving the user's Chrome profile untouched. Because `interactive`, `sync`, and `pwa` queue scripted steps on the local fake provider, run `web-browser` on a run launched without `--live-provider`.
