-- Aggregate CI/CD status, keyed by repository root.
--
-- This module is the plugin's read model: it holds one entry per watched
-- repository and emits `User` autocmds whenever an entry changes, so a
-- statusline can render pipeline state without polling and without loading the
-- rest of the plugin. It owns no timers of its own beyond the expiry of
-- terminal badges — `cicd.monitor` feeds it.
--
--   :autocmd User CicdStatusChanged
--   :autocmd User CicdPipelineFinished
--
-- Both carry `data = { root = <repo root>, entry = <entry|nil> }`. A nil entry
-- means "cleared". Entries are keyed by the git root rather than the ref, so a
-- repo occupies exactly one slot no matter how many branches were browsed.
--
-- Terminal badges expire on their own (`config.status.success_ttl`) except for
-- failures, which stay until acknowledged — a failed pipeline you never looked
-- at is exactly the thing you don't want silently disappearing.

local M = {}

local config_mod = require("cicd.config")

---@class CicdStatusEntry
---@field state "running"|"success"|"failed"|"canceled"
---@field root string        repository root (absolute path)
---@field repo string        "group/project" or "owner/repo"
---@field provider string    "gitlab"|"github"
---@field ref string         human label, e.g. "branch: main" / "commit: a1b2c3d"
---@field running integer    jobs still running or queued
---@field succeeded integer  jobs that finished successfully — the progress numerator
---@field failed integer
---@field total integer      jobs taking part in the run (see M.summarize)
---@field url string|nil     pipeline web URL, when known
---@field updated_at integer os.time()

---@type table<string, CicdStatusEntry>
M.entries = {}

-- Pending `success_ttl` expiries, keyed by root, so a repo that starts running
-- again cancels the clear that was queued for its previous run.
local expiry = {}

-- Nerd Font (FontAwesome) glyphs, written as escapes: these live in the
-- Private Use Area, which plenty of tooling strips or mangles when it rewrites
-- a file. The escape is the same three bytes and can't be silently lost.
M.icons = {
  running = "\u{f085}",   -- nf-fa-cogs
  success = "\u{f00c}",   -- nf-fa-check
  failed = "\u{f00d}",    -- nf-fa-times
  canceled = "\u{f071}",  -- nf-fa-warning
}

local is_win = vim.fn.has("win32") == 1

---Canonical lookup key for a repository path. Callers reach this module from
---very different places — `git rev-parse` (forward slashes), `getcwd()`
---(backslashes on Windows), a hand-written path in a user command — and they
---all have to land on the same entry. The original spelling is kept on the
---entry itself for display.
---@param root string
---@return string
local function key_of(root)
  local p = vim.fs.normalize(root):gsub("/+$", "")
  return is_win and p:lower() or p
end

local RUNNING = { running = true, pending = true, created = true }
local CANCELED = { canceled = true, cancelled = true }
local SUCCEEDED = { success = true, passed = true }

-- Jobs that are not part of *this* run and must not be counted at all.
-- `manual` sits waiting for a human indefinitely; `skipped` never executes.
-- Counting them would both stop a pipeline from ever completing and wreck the
-- progress figure: a stage with one running job among 65 manual ones would
-- read "65/66 done" when the honest answer is "0/1".
local INACTIVE = { manual = true, skipped = true }

local function cancel_expiry(root)
  if expiry[root] then
    pcall(function() expiry[root]:stop() end)
    expiry[root] = nil
  end
end

local function emit(pattern, root, entry)
  pcall(vim.api.nvim_exec_autocmds, "User", {
    pattern = pattern,
    modeline = false,
    data = { root = root, entry = entry },
  })
end

---Derive the aggregate shape of a job list. `total` counts only the jobs that
---take part in the run — see INACTIVE above — and `succeeded` counts only the
---ones that actually passed, so `succeeded/total` reads as real progress: a
---run with 3 passing and 1 failed job is 3/4, never 4/4.
---@param jobs table[]
---@return { state: string, running: integer, succeeded: integer, failed: integer, total: integer, failed_names: string[] }
function M.summarize(jobs)
  local running, succeeded, failed, canceled, total = 0, 0, 0, 0, 0
  local failed_names = {}
  for _, job in ipairs(jobs or {}) do
    if not INACTIVE[job.status] then
      total = total + 1
      if RUNNING[job.status] then
        running = running + 1
      elseif SUCCEEDED[job.status] then
        succeeded = succeeded + 1
      elseif job.status == "failed" then
        failed = failed + 1
        failed_names[#failed_names + 1] = job.name
      elseif CANCELED[job.status] then
        canceled = canceled + 1
      end
    end
  end

  local state
  if running > 0 then
    state = "running"
  elseif failed > 0 then
    state = "failed"
  elseif canceled > 0 then
    state = "canceled"
  else
    state = "success"
  end

  return {
    state = state,
    running = running,
    succeeded = succeeded,
    failed = failed,
    total = total,
    failed_names = failed_names,
  }
end

---True when the visible parts of two entries match. Used to keep a 5s poll
---from firing a statusline redraw on every tick.
local function same(a, b)
  if not a or not b then return false end
  return a.state == b.state
      and a.running == b.running
      and a.succeeded == b.succeeded
      and a.failed == b.failed
      and a.total == b.total
      and a.ref == b.ref
end

---@param root string|nil  repository root; no-op when nil
---@param entry CicdStatusEntry
function M.set(root, entry)
  if not root or root == "" then return end
  if config_mod.get().status and config_mod.get().status.enabled == false then return end

  local key = key_of(root)
  entry.root = root
  entry.updated_at = os.time()

  local prev = M.entries[key]
  M.entries[key] = entry
  cancel_expiry(key)

  -- Success and cancellation are transient information — they age out. A
  -- failure stays until the user acknowledges it by opening the browser.
  if entry.state == "success" or entry.state == "canceled" then
    local ttl = (config_mod.get().status or {}).success_ttl or 15000
    if ttl > 0 then
      expiry[key] = vim.defer_fn(function()
        expiry[key] = nil
        -- Only expire the run we queued this for; a newer run supersedes it.
        if M.entries[key] and M.entries[key].updated_at == entry.updated_at then
          M.clear(root)
        end
      end, ttl)
    end
  end

  if not same(prev, entry) then
    emit("CicdStatusChanged", root, entry)
  end
end

---Marks a watched pipeline as finished: sets the final entry and additionally
---emits `CicdPipelineFinished` for consumers that only care about completion.
---@param root string|nil
---@param entry CicdStatusEntry
function M.finish(root, entry)
  M.set(root, entry)
  if root and root ~= "" then
    emit("CicdPipelineFinished", root, M.entries[key_of(root)])
  end
end

---@param root string|nil  nil clears every repository
function M.clear(root)
  if root == nil then
    for key, entry in pairs(M.entries) do
      cancel_expiry(key)
      M.entries[key] = nil
      emit("CicdStatusChanged", entry.root or key, nil)
    end
    return
  end
  local key = key_of(root)
  local entry = M.entries[key]
  if not entry then return end
  cancel_expiry(key)
  M.entries[key] = nil
  emit("CicdStatusChanged", entry.root or root, nil)
end

---@param root string|nil
---@return CicdStatusEntry|table<string, CicdStatusEntry>|nil
function M.get(root)
  if root == nil then return M.entries end
  return M.entries[key_of(root)]
end

---Entries as an array, ordered by repo root for stable rendering.
---@return CicdStatusEntry[]
function M.list()
  local out = {}
  for _, entry in pairs(M.entries) do out[#out + 1] = entry end
  table.sort(out, function(a, b) return (a.root or "") < (b.root or "") end)
  return out
end

---@param root string|nil  nil = "any repository"
---@return boolean
function M.is_running(root)
  if root then
    local entry = M.entries[key_of(root)]
    return entry ~= nil and entry.state == "running"
  end
  for _, entry in pairs(M.entries) do
    if entry.state == "running" then return true end
  end
  return false
end

---Worst state across all watched repositories, or nil when nothing is tracked.
---@return string|nil
function M.summary()
  local best
  local rank = { failed = 4, running = 3, canceled = 2, success = 1 }
  for _, entry in pairs(M.entries) do
    if not best or (rank[entry.state] or 0) > (rank[best] or 0) then
      best = entry.state
    end
  end
  return best
end

---Ready-made statusline fragment, for users who don't want to write their own
---component. Returns "" when there is nothing to show.
---@param root string|nil  nil renders every tracked repository
---@return string
function M.text(root)
  local entries = root and { M.entries[key_of(root)] } or M.list()
  local parts = {}
  for _, entry in ipairs(entries) do
    if entry then
      local icon = M.icons[entry.state] or ""
      if entry.total > 0 then
        -- Passed jobs over jobs in the run. Shown in every state — a clean run
        -- ends at "5/5", one with a failure stops at "4/5" — so the counter
        -- both reports progress and makes a CI badge recognisable next to
        -- unrelated indicators.
        parts[#parts + 1] = string.format("%s %d/%d", icon, entry.succeeded or 0, entry.total)
      else
        parts[#parts + 1] = icon
      end
    end
  end
  return table.concat(parts, "  ")
end

return M
