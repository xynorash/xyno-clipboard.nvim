-- The end-to-end check of "a yank over SSH reaches your terminal": nvim runs on the far side of a real ssh
-- connection, and the bytes ssh hands to this side must hold the OSC 52 sequence of the yanked text.
--
--   nvim -l tests/e2e/ssh_check.lua <ssh arguments: options and user@host>
--
-- The far side must see the same file system (CI connects to its own machine).
local ssh_args = arg
assert(#ssh_args > 0, "usage: nvim -l tests/e2e/ssh_check.lua [ssh options] host")

local here = vim.fs.dirname(vim.fs.normalize(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p")))
local tmp = vim.fs.normalize(vim.fn.tempname())
vim.fn.mkdir(tmp, "p")
local text = "xyno over ssh: héllo 漢字\nsecond line"
local out = tmp .. "/remote.json"
local wrapper = tmp .. "/init.lua"
vim.fn.writefile({
  ("_G.XYNO_E2E_OUT = %q"):format(out),
  ("_G.XYNO_E2E_TEXT = %s"):format(vim.inspect(text)),
  ("dofile(%q)"):format(here .. "/ssh_remote.lua"),
}, wrapper)

-- quoted only where a space needs it: cmd.exe (the shell of Windows' sshd) strips the outer quotes of a
-- command line that holds several
local function q(path)
  return path:find(" ", 1, true) and ('"%s"'):format(path) or path
end
local remote = ("%s --clean -u %s"):format(q(vim.fs.normalize(vim.v.progpath)), q(wrapper))
local argv = { "ssh", "-tt" }
vim.list_extend(argv, ssh_args)
argv[#argv + 1] = remote
local r = vim.system(argv, { text = false, stdin = true, env = { TERM = "xterm-256color" } }):wait(90000)

local f = io.open(out, "rb")
local report = f and f:read("*a") or nil
if f then
  f:close()
end
print("ssh exit " .. r.code .. (r.stderr and r.stderr ~= "" and ("; stderr: " .. r.stderr) or ""))
print("remote report: " .. tostring(report))
local stream = r.stdout or ""
print(("received %d bytes from the remote terminal"):format(#stream))
local t = io.open(out .. ".trace", "rb")
print("remote trace:\n" .. (t and t:read("*a") or "(none)"))
if t then
  t:close()
end

local want = "\27]52;c;" .. vim.base64.encode(text)
local found = stream:find(want, 1, true) ~= nil
if not found then
  -- what did arrive, for the log
  for seq in stream:gmatch("\27%]%d+;[^\7\27]*") do
    print("OSC seen: " .. vim.inspect(seq:sub(1, 120)))
  end
  -- the screen text, without the control sequences
  local plain =
    stream:gsub("\27%][^\7\27]*[\7\27]\\?", ""):gsub("\27%[[%d;:?<>=]*[ -/]*[@-~]", " "):gsub("[^\n\32-\126]", "")
  print("screen text: " .. plain:gsub("  +", " "):sub(-1500))
end
assert(report, "the remote nvim wrote no report")
assert(vim.json.decode(report).provider == "XynoClipboard", "the provider was not installed on the remote side")
assert(found, "no OSC 52 with the yanked text reached this side")
print("PASS: the yank reached this side of the ssh connection as OSC 52")
os.exit(0)
