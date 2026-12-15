-- Clipboard for sessions whose yanks may need to reach another machine:
-- every copy is emitted as OSC 52 (inside tmux this becomes a tmux buffer,
-- rebroadcast to every attached client, local or SSH), and also goes to the
-- clipboard of the machine Neovim runs on (wl-copy on Linux Wayland, pbcopy on
-- macOS, win32yank or clip.exe on Windows). Paste reads that host clipboard;
-- on Linux without a display it is an OSC 52 query that tmux (or the terminal)
-- answers, on macOS and Windows it never is (the last yank instead).
local M = {}

local state = { active = false, reason = nil, skipped = nil }
local ext = {} -- internals beside the public state(): fallback, has_wayland, tmux, skipped_copy
local NAME = "XynoClipboard"

local INSTALL_HINT = "install wl-clipboard (Wayland) or xclip/xsel (X11), e.g. `pacman -S wl-clipboard`"

-- one-shot notices: each message key is shown at most once per session
local notified = {}
local function notify_once(key, msg, level)
  if notified[key] then
    return
  end
  notified[key] = true
  -- one line: a multi-line message in a UI-less nvim ends in a "Press ENTER" prompt that swallows the next
  -- command (it hung xynovim's headless local-history spec until the notice was joined)
  vim.notify("xyno-clipboard: " .. msg:gsub("%s*\n%s*", " "), level or vim.log.levels.WARN)
  if #vim.api.nvim_list_uis() == 0 then
    -- no UI to show it: the line would stay on the command line and the next message would end in
    -- "Press ENTER" (it hung xynovim's headless local-history spec). It stays in :messages.
    pcall(vim.cmd, "echo ''")
  end
end

--- True when a native provider Neovim itself would pick is usable. Probed by
--- hand (not provider#clipboard#Executable) so it cannot be fooled by a
--- provider cached earlier or by our own vim.g.clipboard.
local function native_tool()
  local function exe(n)
    return vim.fn.executable(n) == 1
  end
  if exe("wl-copy") and exe("wl-paste") and vim.env.WAYLAND_DISPLAY ~= nil then
    return "wl-clipboard"
  end
  if exe("xclip") and vim.env.DISPLAY ~= nil then
    return "xclip"
  end
  if exe("xsel") and vim.env.DISPLAY ~= nil then
    return "xsel"
  end
  if exe("win32yank.exe") or exe("lemonade") or exe("doitclient") or exe("termux-clipboard-get") then
    return "other"
  end
end

-- Neovim loads the clipboard provider lazily and then caches it; when setup()
-- runs after the first clipboard use (or twice) the new vim.g.clipboard would
-- be ignored without this.
local function reload_provider()
  if vim.g.loaded_clipboard_provider ~= nil then
    vim.g.loaded_clipboard_provider = nil
    pcall(vim.cmd, "runtime autoload/provider/clipboard.vim")
  end
end

M.defaults = {
  commands = true, -- register :XynoClipboardStatus
  osc52 = true, -- emit OSC 52 on copy (also switchable at runtime with vim.g.xyno_clipboard_osc52 = false)
  -- Inside tmux: "auto" picks how the sequence travels from what tmux allows (set-clipboard on: raw
  -- OSC 52, which tmux turns into a paste buffer and forwards; else allow-passthrough on: wrapped in a
  -- tmux DCS passthrough, straight to the terminal, no tmux buffer; else raw, which tmux DROPS, and the
  -- statusline/health say so). "raw" and "passthrough" force one.
  tmux = "auto",
  -- A copy whose base64 payload is longer than this many characters is not sent as OSC 52 (many terminals
  -- and multiplexers drop an over-long sequence silently): on_exceed = "skip" says so once and leaves it
  -- to the Wayland clipboard; "send" sends it anyway. 0 = no limit.
  max_bytes = 1000000,
  on_exceed = "skip",
  -- The tmux passthrough is written in pieces of this many characters, each its own DCS wrapper (tmux
  -- forwards them in order, the terminal sees one OSC 52); raw OSC 52 is written by Neovim in one piece.
  chunk_bytes = 4096,
  -- one-line hint in the statusline component when a tool is missing (see M.statusline)
  hint = true,
}

local TMUX_MODES = { "auto", "raw", "passthrough" }

local function validate(opts)
  local clean, problems = {}, {}
  if type(opts) ~= "table" then
    return clean, opts == nil and {} or { "setup() takes a table" }
  end
  for k, v in pairs(opts) do
    local d = M.defaults[k]
    if d == nil then
      problems[#problems + 1] = "unknown option " .. tostring(k)
    elseif type(v) ~= type(d) then
      problems[#problems + 1] = ("%s: expected %s, got %s"):format(k, type(d), type(v))
    elseif (k == "max_bytes" and (v < 0 or v ~= v)) or (k == "chunk_bytes" and (v < 64 or v > 1000000)) then
      problems[#problems + 1] = k == "max_bytes" and "max_bytes: must be >= 0"
        or "chunk_bytes: must be between 64 and 1000000"
    elseif k == "tmux" and not vim.tbl_contains(TMUX_MODES, v) then
      problems[#problems + 1] = 'tmux: must be "auto", "raw" or "passthrough"'
    elseif k == "on_exceed" and v ~= "skip" and v ~= "send" then
      problems[#problems + 1] = 'on_exceed: must be "skip" or "send"'
    else
      clean[k] = v
    end
  end
  return clean, problems
end

local config = vim.deepcopy(M.defaults)

-- ---------------------------------------------------------------- tmux facts

--- Parse `set-clipboard`, `allow-passthrough`, version and the attached client's terminal features.
local function tmux_facts(out)
  local f = {}
  f.version = out.version
  f.set_clipboard = out.set_clipboard
  f.allow_passthrough = out.allow_passthrough
  f.features = out.features
  return f
end

-- The questions asked of tmux, shared by the blocking query (:checkhealth) and the async refresh (setup,
-- FocusGained, the "dropped" re-check) so the two can not drift apart.
local TMUX_QUERIES = {
  { "version", { "-V" } },
  { "set_clipboard", { "show-options", "-gv", "set-clipboard" } },
  { "allow_passthrough", { "show-options", "-gv", "allow-passthrough" } }, -- tmux >= 3.3
  { "features", { "display-message", "-p", "#{client_termfeatures}" } }, -- empty without an attached client
}

local function tmux_cmd(args, timeout)
  local ok, o = pcall(function()
    return vim.system(vim.list_extend({ "tmux" }, args), { text = true }):wait(timeout or 1500)
  end)
  if ok and o and o.code == 0 then
    return vim.trim(o.stdout or "")
  end
end

--- Ask the running tmux (nvim's own server, through $TMUX). Blocking: only :checkhealth calls it; copies and
--- setup() use refresh_tmux(), which never waits.
--- @return table { version?, set_clipboard?, allow_passthrough?, features? }
function M.query_tmux()
  local out = {}
  for _, q in ipairs(TMUX_QUERIES) do
    out[q[1]] = tmux_cmd(q[2])
  end
  return tmux_facts(out)
end

--- How a copy travels inside tmux: "raw", "passthrough" or "dropped" (raw, but tmux ignores it).
local function tmux_route()
  if vim.env.TMUX == nil then
    return "raw"
  end
  if config.tmux == "raw" then
    return "raw"
  elseif config.tmux == "passthrough" then
    return "passthrough"
  end
  local t = ext.tmux
  if not t or t.set_clipboard == nil then
    return "raw" -- not known yet, or tmux did not answer: what nvim always did
  end
  if t.set_clipboard == "on" then
    return "raw"
  elseif t.allow_passthrough == "on" or t.allow_passthrough == "all" then
    return "passthrough"
  end
  return "dropped"
end

--- Re-ask tmux without blocking; the answer lands in ext.tmux later (the route of the NEXT copy changes).
local function refresh_tmux()
  if vim.env.TMUX == nil or vim.fn.executable("tmux") ~= 1 then
    ext.tmux = nil
    return
  end
  if ext.tmux_refreshing then
    return -- one refresh at a time per session: a burst of yanks or focus events must not stack tmux calls
  end
  ext.tmux_refreshing = true
  local acc, mine = {}, ext -- ext is replaced by setup(): a late answer belongs to the old session
  local function step(i)
    local q = TMUX_QUERIES[i]
    if not q then
      vim.schedule(function()
        mine.tmux_refreshing = false
        if ext == mine then
          ext.tmux = tmux_facts(acc)
        end
      end)
      return
    end
    local ok = pcall(vim.system, vim.list_extend({ "tmux" }, q[2]), { text = true, timeout = 1500 }, function(o)
      acc[q[1]] = o.code == 0 and vim.trim(o.stdout or "") or nil
      step(i + 1)
    end)
    if not ok then
      step(i + 1)
    end
  end
  step(1)
end

--- Split `seq` into pieces whose ESC-doubled size is at most `n` bytes. The doubling is done per piece, so
--- an ESC ESC pair is never cut in two (a lone ESC inside a DCS ends the passthrough in tmux).
local function passthrough_pieces(seq, n)
  local pieces, i, len = {}, 1, #seq
  while i <= len do
    local size, j = 0, i
    while j <= len do
      local w = seq:byte(j) == 27 and 2 or 1
      if size + w > n then
        break
      end
      size, j = size + w, j + 1
    end
    pieces[#pieces + 1] = seq:sub(i, j - 1):gsub("\27", "\27\27")
    i = j
  end
  return pieces
end

--- Write `text` as OSC 52 through a tmux DCS passthrough, in pieces of config.chunk_bytes.
local function emit_passthrough(register, text)
  local seq = ("\27]52;%s;%s\27\\"):format(register == "+" and "c" or "p", vim.base64.encode(text))
  for _, piece in ipairs(passthrough_pieces(seq, math.max(64, config.chunk_bytes))) do
    vim.api.nvim_ui_send("\27Ptmux;" .. piece .. "\27\\")
  end
end

-- ---------------------------------------------------------------- the host copy tool (asynchronous, ordered)

-- A copy used to run `wl-copy` with vim.fn.system(): every yank blocked until wl-copy exited AND its stdout
-- pipe closed, and wl-copy forks a daemon that keeps serving the selection. A stuck compositor froze the
-- editor. Now each copy is a queued job run one at a time (so two quick yanks arrive in order), with the
-- text written to stdin, a timeout that kills a hung wl-copy, and one notice per kind of failure.
local WL_TIMEOUT_MS = 3000
local WL_QUEUE_MAX = 64
local wlq = { items = {}, busy = false }

local function wl_run_next()
  if wlq.busy then
    return
  end
  local job = table.remove(wlq.items, 1)
  if not job then
    return
  end
  wlq.busy = true
  local uv = vim.uv
  local stdin, stderr = uv.new_pipe(false), uv.new_pipe(false)
  local errbuf, finished, handle, timer = {}, false, nil, uv.new_timer()
  local timed_out = false

  local function finish(code, signal, spawn_err)
    if finished then
      return
    end
    finished = true
    timer:stop()
    for _, h in ipairs({ timer, stdin, stderr }) do
      if not h:is_closing() then
        h:close()
      end
    end
    if handle and not handle:is_closing() then
      handle:close()
    end
    local err = vim.trim(table.concat(errbuf))
    vim.schedule(function()
      wlq.busy = false
      local lost = "\nThe yank was not copied to the " .. job.where .. " clipboard."
      if job.brief and (spawn_err or timed_out or code ~= 0) then
        local why = spawn_err and "did not start" or timed_out and "timed out" or "failed"
        local msg = ("%s %s; %s"):format(job.tool, why, job.brief)
        -- never longer than the command line can show without a "Press ENTER" prompt
        notify_once(job.tool, vim.fn.strcharpart(msg, 0, vim.v.echospace - #"xyno-clipboard: "))
      elseif spawn_err then
        notify_once(job.tool, ("%s could not start: %s%s"):format(job.tool, spawn_err, lost))
      elseif timed_out then
        notify_once(job.tool, ("%s did not finish within %d ms and was killed.%s"):format(job.tool, job.timeout, lost))
      elseif code ~= 0 then
        notify_once(job.tool, ("%s failed (exit %d): %s%s"):format(job.tool, code, err, lost))
      end
      if job.done then
        job.done(not (spawn_err or timed_out or code ~= 0))
      end
      wl_run_next()
    end)
  end

  local spawn_err
  handle, spawn_err = uv.spawn(job.cmd[1], {
    args = vim.list_slice(job.cmd, 2),
    stdio = { stdin, nil, stderr },
    detached = job.detached, -- wl-copy's selection daemon must outlive nvim and never share its process group
    hide = true, -- Windows: no console window
  }, function(code, signal)
    finish(code, signal)
  end)
  if not handle then
    finish(-1, 0, spawn_err or "spawn failed")
    return
  end
  stderr:read_start(function(_, data)
    if data then
      errbuf[#errbuf + 1] = data
    end
  end)
  -- the exit callback fires when the process exits, NOT when the daemon it forked closes our pipes
  timer:start(job.timeout, 0, function()
    if not finished then
      timed_out = true
      pcall(handle.kill, handle, "sigkill")
    end
  end)
  stdin:write(job.input, function()
    if not stdin:is_closing() then
      stdin:shutdown(function()
        if not stdin:is_closing() then
          stdin:close()
        end
      end)
    end
  end)
end

--- @param job { cmd: string[], input: string, tool: string, where: string, timeout?: integer, detached?: boolean,
---   done?: fun(ok: boolean) }
local function enqueue(job)
  if #wlq.items >= WL_QUEUE_MAX then
    table.remove(wlq.items, 1) -- a wedged clipboard must not grow memory without bound: drop the oldest
  end
  job.timeout = job.timeout or WL_TIMEOUT_MS
  wlq.items[#wlq.items + 1] = job
  wl_run_next()
end

-- ---------------------------------------------------------------- macOS / Windows host clipboard

--- "linux", "macos", "windows" or "other".
local function platform()
  if vim.fn.has("win32") == 1 then
    return "windows"
  elseif vim.fn.has("mac") == 1 then
    return "macos"
  end
  return vim.fn.has("linux") == 1 and "linux" or "other"
end

local POWERSHELL = { "powershell", "-NoProfile", "-NoLogo", "-NonInteractive", "-Command" }

--- The clipboard of a macOS or Windows host: how to write `lines` to it and how to read it back.
--- @return { tool: string, where: string, copy: (fun(lines: string[]): table), paste: string[] }?
local function host_tool(os_name)
  local function exe(n)
    return vim.fn.executable(n) == 1
  end
  if os_name == "macos" then
    if not (exe("pbcopy") and exe("pbpaste")) then
      return nil
    end
    -- (the same environment Neovim's own provider gives them: UTF-8 whatever the session's locale says)
    local env = { "env", "-u", "LC_ALL", "LC_CTYPE=UTF-8" }
    return {
      tool = "pbcopy",
      where = "macOS",
      copy = function(lines)
        return { cmd = vim.list_extend(vim.list_slice(env), { "pbcopy" }), input = table.concat(lines, "\n") }
      end,
      paste = vim.list_extend(vim.list_slice(env), { "pbpaste" }),
    }
  end
  if exe("win32yank.exe") then
    return {
      tool = "win32yank",
      where = "Windows",
      copy = function(lines)
        return { cmd = { "win32yank.exe", "-i", "--crlf" }, input = table.concat(lines, "\n") }
      end,
      paste = { "win32yank.exe", "-o", "--lf" },
    }
  end
  if exe("clip") and exe("powershell") then
    local paste = vim.list_slice(POWERSHELL)
    paste[#paste + 1] = "[Console]::OutputEncoding=[Text.Encoding]::UTF8; [Console]::Out.Write((Get-Clipboard -Raw))"
    return {
      tool = "clip.exe",
      where = "Windows",
      copy = function(lines)
        -- clip.exe reads the console code page unless the input says it is UTF-16 (the byte-order mark)
        local text = table.concat(lines, "\r\n")
        return { cmd = { "clip" }, input = "\255\254" .. vim.iconv(text, "utf-8", "utf-16le") }
      end,
      paste = paste,
    }
  end
end

--- Wait (at most `timeout` ms, default 1500) until every queued wl-copy has finished. Paste calls it so
--- `"+y` then `"+p` sees the yank; VimLeavePre calls it so a yank right before :q is not lost.
--- @return boolean idle
function M.flush(timeout)
  return vim.wait(timeout or 1500, function()
    return not wlq.busy and #wlq.items == 0
  end, 2)
end

--- True while a wl-copy is queued or running.
function M.copy_pending()
  return wlq.busy or #wlq.items > 0
end

local function status_lines()
  if state.active then
    local lines = { "xyno-clipboard: active (" .. state.reason .. "), vim.g.clipboard = " .. vim.g.clipboard.name }
    local h = M.hint()
    if h then
      lines[#lines + 1] = "xyno-clipboard: " .. h.text .. " - " .. h.fix
    end
    return lines
  end
  return { "xyno-clipboard: inactive (" .. (state.skipped or "setup() has not run") .. ")" }
end

--- The current state: { active = bool, reason = string|nil, skipped = string|nil }.
function M.status()
  return vim.deepcopy(state)
end

function M.setup(opts)
  local clean, problems = validate(opts)
  if #problems > 0 then
    vim.notify("xyno-clipboard: ignored invalid options: " .. table.concat(problems, "; "), vim.log.levels.WARN)
  end
  opts = vim.tbl_deep_extend("force", M.defaults, clean)
  config = opts
  state = { active = false }
  ext = {}
  M._define_highlights()
  local group = vim.api.nvim_create_augroup("xyno_clipboard", { clear = true })
  vim.api.nvim_create_autocmd("ColorScheme", { group = group, callback = M._define_highlights })

  -- setup() twice must not mistake the provider it installed itself for a user's own
  local own = type(vim.g.clipboard) == "table" and vim.g.clipboard.name == NAME
  if own then
    vim.g.clipboard = nil
  end

  if opts.commands then
    vim.api.nvim_create_user_command("XynoClipboardStatus", function()
      vim.notify(table.concat(status_lines(), "\n"))
    end, { desc = "Show whether xyno-clipboard installed its provider" })
  end

  local os_name = platform()
  if os_name == "other" then
    state.skipped = "not Linux, macOS or Windows"
    return
  end
  -- macOS and Windows: only a session that may be watched from another machine needs more than Neovim's own
  -- providers (pbcopy, win32yank, clip.exe), and a provider the user set stays
  if os_name ~= "linux" and vim.g.clipboard ~= nil then
    state.skipped = "vim.g.clipboard is set by the user"
    return
  end

  -- (the herdr ancestor walk reads /proc: Linux only; elsewhere the variables decide)
  local reason = require("xyno_clipboard.detect").reason(os_name == "linux")
  local fallback = false
  if not reason and os_name ~= "linux" then
    state.skipped = "no tmux, ssh or herdr session detected"
    return
  end
  if not reason then
    -- A plain local session normally has Neovim's own providers. When none of them can
    -- work (no wl-clipboard, xclip or xsel) every yank used to vanish silently: copy via
    -- OSC 52 instead and say once what is missing.
    if vim.g.clipboard ~= nil then
      state.skipped = "vim.g.clipboard is set by the user"
      return
    end
    if native_tool() then
      state.skipped = "no tmux, ssh or herdr session detected"
      return
    end
    reason, fallback = "no clipboard tool", true
  end

  local osc52 = require("vim.ui.clipboard.osc52")
  local host = os_name ~= "linux" and host_tool(os_name) or nil
  local has_wayland = os_name == "linux"
    and vim.env.WAYLAND_DISPLAY ~= nil
    and vim.fn.executable("wl-copy") == 1
    and vim.fn.executable("wl-paste") == 1

  -- OSC 52 paste is a terminal query many terminals never answer, which freezes Neovim:
  -- with no native tool the fallback pastes what this session copied last.
  local last = { ["+"] = { { "" }, "v" }, ["*"] = { { "" }, "v" } }

  local function copy(register)
    local emit = osc52.copy(register)

    return function(lines, regtype)
      if fallback or os_name ~= "linux" then
        last[register] = { lines, regtype or "v" }
      end
      if has_wayland then
        local cmd = { "wl-copy", "--sensitive", "--type", "text/plain" }
        if register == "*" then
          cmd[#cmd + 1] = "--primary"
        end
        -- the same bytes vim.fn.system(cmd, lines) wrote
        enqueue({ cmd = cmd, input = table.concat(lines, "\n"), tool = "wl-copy", where = "Wayland", detached = true })
      elseif host then
        local job = host.copy(lines)
        job.tool, job.where, job.timeout = host.tool, host.where, 10000 -- a first PowerShell start is slow
        -- A remote host may have no clipboard to reach (pbcopy fails in some SSH sessions): with OSC 52 the
        -- yank is where it was wanted. One short line, never a press-ENTER prompt.
        job.brief = opts.osc52 and vim.g.xyno_clipboard_osc52 ~= false and "the yank went to your terminal"
          or "the yank was not copied"
        local session = ext
        job.done = function(ok)
          session.host_failed = not ok -- then paste must not hand out what was there before this yank
        end
        enqueue(job)
      end

      if opts.osc52 and vim.g.xyno_clipboard_osc52 ~= false then
        local text = table.concat(lines, "\n")
        local b64 = math.ceil(#text / 3) * 4
        if config.max_bytes > 0 and b64 > config.max_bytes and config.on_exceed == "skip" then
          ext.skipped_copy = { bytes = b64, time = os.time() }
          notify_once(
            "oversize",
            ('a yank of %d base64 characters is over max_bytes (%d): not sent as OSC 52 (the Wayland clipboard, if any, got it). Raise max_bytes or set on_exceed = "send".'):format(
              b64,
              config.max_bytes
            )
          )
          return
        end
        local route = tmux_route()
        if route == "dropped" and os.time() - (ext.tmux_checked or 0) >= 5 then
          -- tmux.conf may have been changed since setup(): ask again, in the background, at most every 5 s.
          -- This copy keeps the cached route; the next one sees the new answer.
          ext.tmux_checked = os.time()
          refresh_tmux()
        end
        if route == "passthrough" then
          emit_passthrough(register, text)
        else
          local h = route == "dropped" and M.hint() or nil
          if h and h.kind == "tmux-drops" then
            notify_once("tmux-drops", h.text .. ". Fix: " .. h.fix)
          end
          emit(lines)
        end
      end
    end
  end

  local function paste(register)
    if fallback then
      return function()
        return last[register]
      end
    end
    if os_name ~= "linux" then
      -- the host clipboard; the last yank when it cannot be read. Never an OSC 52 query: most terminals on
      -- these machines do not answer, and Neovim waits up to 10 s for the answer
      return function()
        M.flush(10000)
        if host then
          local ok, r = pcall(function()
            return vim.system(host.paste, { text = false }):wait(10000)
          end)
          if ok and r.code == 0 and not ext.host_failed then
            return vim.split((r.stdout:gsub("\r\n", "\n")), "\n", { plain = true })
          end
        end
        return last[register]
      end
    end
    if not has_wayland then
      return osc52.paste(register)
    end

    return function()
      M.flush() -- a yank still on its way to wl-copy must be what the paste sees
      local cmd = { "wl-paste", "--no-newline" }
      if register == "*" then
        cmd[#cmd + 1] = "--primary"
      end

      local lines = vim.fn.systemlist(cmd, "", 1)
      return vim.v.shell_error == 0 and lines or {}
    end
  end

  vim.g.clipboard = {
    name = NAME,
    copy = { ["+"] = copy("+"), ["*"] = copy("*") },
    paste = { ["+"] = paste("+"), ["*"] = paste("*") },
    cache_enabled = 0,
  }
  reload_provider()
  state.active, state.reason = true, reason
  ext.fallback, ext.has_wayland, ext.host = fallback, has_wayland, host ~= nil
  ext.linux = os_name == "linux"
  refresh_tmux()
  vim.api.nvim_create_autocmd("VimLeavePre", {
    group = group,
    callback = function()
      M.flush(1000)
    end,
  })
  vim.api.nvim_create_autocmd("FocusGained", { group = group, callback = refresh_tmux }) -- tmux.conf may have been sourced

  if fallback then
    vim.schedule(function()
      notify_once(
        "no-tool",
        "no clipboard tool found, so yanks go to the terminal via OSC 52 (copy only; pasting from other apps will not work).\nFix: "
          .. INSTALL_HINT
          .. ". :checkhealth provider shows what Neovim found."
      )
    end)
  elseif os_name == "linux" and not has_wayland and vim.env.WAYLAND_DISPLAY ~= nil then
    vim.schedule(function()
      notify_once(
        "no-wl",
        "Wayland session but wl-copy/wl-paste are missing, so yanks only travel via OSC 52.\nFix: "
          .. INSTALL_HINT
          .. "."
      )
    end)
  end
end

--- Whether a yank reaches the system clipboard without OSC 52: a local Wayland session with wl-copy / wl-paste
--- (the provider runs wl-copy on every yank), or a macOS / Windows host. Then OSC 52 is only a bonus, and a tmux that drops it is no
--- problem worth a permanent warning; over SSH the clipboard that matters is the local one, so it counts
--- as remote.
local function local_native()
  return (ext.has_wayland == true or ext.host == true) and vim.env.SSH_TTY == nil and vim.env.SSH_CONNECTION == nil
end

--- The most important thing that keeps a copy from working as expected, or nil:
--- { kind, text, fix, level }. Kinds: "no-tool" (no native clipboard tool, OSC 52 copy only),
--- "no-wl" (Wayland session without wl-copy/wl-paste), "tmux-drops" (tmux ignores nvim's OSC 52),
--- "tmux-no-clipboard" (the attached terminal lacks tmux's clipboard feature).
--- @return { kind: string, text: string, fix: string, level: string }?
function M.hint()
  if not state.active then
    return nil
  end
  if ext.fallback then
    return {
      kind = "no-tool",
      level = "warn",
      text = "no clipboard tool: copy goes to the terminal via OSC 52 only, paste returns the last yank",
      fix = INSTALL_HINT,
    }
  end
  if ext.tmux and not local_native() and tmux_route() == "dropped" then
    return {
      kind = "tmux-drops",
      level = "error",
      text = ("tmux ignores OSC 52 from applications (set-clipboard is %q, allow-passthrough %q)"):format(
        ext.tmux.set_clipboard or "?",
        ext.tmux.allow_passthrough or "off/unknown"
      ),
      fix = "add `set -g set-clipboard on` (or `set -g allow-passthrough on`) to tmux.conf and reload it",
    }
  end
  if ext.linux and not ext.has_wayland and vim.env.WAYLAND_DISPLAY ~= nil then
    return {
      kind = "no-wl",
      level = "warn",
      text = "Wayland session without wl-copy/wl-paste: copies only travel via OSC 52",
      fix = INSTALL_HINT,
    }
  end
  if
    ext.tmux
    and not local_native()
    and ext.tmux.features
    and ext.tmux.features ~= ""
    and not ext.tmux.features:find("clipboard", 1, true)
    and tmux_route() == "raw"
  then
    return {
      kind = "tmux-no-clipboard",
      level = "warn",
      text = "tmux does not know that your terminal has a clipboard (client features: "
        .. ext.tmux.features
        .. "), so it will not forward OSC 52",
      fix = "set -as terminal-features ',<your TERM>:clipboard' in tmux.conf",
    }
  end
end

--- Statusline text: "" when everything is fine, else a few words ("clip: no tool", "clip: tmux drops OSC52",
--- "clip: no wl-copy", "clip: no tmux clipboard"). With `hint = false` it is always "".
--- @return string text, string? highlight group
function M.statusline()
  if not config.hint then
    return "", nil
  end
  local h = M.hint()
  if not h then
    return "", nil
  end
  local words = {
    ["no-tool"] = "clip: no tool",
    ["no-wl"] = "clip: no wl-copy",
    ["tmux-drops"] = "clip: tmux drops OSC52",
    ["tmux-no-clipboard"] = "clip: no tmux clipboard",
  }
  return words[h.kind], h.level == "error" and "XynoClipboardError" or "XynoClipboardWarn"
end

function M.statusline_hl()
  local _, hl = M.statusline()
  return hl
end

local HL_LINKS =
  { XynoClipboardWarn = "DiagnosticWarn", XynoClipboardError = "DiagnosticError", XynoClipboardOk = "DiagnosticOk" }
M.highlight_groups = vim.tbl_keys(HL_LINKS)
function M._define_highlights()
  for g, l in pairs(HL_LINKS) do
    vim.api.nvim_set_hl(0, g, { link = l, default = true })
  end
end

--- The last yank that was not sent as OSC 52 because of max_bytes: { bytes, time } or nil.
function M.last_skipped()
  return ext.skipped_copy and vim.deepcopy(ext.skipped_copy) or nil
end

--- The effective options.
function M.config()
  return vim.deepcopy(config)
end

--- Facts about the running tmux as last seen by setup() / FocusGained (nil outside tmux).
function M.tmux()
  return ext.tmux and vim.deepcopy(ext.tmux) or nil
end

--- How a copy leaves nvim in this session: "raw", "passthrough" or "dropped" (see `tmux`).
function M.route()
  return tmux_route()
end

--- Forget which one-shot notices were shown (for tests).
--- Test hook: make the next copy in the "dropped" route start a background tmux re-check.
function M._expire_tmux_check()
  ext.tmux_checked = 0
end

function M._reset_notices()
  notified = {}
end

return M
