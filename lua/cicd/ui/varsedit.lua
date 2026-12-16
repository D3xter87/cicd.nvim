-- Small editable float for entering job variables, one `KEY=value` per line
-- (see cicd.variables for the format). Like the log viewer it owns its own
-- scratch buffer + float and hands focus back to the previous window on close.
--
--   <CR> (normal mode)      parse; on success close and call on_submit
--   q / <Esc> (normal mode) cancel -- nothing runs, on_cancel gets the draft
--
-- The draft is handed back on cancel too: leaving insert mode and tapping
-- <Esc> once more is an easy slip, and it shouldn't cost what was typed.

local M = {}

local variables = require("cicd.variables")
local notify_mod = require("cicd.notify")

local MAX_WIDTH = 72
local HEIGHT = 8

---Buffer contents without the trailing blank lines an editor session leaves.
---@param buf integer
---@return string[]
local function read_lines(buf)
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  while #lines > 0 and lines[#lines]:match("^%s*$") do
    table.remove(lines, #lines)
  end
  return lines
end

---@param opts { title: string|nil, lines: string[]|nil, on_submit: fun(list: { key: string, value: string }[], raw_lines: string[]), on_cancel: fun(raw_lines: string[])|nil }
---@return { buf: integer, win: integer }
function M.open(opts)
  local prev_win = vim.api.nvim_get_current_win()
  local initial = opts.lines or {}

  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_set_option_value("buftype", "nofile", { buf = buf })
  vim.api.nvim_set_option_value("bufhidden", "wipe", { buf = buf })
  vim.api.nvim_set_option_value("swapfile", false, { buf = buf })
  vim.api.nvim_set_option_value("filetype", "cicdvars", { buf = buf })
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, #initial > 0 and initial or { "" })

  local width = math.max(20, math.min(MAX_WIDTH, vim.o.columns - 4))
  local height = math.max(1, math.min(HEIGHT, vim.o.lines - 6))
  local win = vim.api.nvim_open_win(buf, true, {
    relative = "editor",
    width = width,
    height = height,
    row = math.floor((vim.o.lines - height) / 2),
    col = math.floor((vim.o.columns - width) / 2),
    style = "minimal",
    border = "rounded",
    title = " variables: " .. (opts.title or "") .. " ",
    title_pos = "center",
    footer = " KEY=value per line  <CR>:run  q/<Esc>:cancel ",
    footer_pos = "center",
  })
  vim.api.nvim_set_option_value("wrap", false, { win = win })

  local group = vim.api.nvim_create_augroup("CicdVarsEdit" .. buf, { clear = true })
  local finished = false

  ---Tears the float down exactly once and returns the draft it held.
  ---@return string[]|nil raw_lines  nil when already finished
  local function finish()
    if finished then return nil end
    finished = true
    local raw = vim.api.nvim_buf_is_valid(buf) and read_lines(buf) or {}
    pcall(vim.api.nvim_del_augroup_by_id, group)
    vim.cmd("stopinsert")
    if vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_close(win, true)
    end
    if vim.api.nvim_win_is_valid(prev_win) then
      vim.api.nvim_set_current_win(prev_win)
    end
    return raw
  end

  local function cancel()
    local raw = finish()
    if raw and opts.on_cancel then opts.on_cancel(raw) end
  end

  local function submit()
    if finished then return end
    local list, err = variables.parse_lines(read_lines(buf))
    if not list then
      -- Keep the float open so the line can be fixed in place.
      notify_mod.send("errors", "variables: " .. err, vim.log.levels.WARN)
      return
    end
    local raw = finish()
    if raw then opts.on_submit(list, raw) end
  end

  local map = { buffer = buf, silent = true, noremap = true, nowait = true }
  vim.keymap.set("n", "<CR>", submit, map)
  vim.keymap.set("n", "q", cancel, map)
  vim.keymap.set("n", "<Esc>", cancel, map)

  -- Closed some other way (`:q`, <C-w>c): same as cancel, the draft survives.
  vim.api.nvim_create_autocmd("WinClosed", {
    group = group,
    pattern = tostring(win),
    once = true,
    callback = cancel,
  })

  if #initial == 0 then
    vim.cmd("startinsert")
  end

  return { buf = buf, win = win }
end

return M
