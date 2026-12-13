-- Run by tests/e2e/ssh_check.lua INSIDE an SSH session (nvim --clean -u <this file>): load the plugin, yank,
-- say what happened in a file, quit. XYNO_E2E_OUT and XYNO_E2E_TEXT are written into the small wrapper
-- ssh_check.lua generates, because SSH does not forward the environment.
local repo = vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(debug.getinfo(1, "S").source:sub(2))))
vim.opt.runtimepath:prepend(repo)
--- Where the run got to, for a log of a run that did not finish.
local function trace(what)
  local f = io.open(_G.XYNO_E2E_OUT .. ".trace", "ab")
  if f then
    f:write(("%d %s\n"):format(os.time(), what))
    f:close()
  end
end
trace("init")
require("xyno_clipboard").setup()
trace("setup done")

vim.api.nvim_create_autocmd("VimEnter", {
  once = true,
  callback = function()
    trace("VimEnter")
    vim.defer_fn(function()
      trace("yank")
      if vim.fn.has("mac") == 1 then -- TEMPORARY
        for _, cmd in ipairs({ { "pbcopy" }, { "pbpaste" } }) do
          local t0 = vim.uv.hrtime()
          local r = vim.system(cmd, { stdin = cmd[1] == "pbcopy" and "x" or nil, timeout = 8000 }):wait(12000)
          trace(("%s code %s signal %s %.1fs %s"):format(cmd[1], r.code, r.signal, (vim.uv.hrtime() - t0) / 1e9, r.stderr or ""))
        end
      end
      local tick = vim.uv.new_timer()
      tick:start(3000, 3000, function()
        trace("pending " .. tostring(require("xyno_clipboard").copy_pending()))
      end)
      local ok, err = pcall(vim.fn.setreg, "+", _G.XYNO_E2E_TEXT)
      trace("yanked " .. tostring(ok) .. " " .. tostring(err))
      trace("flushed " .. tostring(require("xyno_clipboard").flush(30000)))
      local f = assert(io.open(_G.XYNO_E2E_OUT, "wb"))
      f:write(vim.json.encode({
        ok = ok,
        err = tostring(err),
        status = require("xyno_clipboard").status(),
        provider = vim.g.clipboard and vim.g.clipboard.name,
        uis = #vim.api.nvim_list_uis(),
        env = {
          SSH_TTY = vim.env.SSH_TTY,
          SSH_CONNECTION = vim.env.SSH_CONNECTION,
          SSH_CLIENT = vim.env.SSH_CLIENT,
        },
        messages = vim.api.nvim_exec2("messages", { output = true }).output,
      }))
      f:close()
      vim.defer_fn(function()
        vim.cmd("qa!")
      end, 1500)
    end, 1500)
  end,
})
