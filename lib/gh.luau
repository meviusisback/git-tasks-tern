-- GitHub CLI access for the host half. Runs `gh` with argument vectors (no
-- shell interpolation), parses JSON, and normalizes rows and details.

local util = require("./util")

local gh = {}

local GH_CANDIDATES = {
	"gh",
	"/opt/homebrew/bin/gh",
	"/usr/local/bin/gh",
	"/home/linuxbrew/.linuxbrew/bin/gh",
	"/usr/bin/gh",
}

-- `GIT_TASKS_GH` pins an explicit gh executable (useful for testing or a
-- non-standard install); otherwise PATH and the usual install locations are
-- tried in order.
local function gh_candidates(): { string }
	local override = tern.getenv("GIT_TASKS_GH")
	if override and override ~= "" then
		local out = { override }
		for _, c in GH_CANDIDATES do
			table.insert(out, c)
		end
		return out
	end
	return GH_CANDIDATES
end

gh.LIMIT = 30
gh.TIMEOUT_MS = 30000
gh.CLONE_TIMEOUT_MS = 120000
gh.MAX_COMMENTS = 30
gh.MAX_COMMENT_CHARS = 4000

local PR_FIELDS =
	"number,title,state,isDraft,author,createdAt,updatedAt,labels,url,reviewDecision,statusCheckRollup,headRefName,baseRefName,isCrossRepository"
local ISSUE_FIELDS = "number,title,state,author,createdAt,updatedAt,labels,url"

local GH_ENV = {
	GH_PROMPT_DISABLED = "1",
	GH_NO_UPDATE_NOTIFIER = "1",
	NO_COLOR = "1",
}

local function safe_str(v: any, max: number?): string
	if type(v) ~= "string" then
		return ""
	end
	return util.safe_text(v, max or 300)
end

local function classify_problem(result: any): { kind: string, text: string, detail: string? }
	if result.spawn_error then
		return {
			kind = "missing",
			text = "Tern could not start the GitHub CLI.",
			detail = tostring(result.spawn_error),
		}
	end
	if result.timed_out then
		return { kind = "failed", text = "gh did not answer within 30 seconds." }
	end
	local err = tostring(result.stderr or "")
	local auth = result.status == 4
		or string.find(err, "gh auth login", 1, true) ~= nil
		or string.find(err, "GH_TOKEN", 1, true) ~= nil
		or string.find(err, "HTTP 401", 1, true) ~= nil
		or string.find(err, "not logged into", 1, true) ~= nil
	if auth then
		return { kind = "auth", text = "The GitHub CLI is not signed in.", detail = util.safe_text(util.first_lines(err, 3)) }
	end
	return {
		kind = "failed",
		text = "gh exited with status " .. tostring(result.status) .. ".",
		detail = util.safe_text(util.first_lines(err, 6)),
	}
end

-- Runs gh with `args`, trying each place it may be installed. Calls `cb`
-- with `{status, stdout, stderr, timed_out, spawn_error?}` exactly once.
function gh.run(args: { string }, opts: { timeout_ms: number? }?, cb: (any) -> ()): ()
	local called = false
	local last_error = "gh is not on this machine's PATH"
	local function finish(result: any)
		if called then
			return
		end
		called = true
		cb(result)
	end
	for _, exe in gh_candidates() do
		if exe == "gh" or tern.fs.exists(exe) then
			local argv: { string } = { exe }
			for _, a in args do
				table.insert(argv, a)
			end
			local ok, err = pcall(function()
				tern.process.run(argv, {
					timeout_ms = opts and opts.timeout_ms or gh.TIMEOUT_MS,
					env = GH_ENV,
				}, function(result: any)
					finish(result)
				end)
			end)
			if ok then
				return
			end
			last_error = tostring(err)
		end
	end
	finish({ status = -1, stdout = "", stderr = "", timed_out = false, spawn_error = last_error })
end

local function gh_json(result: any, cb: (any, string?) -> ())
	if result.spawn_error then
		cb(nil, tostring(result.spawn_error))
		return
	end
	if result.timed_out then
		cb(nil, "gh timed out")
		return
	end
	if result.status ~= 0 then
		local p = classify_problem(result)
		local msg = p.text
		if p.detail and p.detail ~= "" then
			msg ..= " " .. p.detail
		end
		cb(nil, msg)
		return
	end
	local text = tostring(result.stdout or "")
	if util.trim(text) == "" then
		cb(nil, nil)
		return
	end
	local ok, data = pcall(tern.json.decode, text)
	if not ok then
		cb(nil, "gh printed invalid JSON: " .. util.safe_text(string.sub(text, 1, 120)))
		return
	end
	cb(data, nil)
end

local function label_names(labels: any): { string }
	local out: { string } = {}
	if type(labels) ~= "table" then
		return out
	end
	for _, l in labels do
		local raw_name = if type(l) == "string" then l else (if type(l) == "table" then (l.name or l.title) else nil)
		local name = safe_str(raw_name, 100)
		if name ~= "" then
			table.insert(out, name)
		end
	end
	return out
end

local function normalize_checks(checks: any): { { name: string, conclusion: string, status: string } }
	local out: { { name: string, conclusion: string, status: string } } = {}
	if type(checks) ~= "table" then
		return out
	end
	for _, c in checks do
		if type(c) == "table" then
			local conclusion = string.upper(safe_str(c.conclusion or c.state or c.status or "", 40))
			local status = string.lower(safe_str(c.status or "", 40))
			local name = safe_str(c.name or c.context or "check", 100)
			name = util.neutralize_untrusted(name, 100)
			table.insert(out, { name = if name ~= "" then name else "check", conclusion = conclusion, status = status })
		end
	end
	return out
end

function gh.normalize_row(repo: string, row: any, kind: string): any
	local labels = label_names(row.labels)
	local author = if type(row.author) == "table" then safe_str(row.author.login, 100) else safe_str(row.author, 100)
	local checks = normalize_checks(row.statusCheckRollup)
	return {
		kind = kind,
		repo = safe_str(repo, 200),
		number = tonumber(row.number) or 0,
		title = safe_str(row.title, 300),
		state = string.upper(safe_str(row.state, 20)),
		isDraft = row.isDraft == true or row.draft == true,
		author = author,
		createdAt = safe_str(row.createdAt or row.created_at, 40),
		updatedAt = safe_str(row.updatedAt or row.updated_at, 40),
		labels = labels,
		url = safe_str(row.url or row.html_url, 500),
		reviewDecision = safe_str(row.reviewDecision, 40),
		statusCheckRollup = checks,
		checks = checks,
		headRefName = safe_str(row.headRefName, 200),
		baseRefName = safe_str(row.baseRefName, 200),
		isCrossRepository = row.isCrossRepository == true,
	}
end

function gh.gh_state_param(state: string): string
	if state == "all" then
		return "all"
	elseif state == "closed" or state == "merged" then
		return "closed"
	end
	return "open"
end

-- Lists issues and PRs across `repos` for the given list state (`open`,
-- `all`, `closed` or `changes`). Calls `cb(items, warnings, fatal)`.
function gh.list_items(repos: { string }, list_state: string, cb: ({ any }, { string }, { kind: string, text: string, detail: string? }?) -> ()): ()
	if #repos == 0 then
		cb({}, {}, nil)
		return
	end
	local changes = list_state == "changes"
	local state = gh.gh_state_param(list_state)
	local slots: { { items: { any }, errors: { string } } } = {}
	for i = 1, #repos do
		slots[i] = { items = {}, errors = {} }
	end
	local remaining = 0
	local finished = false

	-- Track per-task failure kinds so an all-failed load reports the cause.
	local task_total = 0
	local task_failed = 0
	local problem_kind: string? = nil
	local problem_text: string? = nil
	local problem_detail: string? = nil

	local function maybe_done()
		remaining -= 1
		if remaining > 0 then
			return
		end
		if task_total > 0 and task_failed == task_total then
			cb({}, {}, {
				kind = problem_kind or "failed",
				text = problem_text or "Could not load tasks.",
				detail = problem_detail,
			})
			return
		end
		if finished then
			return
		end
		finished = true
		local items: { any } = {}
		local warnings: { string } = {}
		for i in ipairs(repos) do
			for _, it in slots[i].items do
				table.insert(items, it)
			end
			for _, err in slots[i].errors do
				table.insert(warnings, repos[i] .. ": " .. err)
			end
		end
		cb(items, warnings, nil)
	end

	local function record_failure(result: any, slot: any, repo: string, kind: string)
		local p = classify_problem(result)
		-- Repositories with GitHub Issues disabled are expected to reject
		-- `gh issue list`; that is not a task-list warning.
		if kind == "issue" and p.kind == "failed" and string.find(string.lower(tostring(p.detail or "")), "disabled issues", 1, true) then
			return
		end
		task_failed += 1
		if not problem_kind or (p.kind == "missing" or p.kind == "auth") then
			problem_kind, problem_text, problem_detail = p.kind, p.text, p.detail
		end
		local msg = p.text
		if p.detail and p.detail ~= "" then
			msg ..= " (" .. util.first_lines(p.detail, 1) .. ")"
		end
		table.insert(slot.errors, msg)
	end

	local function add_task(repo_index: number, args: { string }, kind: string)
		task_total += 1
		remaining += 1
		local repo = repos[repo_index]
		gh.run(args, nil, function(result: any)
			local slot = slots[repo_index]
			if result.spawn_error or result.timed_out or result.status ~= 0 then
				record_failure(result, slot, repo, kind)
			else
				local ok, data = pcall(tern.json.decode, tostring(result.stdout or ""))
				if not ok or type(data) ~= "table" then
					task_failed += 1
					if not problem_kind then
						problem_kind = "failed"
						problem_text = "gh printed something other than a list of " .. kind .. "s."
						problem_detail = util.safe_text(util.first_lines(tostring(result.stdout or ""), 4))
					end
					table.insert(slot.errors, "unexpected gh output")
				else
					for _, row in data do
						local it = gh.normalize_row(repo, row, kind)
						if changes then
							it.reviewDecision = "CHANGES_REQUESTED"
						end
						if kind == "pr" then
							-- gh uses uppercase states already; keep them canonical.
							it.state = string.upper(it.state)
						end
						table.insert(slot.items, it)
					end
				end
			end
			maybe_done()
		end)
	end

	for i, repo in repos do
		if changes then
			local args = {
				"pr", "list", "--repo", repo,
				"--search", "review:changes-requested",
				"--state", "open",
				"--limit", tostring(gh.LIMIT),
				"--json", PR_FIELDS,
			}
			add_task(i, args, "pr")
		else
			local pr_args = {
				"pr", "list", "--repo", repo,
				"--state", state,
				"--limit", tostring(gh.LIMIT),
				"--json", PR_FIELDS,
			}
			local issue_args = {
				"issue", "list", "--repo", repo,
				"--state", state,
				"--limit", tostring(gh.LIMIT),
				"--json", ISSUE_FIELDS,
			}
			add_task(i, pr_args, "pr")
			add_task(i, issue_args, "issue")
		end
	end
end

function gh.list_user_repos(limit: number?, cb: ({ { repo: string, private: boolean, updatedAt: string } }, string?) -> ()): ()
	local lim = tostring(limit or 100)
	gh.run({ "repo", "list", "--limit", lim, "--json", "nameWithOwner,isPrivate,updatedAt" }, nil, function(result: any)
		gh_json(result, function(data: any, err: string?)
			if err then
				cb({}, err)
				return
			end
			local out: { { repo: string, private: boolean, updatedAt: string } } = {}
			if type(data) == "table" then
				for _, r in data do
					if type(r) == "table" and type(r.nameWithOwner) == "string" then
						local repo = safe_str(r.nameWithOwner, 200)
						if util.repo_ok(repo) then
							table.insert(out, {
								repo = repo,
								private = r.isPrivate == true,
								updatedAt = safe_str(r.updatedAt, 40),
							})
						end
					end
				end
			end
			cb(out, nil)
		end)
	end)
end

-- Fetches one issue or PR with its body, comments, labels and checks.
function gh.view_item(item: any, cb: (any, string?) -> ()): ()
	if not util.repo_ok(item and item.repo) or type(item and item.number) ~= "number" then
		cb(nil, "invalid item")
		return
	end
	local entity = if item.kind == "pr" then "pr" else "issue"
	local fields = if item.kind == "pr"
		then "number,title,body,state,isDraft,author,createdAt,updatedAt,url,labels,assignees,comments,reviewDecision,statusCheckRollup,baseRefName,headRefName,isCrossRepository,mergeable,closedAt,reviewRequests"
		else "number,title,body,state,author,createdAt,updatedAt,url,labels,assignees,comments,closedAt"
	local args = {
		entity, "view", tostring(item.number), "--repo", item.repo,
		"--json", fields,
	}
	gh.run(args, { timeout_ms = 45000 }, function(result: any)
		gh_json(result, function(data: any, err: string?)
			if err then
				cb(nil, err)
				return
			end
			if type(data) ~= "table" then
				cb(nil, "gh returned no detail")
				return
			end
			local labels = label_names(data.labels)
			local assignees: { string } = {}
			if type(data.assignees) == "table" then
				for _, a in data.assignees do
					local login = if type(a) == "string" then safe_str(a, 100) else (if type(a) == "table" then safe_str(a.login or a.name, 100) else "")
					if login ~= "" then
						table.insert(assignees, login)
					end
				end
			end
			local reviewers: { string } = {}
			if type(data.reviewRequests) == "table" then
				for _, r in data.reviewRequests do
					local login = if type(r) == "table" then safe_str((r.requestedReviewer and r.requestedReviewer.login) or r.login or r.name, 100) else ""
					if login ~= "" then
						table.insert(reviewers, login)
					end
				end
			end
			local comments: { { author: string, body: string, createdAt: string } } = {}
			if type(data.comments) == "table" then
				for _, c in data.comments do
					if #comments >= gh.MAX_COMMENTS then
						break
					end
					if type(c) == "table" then
						local author = if type(c.author) == "table" then safe_str(c.author.login, 100) else safe_str(c.author, 100)
						local body = util.safe_text(if type(c.body) == "string" then c.body else "", true)
						if #body > gh.MAX_COMMENT_CHARS then
							body = util.truncate_utf8(body, gh.MAX_COMMENT_CHARS - 3) .. "…"
						end
						table.insert(comments, {
							author = author,
							body = body,
							createdAt = safe_str(c.createdAt or c.created_at, 40),
						})
					end
				end
			end
			local author = if type(data.author) == "table" then safe_str(data.author.login, 100) else safe_str(data.author, 100)
			local detail = {
				number = tonumber(data.number) or item.number,
				title = safe_str(data.title or item.title, 300),
				body = if type(data.body) == "string" then data.body else "",
				state = string.upper(safe_str(data.state or item.state, 20)),
				isDraft = data.isDraft == true,
				author = author,
				createdAt = safe_str(data.createdAt, 40),
				updatedAt = safe_str(data.updatedAt, 40),
				url = safe_str(data.url or item.url, 500),
				labels = labels,
				assignees = assignees,
				reviewers = reviewers,
				comments = comments,
				reviewDecision = safe_str(data.reviewDecision or item.reviewDecision, 40),
				checks = normalize_checks(data.statusCheckRollup),
				baseRefName = safe_str(data.baseRefName or item.baseRefName, 200),
				headRefName = safe_str(data.headRefName or item.headRefName, 200),
				isCrossRepository = data.isCrossRepository == true or item.isCrossRepository == true,
				mergeable = string.upper(safe_str(data.mergeable, 20)),
				closedAt = safe_str(data.closedAt, 40),
			}
			cb(detail, nil)
		end)
	end)
end

local function action_result(cb: (string?) -> ()): (any) -> ()
	return function(result: any)
		if result.spawn_error then
			cb(tostring(result.spawn_error))
			return
		end
		if result.timed_out then
			cb("gh timed out")
			return
		end
		if result.status ~= 0 then
			local p = classify_problem(result)
			local msg = p.text
			if p.detail and p.detail ~= "" then
				msg ..= " " .. p.detail
			end
			cb(msg)
			return
		end
		cb(nil)
	end
end

function gh.action(item: any, args: { string }, cb: (string?) -> ()): ()
	gh.run(args, { timeout_ms = 45000 }, action_result(cb))
end

local function valid_item(item: any): boolean
	return util.repo_ok(item and item.repo) and type(item and item.number) == "number" and item.number > 0 and item.number == math.floor(item.number)
end

function gh.close_item(item: any, reopen: boolean, cb: (string?) -> ()): ()
	if not valid_item(item) then
		cb("invalid item")
		return
	end
	local entity = if item.kind == "pr" then "pr" else "issue"
	gh.action(item, { entity, if reopen then "reopen" else "close", tostring(item.number), "--repo", item.repo }, cb)
end

function gh.approve_pr(item: any, cb: (string?) -> ()): ()
	if not valid_item(item) or item.kind ~= "pr" then
		cb("only pull requests can be approved")
		return
	end
	gh.action(item, { "pr", "review", tostring(item.number), "--repo", item.repo, "--approve" }, cb)
end

function gh.merge_pr(item: any, method: string, cb: (string?) -> ()): ()
	if method ~= "merge" and method ~= "squash" and method ~= "rebase" then
		cb("unsupported merge method: " .. tostring(method))
		return
	end
	if not valid_item(item) or item.kind ~= "pr" then
		cb("only pull requests can be merged")
		return
	end
	gh.action(item, { "pr", "merge", tostring(item.number), "--repo", item.repo, "--" .. method }, cb)
end

function gh.comment(item: any, body: string, cb: (string?) -> ()): ()
	local text = util.trim(body)
	if text == "" then
		cb("empty comment")
		return
	end
	if #text > 60000 then
		cb("comment is too long")
		return
	end
	if not valid_item(item) then
		cb("invalid item")
		return
	end
	local entity = if item.kind == "pr" then "pr" else "issue"
	gh.action(item, { entity, "comment", tostring(item.number), "--repo", item.repo, "--body", text }, cb)
end

function gh.pr_for_branch(repo: string, branch: string, cb: (any) -> ()): ()
	if not util.repo_ok(repo) or not util.branch_ok(branch) then
		cb(nil)
		return
	end
	gh.run({
		"pr", "list", "--repo", repo, "--head", branch,
		"--state", "all", "--limit", "10",
		"--json", "number,url,title,state,updatedAt,createdAt",
	}, nil, function(result: any)
		gh_json(result, function(data: any, err: string?)
			if err or type(data) ~= "table" then
				cb(nil)
				return
			end
			local best: any = nil
			local best_key = ""
			for _, row in data do
				if type(row) == "table" and type(row.number) == "number" then
					local updated = tostring(row.updatedAt or row.createdAt or "")
					local key = string.format("%s:%012d", updated, tonumber(row.number) or 0)
					if best == nil or key > best_key then
						best = row
						best_key = key
					end
				end
			end
			if best then
				cb({
					number = best.number,
					url = safe_str(best.url, 500),
					title = safe_str(best.title, 300),
					state = string.upper(safe_str(best.state or "OPEN", 20)),
				})
			else
				cb(nil)
			end
		end)
	end)
end

function gh.repo_view(repo: string, cb: (boolean, string?) -> ()): ()
	if not util.repo_ok(repo) then
		cb(false, "invalid repository")
		return
	end
	gh.action({ repo = repo }, { "repo", "view", repo, "--json", "nameWithOwner" }, function(err: string?)
		cb(err == nil, err)
	end)
end

function gh.clone_repo(repo: string, dest: string, cb: (string?) -> ()): ()
	if not util.repo_ok(repo) then
		cb("invalid repository")
		return
	end
	gh.run({ "repo", "clone", repo, dest }, { timeout_ms = gh.CLONE_TIMEOUT_MS }, action_result(cb))
end

function gh.pr_list_branch(repo: string, branch: string, cb: (any) -> ()): ()
	gh.pr_for_branch(repo, branch, cb)
end

return gh
