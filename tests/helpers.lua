-- Assertions and temp dirs for the specs (stdlib + vim only).
local H = {}
H._dirs = {}

local function fail(msg, level)
  error(msg, (level or 1) + 1)
end

function H.eq(expected, actual, msg)
  if not vim.deep_equal(expected, actual) then
    fail(
      ("%sexpected %s\n  actual   %s"):format(msg and (msg .. ": ") or "", vim.inspect(expected), vim.inspect(actual)),
      2
    )
  end
end

function H.ok(v, msg)
  if not v then
    fail(msg or ("expected a truthy value, got " .. vim.inspect(v)), 2)
  end
  return v
end

function H.is_nil(v, msg)
  if v ~= nil then
    fail((msg and (msg .. ": ") or "") .. "expected nil, got " .. vim.inspect(v), 2)
  end
end

--- Lua pattern match (plain = true for a literal substring).
function H.match(str, pat, plain, msg)
  if type(str) ~= "string" or not str:find(pat, 1, plain) then
    fail((msg and (msg .. ": ") or "") .. ("%s does not match %q"):format(vim.inspect(str), pat), 2)
  end
end

function H.no_match(str, pat, plain, msg)
  if type(str) == "string" and str:find(pat, 1, plain) then
    fail((msg and (msg .. ": ") or "") .. ("%s unexpectedly matches %q"):format(vim.inspect(str), pat), 2)
  end
end

--- A fresh empty directory, removed by cleanup().
function H.tmpdir()
  local base = vim.env.XYNO_TEST_TMP
  if not base or base == "" then
    base = vim.fs.dirname(vim.fn.tempname())
  end
  local dir = assert(vim.uv.fs_mkdtemp(base .. "/spec-XXXXXX"))
  H._dirs[#H._dirs + 1] = dir
  return dir
end

--- A process tree with no multiplexer in it: nvim (1000) < bash < init.
H.plain_chain = {
  [1000] = { ppid = 500, comm = "nvim" },
  [500] = { ppid = 400, comm = "bash" },
  [400] = { ppid = 1, comm = "init" },
}

--- Make the ancestor walk see `chain` ({ [pid] = { ppid, comm, unreadable? } }, nvim is pid 1000) instead of
--- the processes the specs really run under (herdr, a terminal, a CI runner): the walk decides whether the
--- provider is wanted, so a spec that does not fake it depends on where it was started. Returns the list of
--- /proc files read and a function that undoes it.
function H.fake_proc(chain)
  local real_readfile = vim.fn.readfile
  local reads = {}
  rawset(vim.fn, "getpid", function()
    return 1000
  end)
  rawset(vim.fn, "readfile", function(path, ...)
    local pid, file = tostring(path):match("^/proc/(%d+)/(%a+)$")
    if not pid then
      return real_readfile(path, ...)
    end
    reads[#reads + 1] = path
    local e = chain[tonumber(pid)]
    if not e then
      error("E484: Can't open file " .. path)
    end
    if file == "status" then
      if e.unreadable then
        error("E484: Can't open file " .. path)
      end
      return { "Name:\t" .. e.comm, "PPid:\t" .. e.ppid }
    end
    return { e.comm }
  end)
  return reads, function()
    rawset(vim.fn, "readfile", nil)
    rawset(vim.fn, "getpid", nil)
  end
end

function H.cleanup()
  for _, d in ipairs(H._dirs) do
    vim.fn.delete(d, "rf")
  end
  H._dirs = {}
end

return H
