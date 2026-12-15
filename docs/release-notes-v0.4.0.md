# Simplex Agent v0.4.0 — proposed release notes

- The optional Assistant web bridge provides a desktop and mobile PWA for the same Assistant session, including uploads, Work review, scheduled wakes, and draft-conflict handling. The bridge is off by default. Prefer bearer pairing on shared hosts; opt-in Tailscale identity sign-in assumes a trusted local proxy.
- Foreground /model switching uses the model picker's provider update and preserves the session. Busy selections are refused rather than sent as chat text.
- Scheduled work has its own sidebar section. The transcript distinguishes Worked, Handoff, and Queued entries, and reconnect status describes the current tab.
- Explicit worker handbacks reach the intended recipient. Reopening a reviewed job can safely restore its managed checkout after cleanup without discarding local edits.

## Upgrading from and rolling back to v0.3.4

Daemon binary changes across this boundary are **offline only**. Live replacement is refused without stopping the current owner. Quiesce submissions, turns, workers, and scheduled dispatch; save a consistent state and configuration snapshot; then stop the current owner before starting the replacement. Verify ownership and expected Work after starting it.

Before stopping the owner for a rollback, use the [disposable snapshot validation procedure](assistant-daemon.md#upgrade-and-rollback-across-v034). Stable does not support `--web` or schema-4 journals. Schema 4 fences recurring wakes, evidence-only barriers, one-shot worker wakes explicitly routed to `main_thread`, ambient direct-user worker handbacks, non-wake interrupting packets to main, and ACP handback prompt fences. Recover older candidate journals in v0.4.0 first; Stable may silently misinterpret some of their records. Do not downgrade on incompatible or unverified state; keep the fixed daemon and the complete current state available. A pre-upgrade backup omits Work saved after the upgrade.

The read-only `assistant rollback-check` refuses known v0.3.4 blockers. A successful check still requires disposable Stable replay of both Work and the expected selected foreground fork before stopping the owner. The PWA retires older shell caches and no longer stores query-bearing navigation or asset responses. Continue to pair via `#token`, not a URL query.
