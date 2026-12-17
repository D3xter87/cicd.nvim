-- Target resolution shared by the pipeline browser, `:CicdWeb` and `cicd.api`.
--
-- Turns the opts a caller hands in (`branch` / `tag` / `commit_sha` /
-- `mr_iid`, plus `root` and `label`) into everything a provider call needs:
-- the provider module, its remote context and a structured ref. When the
-- opts name no ref at all, `config.default_target` gets to pick one first,
-- and only then does the current HEAD of the repository win.

local M = {}

local config_mod = require("cicd.config")
local providers = require("cicd.providers")
local git_remote = require("cicd.http.git_remote")
local git_util = require("cicd.util.git")
local notify_mod = require("cicd.notify")

---@class CicdTargetOpts
---@field branch string|nil      branch name (`origin/` prefix stripped)
---@field tag string|nil         tag name (peeled to its commit)
---@field commit_sha string|nil  commit (short or full)
---@field mr_iid integer|nil     merge request / pull request number; GitLab
---                              then shows the MR's own pipeline first
---@field root string|nil        repository root to use instead of the cwd
---@field label string|nil       prefix for the browser's header line

---@class CicdRef
---@field kind "branch"|"tag"|"sha"
---@field value string  full SHA for kind="sha", ref name otherwise
---@field sha string|nil  full commit SHA for kind="sha", or the tag's target commit for kind="tag"
---@field short string|nil  7-char SHA for kind="sha" or kind="tag"
---@field branch string|nil  kind="sha": branch the commit is looked at on. The
---                          same commit can carry pipelines of several refs
---                          (branches cut from it, tags); this one's is preferred
---@field fallback_branch string|nil  kind="sha": branch to show when the commit has no pipeline
---@field mr_iid integer|nil  MR/PR whose own pipeline the provider should prefer

local function present(v)
  return v ~= nil and v ~= ""
end

---True when `opts` names a ref of its own (as opposed to "wherever I am").
---@param opts CicdTargetOpts
---@return boolean
function M.has_ref(opts)
  return present(opts.branch) or present(opts.tag) or present(opts.commit_sha)
      or present(opts.mr_iid)
end

---Fills a ref-less `opts` from `config.default_target`. Keys the caller did
---pass (say a `label`) win over the hook's. A failing hook is reported and
---ignored, so a broken integration never takes `:Cicd` down with it.
---@param opts CicdTargetOpts|nil
---@return CicdTargetOpts
function M.with_default(opts)
  opts = opts or {}
  if M.has_ref(opts) then return opts end
  local hook = config_mod.get().default_target
  if type(hook) ~= "function" then return opts end
  local ok, result = pcall(hook)
  if not ok then
    notify_mod.send("errors", "default_target failed: " .. tostring(result), vim.log.levels.WARN)
    return opts
  end
  if type(result) ~= "table" then return opts end
  return vim.tbl_extend("keep", opts, result)
end

---Resolve the opts into a structured ref.
---Precedence: commit_sha → tag → branch → HEAD SHA → current branch. A
---`branch` given next to a `commit_sha` is kept twice: as `branch`, the ref
---whose pipeline of that commit is preferred, and as `fallback_branch`, the
---branch to show when that commit has no pipeline of its own. The HEAD default
---carries the checked-out branch as `branch` only. `mr_iid` rides along on
---whichever ref comes out.
---@param opts CicdTargetOpts
---@return CicdRef|nil ref, string|nil err
function M.resolve_ref(opts)
  local root = opts.root
  local branch = present(opts.branch) and (opts.branch:gsub("^origin/", "")) or nil
  local ref

  if present(opts.commit_sha) then
    -- A full SHA needs no lookup (and callers polling with one -- a review
    -- panel, say -- shouldn't pay for a synchronous `git` on every tick).
    local full = opts.commit_sha:match("^%x+$") and #opts.commit_sha == 40 and opts.commit_sha
        or git_util.resolve_full_sha(opts.commit_sha, root) or opts.commit_sha
    ref = { kind = "sha", value = full, short = full:sub(1, 7), branch = branch, fallback_branch = branch }
  elseif present(opts.tag) then
    -- Peel the tag to its target commit. GitLab/GitHub index pipelines by the
    -- commit SHA (the pipeline's own ref is whatever branch triggered it, not
    -- the tag), so providers query by `sha`. `^{commit}` is required because an
    -- annotated tag's own SHA is the tag object, not the commit.
    local full = git_util.resolve_full_sha(opts.tag .. "^{commit}", root)
    ref = { kind = "tag", value = opts.tag, sha = full, short = full and full:sub(1, 7) or nil }
  elseif branch then
    ref = { kind = "branch", value = branch }
  else
    local sha = git_util.head_sha(root)
    local current = git_util.current_branch(root)
    if sha and sha ~= "" then
      -- The checked-out branch narrows the lookup to *its* pipeline of HEAD:
      -- branches cut from this commit have pipelines on the very same SHA.
      -- A detached HEAD ("HEAD") has no branch to prefer.
      local on_branch = current ~= "" and current ~= "HEAD" and current or nil
      ref = { kind = "sha", value = sha, short = sha:sub(1, 7), branch = on_branch }
    else
      if current == "" or current == "HEAD" then
        return nil, "could not resolve HEAD (not a git repo?)"
      end
      ref = { kind = "branch", value = current }
    end
  end

  if present(opts.mr_iid) then ref.mr_iid = tonumber(opts.mr_iid) or opts.mr_iid end
  return ref
end

---Human-readable header for a ref: "commit: abc1234", "branch: main", ...,
---prefixed with the caller's `label` when there is one.
---@param ref CicdRef
---@param label string|nil
---@return string
function M.describe(ref, label)
  local text
  if ref.kind == "sha" then
    text = "commit: " .. (ref.short or ref.value)
  elseif ref.kind == "tag" then
    text = "tag: " .. ref.value
  else
    text = "branch: " .. ref.value
  end
  if present(label) then text = label .. "  " .. text end
  return text
end

---@class CicdTarget
---@field provider table
---@field provider_name string
---@field remote table
---@field ref CicdRef
---@field repo_key string  provider + host + path; identifies the pipeline source
---@field root string|nil  repository root
---@field label string|nil

---Everything a provider call needs, from caller opts (default target applied).
---@param opts CicdTargetOpts|nil
---@return CicdTarget|nil target, string|nil err
function M.build(opts)
  opts = M.with_default(opts)
  local cfg = config_mod.get()

  local remote_info, err = git_remote.detect(opts.root)
  if not remote_info then return nil, err or "no git remote" end

  local provider_name = providers.detect(remote_info.host, cfg)
  local provider = providers.get(provider_name)

  local remote, build_err = provider.build_remote(remote_info, cfg)
  if not remote then return nil, build_err or "failed to build remote" end

  local ref, ref_err = M.resolve_ref(opts)
  if not ref then return nil, ref_err or "could not resolve ref" end

  return {
    provider = provider,
    provider_name = provider_name,
    remote = remote,
    ref = ref,
    repo_key = provider_name .. ":" .. remote.host .. "/" .. remote.path,
    -- A given root is taken as the repository root it is documented to be.
    root = present(opts.root) and opts.root or git_util.repo_root(),
    label = present(opts.label) and opts.label or nil,
  }
end

return M
