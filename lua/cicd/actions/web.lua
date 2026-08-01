-- :CicdWeb [branch|<sha>]
--
-- Opens the pipeline / workflow run for the resolved ref in the system
-- default browser. Without an argument: targets the current HEAD SHA (so the
-- user lands on the pipeline that ran for their currently-checked-out
-- commit). Falls back to a sensible commit/branch listing URL when no
-- matching pipeline exists.

local M = {}

local git_remote = require("cicd.http.git_remote")
local providers = require("cicd.providers")
local config_mod = require("cicd.config")
local git_util = require("cicd.util.git")
local browser = require("cicd.util.browser")
local notify_mod = require("cicd.notify")
local status_mod = require("cicd.status")

---@param category string  see `config.notify`
local function notify(category, msg, level)
  notify_mod.send(category, msg, level)
end

---@param opts table  { branch = "<name>" } | { tag = "<name>" } | { commit_sha = "<sha>" }
---@return { kind: "branch"|"tag"|"sha", value: string, short: string|nil }|nil ref, string|nil err
local function resolve_ref(opts)
  if opts.commit_sha and opts.commit_sha ~= "" then
    local full = git_util.resolve_full_sha(opts.commit_sha) or opts.commit_sha
    return { kind = "sha", value = full, short = full:sub(1, 7) }
  end
  if opts.tag and opts.tag ~= "" then
    -- Peel the tag to its target commit so the provider can query by `sha`
    -- (pipelines are keyed by commit, not the tag name). `^{commit}` peels
    -- annotated tags, whose own SHA is the tag object rather than the commit.
    local full = git_util.resolve_full_sha(opts.tag .. "^{commit}")
    return { kind = "tag", value = opts.tag, sha = full, short = full and full:sub(1, 7) or nil }
  end
  if opts.branch and opts.branch ~= "" then
    return { kind = "branch", value = opts.branch:gsub("^origin/", "") }
  end
  -- Default: current HEAD SHA. No branch fallback for the web command — the
  -- provider's resolve_web_url returns a commit-checks page if no run exists.
  local sha = git_util.head_sha()
  if sha and sha ~= "" then
    return { kind = "sha", value = sha, short = sha:sub(1, 7) }
  end
  return nil, "could not resolve HEAD (not a git repo?)"
end

function M.run(opts)
  opts = opts or {}

  local cfg = config_mod.get()

  local remote_info, err = git_remote.detect()
  if not remote_info then
    notify("errors", (err or "no git remote"), vim.log.levels.ERROR)
    return
  end

  local provider_name = providers.detect(remote_info.host, cfg)
  local provider = providers.get(provider_name)

  local remote, build_err = provider.build_remote(remote_info, cfg)
  if not remote then
    notify("errors", (build_err or "failed to build remote"), vim.log.levels.ERROR)
    return
  end

  local ref, ref_err = resolve_ref(opts)
  if not ref then
    notify("errors", (ref_err or "could not resolve ref"), vim.log.levels.ERROR)
    return
  end

  if type(provider.resolve_web_url) ~= "function" then
    notify("errors", "provider '" .. provider_name .. "' has no web URL support", vim.log.levels.ERROR)
    return
  end

  provider.resolve_web_url(remote, ref, function(url, resolve_err)
    if not url then
      notify("errors", (resolve_err or "could not resolve web URL"), vim.log.levels.ERROR)
      return
    end
    if browser.open(url) then
      -- Landing on the pipeline page counts as having seen its outcome, the
      -- same way opening the float does — drop the status badge for this repo.
      status_mod.clear(git_util.repo_root())
      notify("actions", "opened " .. url)
    else
      notify("errors", "could not open browser — copy URL manually: " .. url, vim.log.levels.WARN)
    end
  end)
end

return M
