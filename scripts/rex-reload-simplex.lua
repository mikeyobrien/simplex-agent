-- rex do scripts/rex-reload-simplex.lua block=<id> bin=./zig-out/bin/simplex-agent
-- Optional: cwd=<dir> args="--orchestrator" resume=true|false timeout_ms=5000
-- See docs/rex-reload.md for the init.lua action and safety requirements.
local a = rex.args
local block = tostring(a.block or rex.block_id or os.getenv("REX_BLOCK") or "")
local function fail(message) error(message, 0) end
if block == "" then fail("No target block; pass block=<id>") end
local function terminal(method, fields)
  fields = fields or {}
  fields.block_id = block
  return assert(rex.block.call("com.superlogical.terminal", method, fields))
end
local function quote(s)
  return "'" .. s:gsub("'", "'\\''") .. "'"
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
local args = single_line(a.args or "--orchestrator", "args")
if a.resume ~= nil and type(a.resume) ~= "boolean" then fail("resume must be true or false") end
if a.resume == true then
  local help = assert(rex.exec({ bin, "--help" }, { timeout = 2 }))
  if not help.ok or not help.stdout:find("%-%-resume%f[%W]") then
    fail("Replacement binary does not advertise --resume; nothing stopped")
  end
  args = args .. " --resume"
end
local timeout = tonumber(a.timeout_ms or 5000)
if not timeout or timeout < 100 or timeout > 60000 then fail("timeout_ms must be 100–60000") end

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
terminal("write", { data = "/quit\r" })
for _ = 1, math.ceil(timeout / 100) do
  local p = terminal("process")
  local pid = p.foreground and p.foreground.pid
  if pid == shell.pid then
    -- The foreground may return to the shell during terminal teardown.
    local alive = assert(rex.exec{ "ps", "-p", tostring(old), "-o", "pid=" })
    if not alive.ok and alive.code == 1 then
      terminal("write", { data = command .. "\r" })
      return { block_id = block, old_pid = old, launch_sent = true }
    end
  elseif pid and pid ~= old then
    fail("Foreground job changed; nothing launched")
  end
  rex.sleep(0.1)
end
fail("Timed out waiting for simplex-agent to exit and the shell to regain the terminal; nothing launched")
