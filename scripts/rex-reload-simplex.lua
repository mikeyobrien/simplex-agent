-- rex do scripts/rex-reload-simplex.lua [block=<id>] [bin=./zig-out/bin/simplex-agent]
-- Optional: mode=auto|daemon|surface|both assistant_dir=<dir> cwd=<dir> args="assistant" resume=true|false force=true|false timeout_ms=15000
-- See docs/rex-reload.md for the init.lua action and safety requirements.
local a = rex.args
local block = tostring(a.block or rex.block_id or os.getenv("REX_BLOCK") or "")
local function fail(message) error(message, 0) end
local function terminal(method, fields)
  if block == "" then fail("No target block; pass block=<id>") end
  fields = fields or {}
  fields.block_id = block
  return assert(rex.block.call("com.superlogical.terminal", method, fields))
end
local function quote(s)
  return "'" .. s:gsub("'", "'\''") .. "'"
end
local function single_line(value, name)
  if type(value) ~= "string" or value:find("%c") then fail("Invalid " .. name) end
  return value
end
local home = assert(os.getenv("HOME"), "Missing HOME")
local function expand(path)
  if path:sub(1, 2) == "~/" then return home .. path:sub(2) end
  return path
end
local function absolute(path)
  path = expand(path)
  if path:sub(1, 1) == "/" then return path end
  local pwd = assert(rex.exec{ "pwd", "-P" })
  if not pwd.ok then fail("Cannot resolve relative path: " .. path) end
  return pwd.stdout:gsub("\n$", "") .. "/" .. path
end
local installed = home .. "/.local/bin/simplex-agent"
local function executable(path) return assert(rex.exec{ "test", "-x", path }).ok end
local bin = absolute(single_line(a.bin or (executable(installed) and installed or "./zig-out/bin/simplex-agent"), "bin"))
if not executable(bin) or not assert(rex.exec{ "test", "-f", bin }).ok then
  fail("Not an executable file: " .. bin)
end
local args = single_line(a.args or "assistant", "args")
local mode = single_line(a.mode or "auto", "mode")
if mode ~= "auto" and mode ~= "daemon" and mode ~= "surface" and mode ~= "both" then
  fail("mode must be auto, daemon, surface, or both")
end
if a.resume ~= nil and type(a.resume) ~= "boolean" then fail("resume must be true or false") end
if a.force ~= nil and type(a.force) ~= "boolean" then fail("force must be true or false") end
if a.resume == true then
  local help = assert(rex.exec({ bin, "--help" }, { timeout = 2 }))
  if not help.ok or not help.stdout:find("%-%-resume%f[%W]") then
    fail("Replacement binary does not advertise --resume; nothing stopped")
  end
  args = args .. " --resume"
end
local timeout = tonumber(a.timeout_ms or 15000)
if not timeout or timeout < 100 or timeout > 60000 then fail("timeout_ms must be 100–60000") end

local function extract_assistant_dir(raw_args)
  local quoted = raw_args:match("%-%-assistant%-dir%s+'([^']+)'")
    or raw_args:match('%-%-assistant%-dir%s+"([^"]+)"')
    or raw_args:match("%-%-assistant%-dir=([^%s]+)")
    or raw_args:match("%-%-assistant%-dir%s+([^%s]+)")
  return quoted
end

local assistant_dir = a.assistant_dir and absolute(single_line(a.assistant_dir, "assistant_dir")) or nil
if not assistant_dir then
  local from_args = extract_assistant_dir(args)
  if from_args and from_args ~= "" then
    assistant_dir = absolute(single_line(from_args, "assistant_dir"))
  end
end

local function append_assistant_dir(cmd)
  if assistant_dir then
    cmd[#cmd + 1] = "--assistant-dir"
    cmd[#cmd + 1] = assistant_dir
  end
  return cmd
end

local function probe_daemon()
  local cmd = append_assistant_dir({ bin, "assistant", "status", "--json" })
  local r = assert(rex.exec(cmd, { timeout = 5 }))
  return r.ok and type(r.stdout) == "string" and r.stdout:find('"ok":true', 1, true) ~= nil
end

local function upgrade_daemon()
  local cmd = { bin, "assistant", "upgrade", "--bin", bin, "--wait-idle-ms", tostring(math.floor(timeout)), "--json" }
  if a.force == true then
    cmd[#cmd + 1] = "--force"
  end
  append_assistant_dir(cmd)
  local exec_timeout = math.ceil(timeout / 1000) + 20
  local up = assert(rex.exec(cmd, { timeout = exec_timeout }))
  if not up.ok then
    local detail = (up.stderr and up.stderr ~= "" and up.stderr) or up.stdout or "upgrade failed"
    fail("Daemon upgrade failed: " .. detail:gsub("%s+$", ""))
  end
  return up.stdout:gsub("%s+$", "")
end

local daemon_upgraded = false
local daemon_upgrade_output = nil
if mode == "daemon" or mode == "auto" or mode == "both" then
  local daemon_running = probe_daemon()
  if daemon_running or mode == "daemon" then
    daemon_upgrade_output = upgrade_daemon()
    daemon_upgraded = true
    if mode == "auto" or mode == "daemon" then
      return {
        mode = "daemon",
        upgraded = true,
        bin = bin,
        assistant_dir = assistant_dir,
        result = daemon_upgrade_output,
      }
    end
  end
end

if block == "" then fail("No target block; pass block=<id>") end

local function pid_alive(pid)
  local r = assert(rex.exec{ "ps", "-p", tostring(pid), "-o", "pid=" })
  return r.ok
end
local function has_ancestor(ancestors, target_pid)
  if type(ancestors) ~= "table" then return false end
  for _, anc in ipairs(ancestors) do
    if anc.pid == target_pid then return true end
  end
  return false
end
local function screen_tail()
  local ok, res = pcall(terminal, "format", { format = "text", trim = true, max_bytes = 65536 })
  if not ok or type(res) ~= "table" then return nil end
  local text = res.content or ""
  if res.id and res.total and res.total > #text then
    local offset = math.max(0, res.total - 8192)
    local ok_tail, tail = pcall(terminal, "blob_read", { id = res.id, offset = offset, max_bytes = 8192 })
    if ok_tail and type(tail) == "table" and type(tail.data) == "string" then
      text = tail.data
    end
  end
  local lines = {}
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do
    if line:match("%S") then lines[#lines + 1] = line end
  end
  local start = math.max(1, #lines - 9)
  local tail_lines = {}
  for i = start, #lines do tail_lines[#tail_lines + 1] = lines[i] end
  return tail_lines
end
local function composer_state()
  local lines = screen_tail()
  if not lines then return { working = false, has_quit = false } end
  local working = false
  local composer_line = nil
  for i = math.max(1, #lines - 5), #lines do
    local line = lines[i]
    local pane = line:match("│(.*)$") or line
    if pane:find("Working", 1, true) and pane:find("─", 1, true) then
      working = true
    end
    local after_prompt = pane:match("⋔(.*)$")
    if after_prompt then composer_line = after_prompt end
  end
  local has_quit = composer_line ~= nil and composer_line:match("^%s*/quit%s*$") ~= nil
  return { working = working, has_quit = has_quit }
end

local before = terminal("process")
local foreground = before.foreground or {}
local old = foreground.pid
if not old or foreground.name ~= "simplex-agent" then
  fail("Expected simplex-agent in the foreground")
end
local local_proc = assert(rex.exec{ "ps", "-p", tostring(old), "-o", "comm=" })
if not local_proc.ok or local_proc.stdout:match("([^/%s]+)%s*$") ~= "simplex-agent" then
  fail("Foreground PID is not a local simplex-agent process")
end
local shell = (before.ancestors or {})[1]
if not shell or not ({ sh=true, bash=true, zsh=true, dash=true, ksh=true, fish=true })[shell.name] then
  fail("Expected a shell directly behind simplex-agent (not an exec/direct-command pane)")
end
local cwd = a.cwd and absolute(single_line(a.cwd, "cwd")) or foreground.cwd
if not cwd or not assert(rex.exec{ "test", "-d", cwd }).ok then fail("Invalid target cwd") end
local command = "cd " .. quote(single_line(cwd, "cwd"))
  .. " && " .. quote(single_line(bin, "bin")) .. " " .. args

local quit_sent = false
local ticks_since_send = 0
local max_ticks = math.ceil(timeout / 100)

for _ = 1, max_ticks do
  local p = terminal("process")
  local pid = p.foreground and p.foreground.pid
  if pid == shell.pid then
    -- The foreground may return to the shell during terminal teardown or before precmd settles.
    if not pid_alive(old) then
      rex.sleep(0.05)
      local settle = terminal("process")
      local settle_pid = settle.foreground and settle.foreground.pid
      if settle_pid == shell.pid and not pid_alive(old) then
        terminal("write", { data = command .. "\r" })
        return {
          mode = daemon_upgraded and "both" or "surface",
          daemon_upgraded = daemon_upgraded,
          daemon_result = daemon_upgrade_output,
          block_id = block,
          old_pid = old,
          launch_sent = true,
        }
      end
    end
  elseif pid == old then
    local state = composer_state()
    if not quit_sent then
      if not state.working then
        if state.has_quit then
          terminal("write", { data = "\r" })
        else
          terminal("write", { data = "/quit\r" })
        end
        quit_sent = true
        ticks_since_send = 0
      end
    else
      ticks_since_send = ticks_since_send + 1
      -- If /quit landed while a turn was finishing, submit it once idle.
      if ticks_since_send >= 5 and not state.working and state.has_quit then
        terminal("write", { data = "\r" })
        ticks_since_send = 0
      end
    end
  elseif pid and pid ~= old then
    -- Allow transient shell prompt/precmd children after simplex-agent exits.
    if not (not pid_alive(old) and has_ancestor(p.ancestors, shell.pid)) then
      fail("Foreground job changed; nothing launched")
    end
  end
  rex.sleep(0.1)
end
fail("Timed out waiting for simplex-agent to exit and the shell to regain the terminal; nothing launched")
