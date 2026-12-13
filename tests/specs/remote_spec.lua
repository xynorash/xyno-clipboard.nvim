-- macOS and Windows hosts reached over SSH (or inside tmux / herdr): a yank goes to the host's own clipboard
-- AND out as OSC 52 to the terminal you sit at; a plain local session keeps Neovim's own providers.
-- The "pretend" tests run on Linux (has() stubbed, sh stubs for pbcopy / pbpaste); the "host" tests run on a
-- real macOS or Windows machine against its real clipboard.
local H = require("xynotest.helpers")

local REAL_OS = vim.fn.has("win32") == 1 and "windows" or vim.fn.has("mac") == 1 and "macos" or "linux"
local ENV = { "TMUX", "SSH_TTY", "SSH_CONNECTION", "HERDR_PANE_ID", "WAYLAND_DISPLAY", "DISPLAY", "PATH" }

local function write(path, s)
  local f = assert(io.open(path, "wb"))
  f:write(s)
  f:close()
end

local function read(path)
  local f = io.open(path, "rb")
  if not f then
    return nil
  end
  local s = f:read("*a")
  f:close()
  return s
end

local saved, real_osc52, real_has, rec, C

local function fake_osc52()
  rec = { emitted = {}, queried = 0 }
  package.loaded["vim.ui.clipboard.osc52"] = {
    copy = function(reg)
      return function(lines)
        rec.emitted[#rec.emitted + 1] = { reg = reg, lines = lines }
      end
    end,
    paste = function()
      return function()
        rec.queried = rec.queried + 1
        return { "from the terminal" }
      end
    end,
  }
end

local function session(env)
  for _, k in ipairs({ "TMUX", "SSH_TTY", "SSH_CONNECTION", "HERDR_PANE_ID" }) do
    vim.env[k] = env and env[k] or nil
  end
  vim.g.clipboard = nil
  C.setup()
  return vim.g.clipboard
end

local function reset()
  saved = { g = vim.g.clipboard }
  for _, k in ipairs(ENV) do
    saved[k] = vim.env[k]
  end
  real_osc52 = package.loaded["vim.ui.clipboard.osc52"]
  real_has = nil
  package.loaded["xyno_clipboard"] = nil
  C = require("xyno_clipboard")
  C._reset_notices()
  fake_osc52()
end

local function restore()
  rawset(vim.fn, "has", nil)
  for _, k in ipairs(ENV) do
    vim.env[k] = saved[k]
  end
  package.loaded["vim.ui.clipboard.osc52"] = real_osc52
  vim.g.clipboard = saved.g
end

--- has() answers for another OS.
local function pretend(os_name)
  local has = vim.fn.has
  rawset(vim.fn, "has", function(f)
    if f == "mac" or f == "macunix" then
      return os_name == "macos" and 1 or 0
    elseif f == "win32" or f == "win64" then
      return os_name == "windows" and 1 or 0
    elseif f == "linux" then
      return 0
    end
    return has(f)
  end)
end

describe("a macOS host (pretended on Linux)", function()
  local dir
  local function need_linux()
    if REAL_OS ~= "linux" then
      skip("pretends another OS with sh stubs: the real one is tested below")
    end
  end
  before_each(function()
    need_linux()
    reset()
    dir = H.tmpdir()
    write(dir .. "/pbcopy", ('#!/bin/sh\ncat > "%s/board"\n'):format(dir))
    write(dir .. "/pbpaste", ('#!/bin/sh\ncat "%s/board"\n'):format(dir))
    vim.fn.system({ "chmod", "+x", dir .. "/pbcopy", dir .. "/pbpaste" })
    vim.env.PATH = dir .. ":" .. saved.PATH
    pretend("macos")
  end)
  after_each(function()
    if saved then
      restore()
      saved = nil
    end
  end)

  it("a plain local session keeps Neovim's own provider", function()
    H.is_nil(session({}))
    H.eq({ active = false, skipped = "no tmux, ssh or herdr session detected" }, C.status())
  end)

  it("over SSH a yank reaches the host clipboard and, as OSC 52, your terminal", function()
    local c = H.ok(session({ SSH_CONNECTION = "10.0.0.1 1 10.0.0.2 22" }))
    H.eq({ active = true, reason = "SSH_CONNECTION" }, C.status())
    c.copy["+"]({ "héllo", "two" }, "v")
    H.ok(C.flush(3000))
    H.eq("héllo\ntwo", read(dir .. "/board"))
    H.eq({ { reg = "+", lines = { "héllo", "two" } } }, rec.emitted)
    H.eq({ "héllo", "two" }, c.paste["+"]())
    H.eq(0, rec.queried, "paste never queries the terminal: many never answer")
    H.is_nil(C.hint())
  end)

  it("a linewise yank keeps its final newline, and tmux counts as remote too", function()
    local c = H.ok(session({ TMUX = "x" }))
    c.copy["*"]({ "a", "" }, "V")
    H.ok(C.flush(3000))
    H.eq("a\n", read(dir .. "/board"))
    H.eq({ "a", "" }, c.paste["*"]())
  end)

  it("a failing host tool: paste returns the last yank, one notice, OSC 52 still sent", function()
    write(dir .. "/pbcopy", "#!/bin/sh\ncat >/dev/null\nexit 1\n")
    write(dir .. "/pbpaste", "#!/bin/sh\nexit 1\n")
    local msgs = {}
    local notify = vim.notify
    vim.notify = function(m)
      msgs[#msgs + 1] = m
    end
    local c = H.ok(session({ SSH_TTY = "/dev/ttys000" }))
    c.copy["+"]({ "kept" }, "v")
    c.copy["+"]({ "kept too" }, "v")
    H.ok(C.flush(3000))
    local got = c.paste["+"]()
    vim.wait(200, function()
      return #msgs > 0
    end)
    vim.notify = notify
    H.eq({ { "kept too" }, "v" }, got, "not what the host still holds from before")
    H.eq(2, #rec.emitted)
    H.eq(1, #msgs)
    H.match(msgs[1], "pbcopy failed", true)
    H.match(msgs[1], "went to your terminal", true)
    -- a longer line ends in "Press ENTER" in a plain Neovim and holds up the session (seen over SSH on
    -- macos-latest, where pbcopy cannot reach the pasteboard)
    H.ok(vim.api.nvim_strwidth(msgs[1]) <= vim.v.echospace, msgs[1])
  end)

  it("never replaces your own vim.g.clipboard", function()
    local mine = { name = "mine", copy = {}, paste = {} }
    vim.env.SSH_CONNECTION = "x"
    vim.g.clipboard = mine
    C.setup()
    H.eq("mine", vim.g.clipboard.name)
    H.eq(false, C.status().active)
  end)
end)

describe("a remote session on this macOS or Windows machine", function()
  local function need_host()
    if REAL_OS == "linux" then
      skip("needs a macOS or Windows host")
    end
  end

  --- What is on the host clipboard, read with the system's own tool (not through the plugin).
  local function board()
    local cmd = REAL_OS == "macos" and { "pbpaste" }
      or {
        "powershell",
        "-NoProfile",
        "-NoLogo",
        "-Command",
        "[Console]::OutputEncoding=[Text.Encoding]::UTF8; [Console]::Out.Write((Get-Clipboard -Raw))",
      }
    local r = vim.system(cmd, { env = { LC_CTYPE = "UTF-8" } }):wait(30000)
    H.eq(0, r.code, r.stderr)
    return (r.stdout:gsub("\r\n", "\n"))
  end

  before_each(function()
    need_host()
    reset()
  end)
  after_each(function()
    if saved then
      restore()
      saved = nil
    end
  end)

  it("a yank is on the host clipboard with non-ASCII text intact, and went out as OSC 52", function()
    local c = H.ok(session({ SSH_CONNECTION = "10.0.0.1 1 10.0.0.2 22" }))
    local lines = { "héllo wörld 漢字 ✓", 'quotes " & %PATH%', "last" }
    c.copy["+"](lines, "v")
    H.ok(C.flush(30000), "the host copy finished")
    H.eq(table.concat(lines, "\n"), board())
    H.eq({ { reg = "+", lines = lines } }, rec.emitted)
    H.eq(lines, c.paste["+"]())
    c.copy["+"]({ "whole line", "" }, "V")
    H.ok(C.flush(30000))
    H.eq("whole line\n", board())
    H.eq({ "whole line", "" }, c.paste["+"]())
    H.eq(0, rec.queried)
  end)

  it("a plain local session keeps Neovim's own provider", function()
    H.is_nil(session({}))
  end)
end)
