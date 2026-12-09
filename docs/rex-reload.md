# Reload Simplex in a Rex pane

Build or install the replacement first (`zig build` for the worktree binary).
Run [scripts/rex-reload-simplex.lua](../scripts/rex-reload-simplex.lua) from the checkout, targeting a **local, shell-backed** Rex block with
Simplex running in the foreground. Leave Simplex idle at an **empty composer**
with no overlay open, and do not type into the pane during the reload. See also [Rex Integration](rex-integration.md).

```sh
rex do scripts/rex-reload-simplex.lua block=<id> bin=./zig-out/bin/simplex-agent
```

- `block=<id>`: defaults to the Rex CLI's current block (`REX_BLOCK` when set
  and live, otherwise the focused block). When testing, pass an explicit ID
  for a disposable pane, never your foreground chat.
- `bin=<path>`: defaults to `~/.local/bin/simplex-agent` if executable, otherwise
  `./zig-out/bin/simplex-agent`. Relative path overrides resolve from the
  directory where you run `rex do`.
- `cwd=<dir>`: defaults to the running agent's cwd as reported by Rex.
- `args="..."`: defaults to `assistant`. Rex's process API doesn't expose
  the complete argv. Supply the original flags here if they differ, especially
  `--assistant-dir` if you use a non-default scheduler/journal directory.
  Values are trusted shell text; quote paths with spaces inside the value, e.g.
  `"args=assistant --assistant-dir '/path with spaces/assistant'"`.
  If you used one-shot environment assignments, export them in the shell
  before launching the agent you intend to reload.
- `resume=true|false`: omitted or `false` leaves normal startup alone. This
  checkout doesn't implement `--resume`; requesting `true` stops nothing unless
  the replacement advertises the flag. Simplex's normal journal/fork behavior
  still applies; reloading does not restore the old in-memory composer.
- `timeout_ms=<n>`: defaults to 15000 (100–60000). The script waits for any
  in-flight turn to settle, sends `/quit` (resubmitting Enter if `/quit` was
  left in the composer while busy), tolerates transient shell `precmd` hooks
  after exit, and polls for the old PID to disappear and the same shell to
  regain the foreground.
  On a timeout it does not force-kill or launch a second agent. There is no
  SIGTERM fallback: the normal quit path runs Simplex's shutdown/lock cleanup.

The command is entered into the existing shell after shutdown. Rex does not
replace the block, move focus, or clear scrollback. The result reports
`old_pid` and `launch_sent`; use `rex capture -b <id>` to check the replacement
actually started (e.g. after changing flags or environment).

Daemon replacement is offline-only; see [Assistant daemon upgrade and rollback](assistant-daemon.md#upgrade-and-rollback-across-v034). Use `mode=surface` to reload only the attached pane.

## Reload resilience

`scripts/rex-reload-simplex.lua` guards against race conditions during in-place reloads:

- **Active-turn settlement:** inspects the pane for a running turn (`Working` indicator) and waits for it to become idle before sending `/quit`.
- **Buffered `/quit` retry:** if `/quit` lands in the composer while a turn is still winding down, retries `Enter` once the turn settles instead of sending duplicate commands.
- **Transient shell `precmd` tolerance:** waits for the old `simplex-agent` PID to exit and tolerates short-lived shell prompt/`precmd` child processes while the shell regains the foreground.
- **Clean shutdown only:** never falls back to `SIGTERM` or launches a second instance on timeout, preserving Simplex's journal flush and scheduler lock cleanup.

## Optional `init.lua` action

Add these three lines to `~/.config/rex/init.lua`, replacing the absolute path
with your checkout. The wrapper runs a standalone script because `rex.sleep`
is available in `rex do` scripts, not config actions. It uses the action's
block, not the child CLI's inherited block.

```lua
rex.action{ name = "reload_simplex", title = "Reload Simplex", run = function(ctx)
  local r = assert(rex.exec({ "rex", "do", "/absolute/path/scripts/rex-reload-simplex.lua", "--session", assert(ctx.session_id), "block=" .. assert(ctx.block_id) }, { cwd = "/absolute/path" })); assert(r.ok, r.stderr); return r.stdout
end }
```

Then run `rex do reload_simplex` or add a binding, e.g.
`rex.bind("shift+cmd+r", "reload_simplex")`, if the chord is free. The action
uses the script's defaults; use the direct invocation to override options.
