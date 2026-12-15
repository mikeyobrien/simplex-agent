# Simplex Agent v0.5.0

Answer worker questions without leaving the conversation. In the Assistant TUI, press **Alt+A**, pick a numbered choice, and press **Enter** to send. **N** adds a note and **Esc** returns to your chat draft. The web app also keeps questions inline and restores your reading position after reconnecting.

## Other highlights

- Search earlier sessions from the shell with `simplex-agent recall "query"`. Use `--assistant` or `--all` to change the search scope, or inspect a specific event or turn.
- Choose a model per Assistant trigger. For managed worktrees, use `--expect push` or `--expect pr` to require delivery verification. If the daemon cannot verify delivery, the job stays visible as `delivery_blocked`.
- Retry keyed triggers and foreground submissions across daemon restarts without duplicating work. Control subscribers also receive conflict details when a draft has changed.
- Use [optional Claude Agent SDK and Codex ACP adapters](https://github.com/mikeyobrien/simplex-agent/blob/v0.5.0/docs/optional-acp.md) in standalone chat or for read-only Assistant workers. Install and configure the adapters separately.
- Provider idle timeouts get one retry per model turn. Configure the timeout with `SIMPLEX_PROVIDER_IDLE_TIMEOUT_MS`.

## Upgrading an Assistant daemon

Let active work finish, pause submissions and scheduled dispatch, and take a consistent backup of the Assistant state and configuration. Stop the old daemon before starting v0.5.0. Verify the expected jobs after restart.

**Rollback warning** — Jobs with delivery requirements write schema 5 records. v0.4.0 cannot read those journals. Keep your pre-upgrade backup and preserve newer work separately if you need to roll back.

[Full changelog](https://github.com/mikeyobrien/simplex-agent/compare/v0.4.0...v0.5.0)
