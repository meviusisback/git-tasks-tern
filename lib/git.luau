-- Local clone discovery, worktrees, checkout state and commit/push/PR flows.
-- Every command runs as an argument vector, except fixed shell scripts that
-- take their paths and refs as positional arguments.

local util = require("./util")
local gh = require("./gh")

local git = {}

local function run(argv: { string }, timeout_ms: number?, cb: (any) -> ())
	local ok, err = pcall(function()
		tern.process.run(argv, {
			timeout_ms = timeout_ms or 30000,
			env = { GH_PROMPT_DISABLED = "1", GH_NO_UPDATE_NOTIFIER = "1", NO_COLOR = "1" },
		}, function(result: any)
			cb(result)
		end)
	end)
	if not ok then
		cb({ status = -1, stdout = "", stderr = tostring(err), timed_out = false, spawn_error = tostring(err) })
	end
end

local function err_text(result: any): string
	if result.spawn_error then
		return tostring(result.spawn_error)
	end
	if result.timed_out then
		return "command timed out"
	end
	local text = tostring(result.stderr or "")
	if util.trim(text) == "" then
		text = tostring(result.stdout or "")
	end
	return util.safe_text(util.first_lines(text, 4))
end

local function split_lines(text: string?): { string }
	local out: { string } = {}
	for line in string.gmatch(tostring(text or ""), "[^\r\n]+") do
		table.insert(out, line)
	end
	return out
end

function git.scan_clones(roots: { string }, cb: ({ { path: string, remote: string, repo: string } }, string?) -> ()): ()
	if #roots == 0 then
		cb({}, nil)
		return
	end
	local home = tern.getenv("HOME") or ""
	local expanded: { string } = {}
	for _, r in roots do
		table.insert(expanded, util.expand_root(r, home))
	end
	local script = [=[
for root in "$@"; do
  [ -d "$root" ] || continue
  for d in "$root"/*/; do
    [ -d "$d/.git" ] || continue
    p="${d%/}"
    case "$p" in
      *[[:cntrl:]]*) continue ;;
    esac
    r=$(git -C "$p" config --get remote.origin.url 2>/dev/null | tr '\n\r\t' '   ' || true)
    printf '%s\t%s\n' "$p" "$r"
  done
done
]=]
	local argv: { string } = { "sh", "-c", script, "sh" }
	for _, r in expanded do
		table.insert(argv, r)
	end
	run(argv, 30000, function(result: any)
		if result.spawn_error or result.timed_out then
			cb({}, err_text(result))
			return
		end
		local clones: { { path: string, remote: string, repo: string } } = {}
		for line in string.gmatch(tostring(result.stdout or ""), "[^\n]+") do
			if string.sub(line, -1) == "\r" then
				line = string.sub(line, 1, -2)
			end
			local path, remote = string.match(line, "^([^\t]*)\t(.*)$")
			if path and path ~= "" and not string.find(path, "%c") and not string.find(remote or "", "%c") then
				local repo = util.remote_to_repo(remote) or util.basename(path)
				table.insert(clones, { path = path, remote = remote or "", repo = repo })
			end
		end
		cb(clones, nil)
	end)
end

function git.list_worktrees(repo_root: string, cb: ({ { path: string, branch: string } }, string?) -> ()): ()
	run({ "git", "-C", repo_root, "worktree", "list", "--porcelain" }, 20000, function(result: any)
		if result.spawn_error or result.timed_out or result.status ~= 0 then
			cb({}, err_text(result))
			return
		end
		cb(util.parse_worktree_list(result.stdout), nil)
	end)
end

-- Lists non-main worktrees under the configured clone roots as list items.
function git.scan_worktree_items(roots: { string }, cb: ({ any }, { string }) -> ()): ()
	git.scan_clones(roots, function(clones: { any }, scan_err: string?)
		if #clones == 0 then
			cb({}, if scan_err then { scan_err } else {})
			return
		end
		local items: { any } = {}
		local warnings: { string } = {}
		local remaining = #clones
		local finished = false
		local function done_one()
			remaining -= 1
			if remaining > 0 or finished then
				return
			end
			finished = true
			cb(items, warnings)
		end
		for _, clone in clones do
			git.list_worktrees(clone.path, function(entries: { any }, err: string?)
				if err then
					table.insert(warnings, clone.repo .. ": " .. err)
				else
					for _, e in entries do
						if e.branch ~= "" and e.path ~= clone.path then
							table.insert(items, {
								kind = "worktree",
								repo = clone.repo,
								number = 0,
								title = e.branch,
								branch = e.branch,
								path = e.path,
								state = "OPEN",
								isDraft = false,
								author = "",
								createdAt = "",
								updatedAt = "",
								labels = {},
								url = "",
								reviewDecision = "",
								statusCheckRollup = {},
								checks = {},
								headRefName = "",
								baseRefName = "",
								isCrossRepository = false,
							})
						end
					end
				end
				done_one()
			end)
		end
	end)
end

-- Finds the clone of `item.repo` and any existing worktree for the item.
function git.check_worktree(item: any, roots: { string }, cb: ({ cloneRoot: string?, path: string?, entries: { any } }) -> ()): ()
	git.scan_clones(roots, function(clones: { any }, _scan_err: string?)
		local want = string.lower(tostring(item and item.repo or ""))
		local clone: any = nil
		for _, c in clones do
			if string.lower(c.repo) == want then
				clone = c
				break
			end
		end
		if not clone then
			cb({ cloneRoot = nil, path = nil, entries = {} })
			return
		end
		git.list_worktrees(clone.path, function(entries: { any }, _err: string?)
			cb({
				cloneRoot = clone.path,
				path = util.find_worktree_for_item(entries, item),
				entries = entries,
			})
		end)
	end)
end

-- Creates (or reuses) a worktree for `branch` under `repo_root`, optionally
-- from `base_ref`. Calls `cb(path, branch_used, err)`.
function git.create_worktree(repo_root: string, branch: string, base_ref: string?, cb: (string?, string?, string?) -> ())
	if not repo_root or repo_root == "" then
		cb(nil, nil, "missing clone folder")
		return
	end
	if not util.branch_ok(branch) then
		cb(nil, nil, "invalid branch name: " .. string.sub(tostring(branch), 1, 60))
		return
	end
	local base = util.trim(base_ref or "")
	if base ~= "" and not util.base_ref_ok(base) then
		cb(nil, nil, "refusing unsafe base ref: " .. string.sub(base, 1, 60))
		return
	end
	local root = string.gsub(repo_root, "/+$", "")
	-- Reuse an existing worktree on the branch before creating another.
	git.list_worktrees(root, function(entries: { any }, _err: string?)
		for _, e in entries do
			if e.branch == branch then
				cb(e.path, branch, nil)
				return
			end
		end
		-- Collision-safe branch name: suffix when the local branch already exists.
		run({ "git", "-C", root, "rev-parse", "--verify", "--quiet", "refs/heads/" .. branch }, 10000, function(check: any)
			local used = branch
			if not check.spawn_error and not check.timed_out and check.status == 0 then
				used = branch .. "-" .. tostring(os.time())
			end
			local slug = string.gsub(used, "/", "-")
			local dir = ".worktrees/" .. slug
			local path = root .. "/" .. dir
			if tern.fs.exists(path) then
				-- The slug is not unique (a/b and a-b collide): reuse the path only
				-- when it is really a worktree checked out on this branch.
				local matching = false
				for _, e in entries do
					if e.path == path and e.branch == used then
						matching = true
						break
					end
				end
				if matching then
					cb(path, used, nil)
					return
				end
				local n = 1
				repeat
					dir = ".worktrees/" .. slug .. "-" .. tostring(n)
					path = root .. "/" .. dir
					n += 1
				until not tern.fs.exists(path)
			end
			run({ "git", "-C", root, "fetch", "--prune", "origin" }, 60000, function(fetch: any)
				if fetch.spawn_error or fetch.timed_out or fetch.status ~= 0 then
					cb(nil, nil, "git fetch failed: " .. err_text(fetch))
					return
				end
				local argv = { "git", "-C", root, "worktree", "add", "-b", used, dir }
				if base ~= "" then
					table.insert(argv, base)
				end
				run(argv, 60000, function(add: any)
					if add.spawn_error or add.timed_out or add.status ~= 0 then
						cb(nil, nil, "git worktree add failed: " .. err_text(add))
						return
					end
					cb(path, used, nil)
				end)
			end)
		end)
	end)
end

-- Base refs to try when inspecting a checkout, most specific first.
function git.base_candidates(item: any): { string }
	local out: { string } = {}
	local seen: { [string]: boolean } = {}
	local function add(ref: string)
		local s = util.trim(ref)
		if s ~= "" and util.base_ref_ok(s) and not seen[s] then
			seen[s] = true
			table.insert(out, s)
		end
	end
	local base = util.trim(tostring(item and item.baseRefName or ""))
	if base ~= "" and util.base_ref_ok(base) then
		add("origin/" .. base)
		add(base)
	end
	for _, c in { "origin/main", "origin/master", "main", "master" } do
		add(c)
	end
	return out
end

function git.parse_checkout_state(stdout: string?): any
	local out = {
		exists = false,
		error = "",
		isGit = false,
		branch = "",
		dirty = false,
		upstream = "",
		ahead = 0,
		behind = 0,
		base = "",
		adds = 0,
		dels = 0,
	}
	for _, line in split_lines(stdout) do
		local key, value = string.match(line, "^([^=]+)=(.*)$")
		if key then
			if key == "exists" then
				out.exists = value == "1"
			elseif key == "git" then
				out.isGit = value == "1"
			elseif key == "dirty" then
				out.dirty = value == "1"
			elseif key == "branch" or key == "upstream" or key == "base" then
				out[key] = value
			elseif key == "ahead" or key == "behind" or key == "adds" or key == "dels" then
				out[key] = math.max(0, tonumber(value) or 0)
			end
		end
	end
	out.detached = out.isGit and out.branch == ""
	return out
end

function git.checkout_state(path: string, item: any, cb: (any) -> ()): ()
	if not path or path == "" or string.find(path, "[\r\n]") then
		cb(git.parse_checkout_state(""))
		return
	end
	local script = [[
d="$1"; shift
if [ ! -d "$d" ]; then echo exists=0; echo git=0; exit 0; fi
echo exists=1
if ! git -C "$d" rev-parse --is-inside-work-tree >/dev/null 2>&1; then echo git=0; exit 0; fi
echo git=1
b=$(git -C "$d" symbolic-ref --short -q HEAD 2>/dev/null || true)
echo "branch=$b"
s=$(git -C "$d" status --porcelain 2>/dev/null || true)
if [ -n "$s" ]; then echo dirty=1; else echo dirty=0; fi
u=$(git -C "$d" rev-parse --abbrev-ref --symbolic-full-name "@{upstream}" 2>/dev/null || true)
echo "upstream=$u"
if [ -n "$u" ]; then a=$(git -C "$d" rev-list --count "$u..HEAD" 2>/dev/null || echo 0); z=$(git -C "$d" rev-list --count "HEAD..$u" 2>/dev/null || echo 0); else a=$(git -C "$d" rev-list --count HEAD 2>/dev/null || echo 0); z=0; fi
echo "ahead=$a"
echo "behind=$z"
base=""
for r in "$@"; do if git -C "$d" rev-parse --verify --quiet "$r^{commit}" >/dev/null 2>&1; then base="$r"; break; fi; done
echo "base=$base"
if [ -n "$base" ]; then git -C "$d" diff --numstat "$base" -- 2>/dev/null | awk '{a+=$1; r+=$2} END {printf "adds=%d\ndels=%d\n", a+0, r+0}'; else echo adds=0; echo dels=0; fi
]]
	local argv: { string } = { "sh", "-c", script, "sh", path }
	for _, ref in git.base_candidates(item) do
		table.insert(argv, ref)
	end
	run(argv, 20000, function(result: any)
		if result.spawn_error then
			cb(git.parse_checkout_state(""))
			return
		end
		local st = git.parse_checkout_state(result.stdout)
		if result.timed_out then
			st.error = "checkout state timed out"
		elseif (result.status or 0) ~= 0 then
			st.error = "checkout state failed"
		end
		cb(st)
	end)
end

function git.commit_title(item: any, branch: string?): string
	local raw = if item and item.title and item.title ~= "" then item.title else string.gsub(tostring(branch or ""), "[/_%-]+", " ")
	raw = string.gsub(tostring(raw or ""), "[%c]+", " ")
	raw = util.trim(string.gsub(raw, "%s+", " "))
	if #raw > 72 then
		raw = string.sub(raw, 1, 72)
	end
	return if raw ~= "" then raw else "Update worktree"
end

function git.pr_body(item: any, branch: string?): string
	if item and item.kind == "issue" and type(item.number) == "number" then
		return "Closes #" .. tostring(item.number)
	end
	if item and item.kind == "pr" and type(item.number) == "number" then
		return "Follow-up to #" .. tostring(item.number)
	end
	local clean = util.trim(string.gsub(tostring(branch or ""), "[\r\n]+", " "))
	if #clean > 120 then
		clean = string.sub(clean, 1, 120)
	end
	return "Branch: " .. (if clean ~= "" then clean else "work")
end

function git.flow_for_state(state: any, opts: any?): any
	local o = opts or {}
	if state and state.error and state.error ~= "" then
		return { kind = "unavailable", label = "Unavailable", hint = state.error, steps = {} }
	end
	if not state or not state.exists then
		return { kind = "unavailable", label = "Unavailable", hint = "Checkout not found", steps = {} }
	end
	if not state.isGit then
		return { kind = "unavailable", label = "Unavailable", hint = "Not a git checkout", steps = {} }
	end
	if not state.branch or state.branch == "" then
		return { kind = "unavailable", label = "Unavailable", hint = "Detached HEAD", steps = {} }
	end
	local pr = o.pr
	local can_pr = o.canPr ~= false
	local dirty = state.dirty == true
	local ahead = tonumber(state.ahead) or 0
	local unpushed = state.upstream == "" or ahead > 0
	if dirty then
		if pr or not can_pr then
			return { kind = "commit-push", label = "Commit & push", steps = { "commit", "push" } }
		end
		return { kind = "commit-push-pr", label = "Commit, push & PR", steps = { "commit", "push", "pr" } }
	end
	if pr then
		if unpushed then
			return { kind = "push", label = "Push", steps = { "push" } }
		end
		return {
			kind = "view-pr",
			label = if pr.number then "View PR #" .. tostring(pr.number) else "View PR",
			url = pr.url or "",
			steps = {},
		}
	end
	if unpushed then
		if not can_pr then
			return { kind = "push", label = "Push", steps = { "push" } }
		end
		return { kind = "push-pr", label = "Push & create PR", steps = { "push", "pr" } }
	end
	if not can_pr then
		return { kind = "unavailable", label = "Up to date", hint = "No GitHub PR available", steps = {} }
	end
	return { kind = "create-pr", label = "Create PR", steps = { "pr" } }
end

-- Runs the checkout flow steps for `action`; calls `cb(pr_url?, err?)`.
function git.run_flow(item: any, path: string, branch: string, state: any, action: any, cb: (string?, string?) -> ())
	local steps = if type(action and action.steps) == "table" then action.steps else {}
	if #steps == 0 then
		cb(nil, nil)
		return
	end
	if not util.branch_ok(branch) then
		cb(nil, "invalid branch: " .. string.sub(tostring(branch or ""), 1, 60))
		return
	end
	local title = git.commit_title(item, branch)
	local repo = tostring(item and item.repo or "")
	local pr_url = ""
	local index = 0

	local function next_step()
		index += 1
		local step = steps[index]
		if not step then
			cb(pr_url ~= "" and pr_url or nil, nil)
			return
		end
		local function fail(msg: string)
			cb(nil, msg)
		end
		if step == "commit" then
			run({ "git", "-C", path, "add", "-A" }, 60000, function(add: any)
				if add.spawn_error or add.timed_out or add.status ~= 0 then
					fail("git add failed: " .. err_text(add))
					return
				end
				run({ "git", "-C", path, "commit", "-m", title }, 60000, function(commit: any)
					if commit.spawn_error or commit.timed_out or commit.status ~= 0 then
						fail("git commit failed: " .. err_text(commit))
						return
					end
					next_step()
				end)
			end)
		elseif step == "push" then
			run({ "git", "-C", path, "push", "-u", "origin", branch }, 120000, function(push: any)
				if push.spawn_error or push.timed_out or push.status ~= 0 then
					fail("git push failed: " .. err_text(push))
					return
				end
				next_step()
			end)
		elseif step == "pr" then
			if not util.repo_ok(repo) then
				fail("invalid repository")
				return
			end
			local base = util.trim(tostring(state and state.base or item.baseRefName or ""))
			base = string.gsub(base, "^origin/", "")
			local args = {
				"pr", "create", "--repo", repo, "--head", branch,
				"--title", title, "--body", git.pr_body(item, branch),
			}
			if base ~= "" and util.branch_ok(base) then
				table.insert(args, "--base")
				table.insert(args, base)
			end
			gh.run(args, { timeout_ms = 60000 }, function(result: any)
				if result.spawn_error or result.timed_out or result.status ~= 0 then
					fail("gh pr create failed: " .. err_text(result))
					return
				end
				local url = string.match(tostring(result.stdout or ""), "https://github%.com/%S+")
				if url then
					pr_url = url
				end
				next_step()
			end)
		else
			fail("unknown flow step: " .. tostring(step))
		end
	end
	next_step()
end

return git
