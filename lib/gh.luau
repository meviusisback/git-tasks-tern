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
gh.MAX_BODY_CHARS = 16384
gh.MAX_LABELS = 30
gh.MAX_ASSIGNEES = 30
gh.MAX_REVIEWERS = 30
gh.MAX_CHECKS = 100
gh.LIST_CHUNK = 15

local LIST_CHUNK = gh.LIST_CHUNK
local ALLOWED_STATES: { [string]: boolean } = { OPEN = true, CLOSED = true, MERGED = true }

-- Listed as one aliased GraphQL query per chunk of repositories, so a poll
-- costs one request instead of two `gh` processes per repository. The list
-- only needs the rollup state, not every check context; full checks load with
-- the detail view.
local PR_GRAPHQL_FIELDS = [[
	number title state isDraft author { login } createdAt updatedAt
	labels(first: 10) { nodes { name } } url reviewDecision headRefName headRefOid baseRefName isCrossRepository
	commits(last: 1) { nodes { commit { statusCheckRollup { state } } } }
]]
local ISSUE_GRAPHQL_FIELDS = [[
	number title state author { login } createdAt updatedAt labels(first: 10) { nodes { name } } url
]]

local GH_ENV = {
	GH_PROMPT_DISABLED = "1",
	GH_NO_UPDATE_NOTIFIER = "1",
	NO_COLOR = "1",
}

local function safe_str(v: any, max: number?): string
	if type(v) ~= "string" then
		return ""
	end
	return util.safe_text(util.redact_secrets(v), max or 300)
end

local NON_RATE_GQL_TYPES: { [string]: boolean } = {
	NOT_FOUND = true,
	INSUFFICIENT_SCOPES = true,
	UNAUTHORIZED = true,
	UNPROCESSABLE = true,
	BAD_USER_INPUT = true,
}

local NON_RATE_TEXT = {
	"not found",
	"http 404",
	"could not resolve to a repository",
	"repository not found",
	"no such repository",
	"invalid repository",
}

local function is_rate_limit_text(text: any): boolean
	local lower = string.lower(tostring(text or ""))
	for _, phrase in NON_RATE_TEXT do
		if string.find(lower, phrase, 1, true) ~= nil then
			return false
		end
	end
	return string.find(lower, "rate limit", 1, true) ~= nil
		or string.find(lower, "rate limited", 1, true) ~= nil
		or string.find(lower, "http 429", 1, true) ~= nil
		or string.find(lower, "too many requests", 1, true) ~= nil
end

local function classify_problem(result: any): { kind: string, text: string, detail: string? }
	if result.spawn_error then
		return {
			kind = "missing",
			text = "Tern could not start the GitHub CLI.",
			detail = safe_str(result.spawn_error, 300),
		}
	end
	if result.timed_out then
		return { kind = "failed", text = "gh did not answer within 30 seconds." }
	end
	local err = tostring(result.stderr or "")
	if is_rate_limit_text(err) then
		return {
			kind = "rate_limit",
			text = "GitHub API rate limit reached.",
			detail = safe_str(util.first_lines(err, 6), 300),
		}
	end
	local auth = result.status == 4
		or string.find(err, "gh auth login", 1, true) ~= nil
		or string.find(err, "GH_TOKEN", 1, true) ~= nil
		or string.find(err, "HTTP 401", 1, true) ~= nil
		or string.find(err, "not logged into", 1, true) ~= nil
	if auth then
		return { kind = "auth", text = "The GitHub CLI is not signed in.", detail = safe_str(util.first_lines(err, 3), 300) }
	end
	return {
		kind = "failed",
		text = "gh exited with status " .. tostring(result.status) .. ".",
		detail = safe_str(util.first_lines(err, 6), 300),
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
		cb(nil, safe_str(result.spawn_error, 300))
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
		cb(nil, "gh printed invalid JSON: " .. safe_str(string.sub(text, 1, 120), 300))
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
		if #out >= gh.MAX_LABELS then
			break
		end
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
		if #out >= gh.MAX_CHECKS then
			break
		end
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
		headRefOid = safe_str(row.headRefOid, 80),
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

local function graphql_states(list_state: string): ({ string }, { string }?)
	if list_state == "all" then
		return { "OPEN", "CLOSED", "MERGED" }, { "OPEN", "CLOSED" }
	elseif list_state == "closed" or list_state == "merged" then
		return { "CLOSED", "MERGED" }, { "CLOSED" }
	elseif list_state == "changes" then
		return { "OPEN" }, nil
	end
	return { "OPEN" }, { "OPEN" }
end

local function state_list(states: { string }?): string?
	if type(states) ~= "table" or #states == 0 then
		return nil
	end
	for _, s in states do
		if type(s) ~= "string" or not ALLOWED_STATES[s] then
			return nil
		end
	end
	return table.concat(states, ", ")
end

local function graphql_list_query(repos: { string }, pr_states: { string }, issue_states: { string }?): string?
	local pr_state_list = state_list(pr_states)
	if not pr_state_list then
		return nil
	end
	local issue_state_list: string? = nil
	if issue_states then
		issue_state_list = state_list(issue_states)
		if not issue_state_list then
			return nil
		end
	end
	local parts: { string } = {}
	for i, repo in repos do
		if not util.repo_ok(repo) then
			return nil
		end
		local owner, name = string.match(repo, "^([A-Za-z0-9_.%-]+)/([A-Za-z0-9_.%-]+)$")
		if not owner or not name then
			return nil
		end
		local part = string.format(
			'r%d: repository(owner: "%s", name: "%s") { pullRequests(first: %d, states: [%s], orderBy: {field: UPDATED_AT, direction: DESC}) { nodes { %s } }',
			i - 1, owner, name, gh.LIMIT, pr_state_list, PR_GRAPHQL_FIELDS
		)
		if issue_states then
			part ..= string.format(
				' issues(first: %d, states: [%s], orderBy: {field: UPDATED_AT, direction: DESC}) { nodes { %s } }',
				gh.LIMIT, issue_state_list or "", ISSUE_GRAPHQL_FIELDS
			)
		end
		table.insert(parts, part .. " }")
	end
	return "query { " .. table.concat(parts, " ") .. " }"
end

local function rollup_checks(node: any): { { name: string, conclusion: string, status: string } }?
	local commits = type(node) == "table" and node.commits or nil
	local nodes = type(commits) == "table" and commits.nodes or nil
	local first = type(nodes) == "table" and nodes[1] or nil
	local commit = type(first) == "table" and first.commit or nil
	local rollup = type(commit) == "table" and commit.statusCheckRollup or nil
	local state = if type(rollup) == "table" then string.upper(safe_str(rollup.state, 40)) else ""
	if state == "" then
		return nil
	end
	return { { name = "checks", conclusion = state, status = string.lower(state) } }
end

local function graphql_row(node: any, kind: string): any
	local labels: { string } = {}
	if type(node.labels) == "table" and type(node.labels.nodes) == "table" then
		for _, l in node.labels.nodes do
			if type(l) == "table" then
				local name = safe_str(l.name, 100)
				if name ~= "" then
					table.insert(labels, name)
				end
			elseif type(l) == "string" then
				local name = safe_str(l, 100)
				if name ~= "" then
					table.insert(labels, name)
				end
			end
		end
	end
	local author = if type(node.author) == "table" then safe_str(node.author.login, 100) else safe_str(node.author, 100)
	local row: any = {
		number = tonumber(node.number),
		title = safe_str(node.title, 300),
		state = safe_str(node.state, 20),
		isDraft = node.isDraft == true,
		author = author,
		createdAt = safe_str(node.createdAt, 40),
		updatedAt = safe_str(node.updatedAt, 40),
		labels = labels,
		url = safe_str(node.url, 500),
	}
	if kind == "pr" then
		row.reviewDecision = safe_str(node.reviewDecision, 40)
		row.headRefName = safe_str(node.headRefName, 200)
		row.headRefOid = safe_str(node.headRefOid, 80)
		row.baseRefName = safe_str(node.baseRefName, 200)
		row.isCrossRepository = node.isCrossRepository == true
		row.statusCheckRollup = rollup_checks(node)
	end
	return row
end

local PROBLEM_RANK: { [string]: number } = { missing = 0, auth = 1, rate_limit = 2, failed = 3 }

-- Lists issues and PRs across `repos` for the given list state (`open`,
-- `all`, `closed` or `changes`). Calls `cb(items, warnings, fatal)`.
function gh.list_items(repos: { string }, list_state: string, cb: ({ any }, { string }, { kind: string, text: string, detail: string? }?) -> ()): ()
	if #repos == 0 then
		cb({}, {}, nil)
		return
	end
	local changes = list_state == "changes"
	local pr_states, issue_states = graphql_states(list_state)
	local slots: { { items: { any }, errors: { string } } } = {}
	for i = 1, #repos do
		slots[i] = { items = {}, errors = {} }
	end
	local failed_repos = 0
	local problem: { kind: string, text: string, detail: string? }? = nil
	local pending = 0
	local finished = false

	local function remember_problem(p: { kind: string, text: string, detail: string? })
		if not problem or (PROBLEM_RANK[p.kind] or 9) < (PROBLEM_RANK[problem.kind] or 9) then
			problem = p
		end
	end

	local function fail_repo(index: number, p: { kind: string, text: string, detail: string? })
		failed_repos += 1
		remember_problem(p)
		local msg = p.text
		if p.detail and p.detail ~= "" then
			msg ..= " (" .. safe_str(util.first_lines(p.detail, 1), 200) .. ")"
		end
		table.insert(slots[index].errors, msg)
	end

	local valid_entries: { { index: number, repo: string } } = {}
	for i, repo in ipairs(repos) do
		if util.repo_ok(repo) then
			table.insert(valid_entries, { index = i, repo = repo })
		else
			fail_repo(i, { kind = "failed", text = "Invalid repository name." })
		end
	end

	local function finish()
		if finished then
			return
		end
		finished = true
		if failed_repos >= #repos then
			local p = problem or { kind = "failed", text = "Could not load tasks." }
			cb({}, {}, { kind = p.kind, text = p.text, detail = p.detail })
			return
		end
		local items: { any } = {}
		local warnings: { string } = {}
		for i = 1, #repos do
			for _, it in slots[i].items do
				table.insert(items, it)
			end
			for _, err in slots[i].errors do
				table.insert(warnings, safe_str(repos[i], 200) .. ": " .. safe_str(err, 300))
			end
		end
		cb(items, warnings, nil)
	end

	local function maybe_done()
		pending -= 1
		if pending > 0 or finished then
			return
		end
		finish()
	end

	local function process_chunk(chunk: any, result: any)
		local chunk_indices = chunk.indices
		local chunk_repos = chunk.repos
		local raw = tostring(result.stdout or "")
		local parsed: any = nil
		if not result.spawn_error and not result.timed_out and util.trim(raw) ~= "" then
			local ok, data = pcall(tern.json.decode, raw)
			if ok then
				parsed = data
			end
		end
		local data = if type(parsed) == "table" and type(parsed.data) == "table" then parsed.data else nil
		local gql_errors: { any } = if type(parsed) == "table" and type(parsed.errors) == "table" then parsed.errors else {}
		local by_alias: { [string]: { message: string, rate_limited: boolean } } = {}
		local global_error: string? = nil
		local rate_limited = false
		for _, e in gql_errors do
			if type(e) == "table" then
				local msg = safe_str(e.message, 300)
				local kind = safe_str(e.type, 40)
				local non_rate_type = kind ~= "" and kind ~= "RATE_LIMITED" and NON_RATE_GQL_TYPES[kind] == true
				local is_rate = kind == "RATE_LIMITED" or ((not non_rate_type) and is_rate_limit_text(msg))
				if is_rate then
					rate_limited = true
				end
				local path = e.path
				local alias = if type(path) == "table" and type(path[1]) == "string" and string.match(path[1], "^r%d+$") ~= nil then path[1] else nil
				if alias then
					by_alias[alias] = { message = msg, rate_limited = is_rate }
				elseif msg ~= "" then
					global_error = msg
				end
			end
		end

		if result.spawn_error or result.timed_out or data == nil then
			local stderr = safe_str(result.stderr, 300)
			local p: { kind: string, text: string, detail: string? }
			if rate_limited or is_rate_limit_text(stderr) then
				p = {
					kind = "rate_limit",
					text = "GitHub API rate limit reached.",
					detail = safe_str(global_error or stderr, 300),
				}
			elseif result.status ~= 0 or result.spawn_error or result.timed_out then
				p = classify_problem(result)
			else
				p = {
					kind = "failed",
					text = "gh printed something other than task data.",
					detail = safe_str(global_error or (if parsed == nil then raw else stderr), 300),
				}
			end
			for _, idx in chunk_indices do
				fail_repo(idx, p)
			end
			return
		end

		for i, idx in chunk_indices do
			local alias = "r" .. tostring(i - 1)
			local node = data[alias]
			local alias_err = by_alias[alias]
			if type(node) == "table" then
				local slot = slots[idx]
				local prs = if type(node.pullRequests) == "table" and type(node.pullRequests.nodes) == "table" then node.pullRequests.nodes else {}
				for _, n in prs do
					if type(n) == "table" then
						local row = graphql_row(n, "pr")
						if not changes or string.upper(tostring(row.reviewDecision or "")) == "CHANGES_REQUESTED" then
							table.insert(slot.items, gh.normalize_row(chunk_repos[i], row, "pr"))
						end
					end
				end
				if issue_states then
					local issues = if type(node.issues) == "table" and type(node.issues.nodes) == "table" then node.issues.nodes else {}
					for _, n in issues do
						if type(n) == "table" then
							table.insert(slot.items, gh.normalize_row(chunk_repos[i], graphql_row(n, "issue"), "issue"))
						end
					end
				end
				if alias_err and alias_err.message ~= "" then
					table.insert(slot.errors, safe_str(util.first_lines(alias_err.message, 1), 200))
				end
			else
				local p: { kind: string, text: string, detail: string? }
				if alias_err then
					if alias_err.rate_limited then
						p = { kind = "rate_limit", text = "GitHub API rate limit reached.", detail = safe_str(alias_err.message, 300) }
					else
						p = { kind = "failed", text = "Could not load this repository.", detail = safe_str(alias_err.message, 300) }
					end
				elseif rate_limited then
					p = { kind = "rate_limit", text = "GitHub API rate limit reached.", detail = safe_str(global_error or "", 300) }
				else
					p = classify_problem(result)
					if p.kind == "failed" and result.status == 0 then
						p = { kind = "failed", text = "GitHub returned no data for this repository.", detail = safe_str(global_error or "", 300) }
					end
				end
				fail_repo(idx, p)
			end
		end
	end

	local chunks: { any } = {}
	for start = 1, #valid_entries, LIST_CHUNK do
		local chunk_indices: { number } = {}
		local chunk_repos: { string } = {}
		for i = start, math.min(start + LIST_CHUNK - 1, #valid_entries) do
			local entry = valid_entries[i]
			table.insert(chunk_indices, entry.index)
			table.insert(chunk_repos, entry.repo)
		end
		local query = graphql_list_query(chunk_repos, pr_states, issue_states)
		if query then
			table.insert(chunks, { indices = chunk_indices, repos = chunk_repos, query = query })
		else
			for _, idx in chunk_indices do
				fail_repo(idx, { kind = "failed", text = "Invalid repository query." })
			end
		end
	end
	pending = #chunks
	if pending == 0 then
		finish()
		return
	end
	for _, chunk in chunks do
		gh.run({ "api", "graphql", "-f", "query=" .. chunk.query }, nil, function(result: any)
			process_chunk(chunk, result)
			maybe_done()
		end)
	end
end

-- Asks GitHub when the GraphQL rate limit window resets (unix seconds), via
-- the uncounted REST rate_limit endpoint so backoff can wait for it.
function gh.rate_limit_reset(cb: (number?) -> ()): ()
	gh.run({ "api", "rate_limit" }, { timeout_ms = 10000 }, function(result: any)
		if result.spawn_error or result.timed_out or result.status ~= 0 then
			cb(nil)
			return
		end
		local ok, data = pcall(tern.json.decode, tostring(result.stdout or ""))
		if not ok or type(data) ~= "table" or type(data.resources) ~= "table" then
			cb(nil)
			return
		end
		local resources = data.resources
		local reset: number? = nil
		for _, key in { "graphql", "core" } do
			local res = resources[key]
			if type(res) == "table" and type(res.reset) == "number" and res.reset == res.reset and res.reset ~= math.huge and res.reset ~= -math.huge and res.reset > 0 then
				reset = res.reset
				break
			end
		end
		cb(reset)
	end)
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
		then "number,title,body,state,isDraft,author,createdAt,updatedAt,url,labels,assignees,comments,reviewDecision,statusCheckRollup,baseRefName,headRefName,headRefOid,isCrossRepository,mergeable,closedAt,reviewRequests"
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
					if #assignees >= gh.MAX_ASSIGNEES then
						break
					end
					local login = if type(a) == "string" then safe_str(a, 100) else (if type(a) == "table" then safe_str(a.login or a.name, 100) else "")
					if login ~= "" then
						table.insert(assignees, login)
					end
				end
			end
			local reviewers: { string } = {}
			if type(data.reviewRequests) == "table" then
				for _, r in data.reviewRequests do
					if #reviewers >= gh.MAX_REVIEWERS then
						break
					end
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
			local body = if type(data.body) == "string" then util.safe_text(data.body, true) else ""
			if #body > gh.MAX_BODY_CHARS then
				body = util.truncate_utf8(body, gh.MAX_BODY_CHARS - 3) .. "…"
			end
			local detail = {
				number = tonumber(data.number) or item.number,
				title = safe_str(data.title or item.title, 300),
				body = body,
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
				headRefOid = safe_str(data.headRefOid or item.headRefOid, 80),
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
			cb(safe_str(result.spawn_error, 300))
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

local function latest_pr_row(data: any): any
	if type(data) ~= "table" then
		return nil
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
	return best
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
			local best = latest_pr_row(data)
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

-- Branch PR with the fields the branch panel shows. Unlike pr_for_branch,
-- reports gh failures as the second callback argument.
function gh.pr_summary_for_branch(repo: string, branch: string, cb: (any, string?) -> ()): ()
	if not util.repo_ok(repo) or not util.branch_ok(branch) then
		cb(nil, "invalid repository or branch")
		return
	end
	gh.run({
		"pr", "list", "--repo", repo, "--head", branch,
		"--state", "all", "--limit", "10",
		"--json", "number,url,title,state,isDraft,baseRefName,headRefName,headRefOid,mergeable,reviewDecision,statusCheckRollup,updatedAt,createdAt",
	}, nil, function(result: any)
		gh_json(result, function(data: any, err: string?)
			if err then
				cb(nil, err)
				return
			end
			local best = latest_pr_row(data)
			if not best then
				cb(nil, nil)
				return
			end
			local number = tonumber(best.number)
			if not number or number <= 0 or number > 1000000000 or number ~= math.floor(number) then
				cb(nil, "unexpected pull request number")
				return
			end
			local checks = normalize_checks(best.statusCheckRollup)
			cb({
				number = number,
				url = safe_str(best.url, 500),
				title = safe_str(best.title, 300),
				state = string.upper(safe_str(best.state or "OPEN", 20)),
				isDraft = best.isDraft == true,
				baseRefName = safe_str(best.baseRefName, 200),
				headRefName = safe_str(best.headRefName, 200),
				headRefOid = safe_str(best.headRefOid, 80),
				mergeable = string.upper(safe_str(best.mergeable, 20)),
				reviewDecision = string.upper(safe_str(best.reviewDecision, 40)),
				statusCheckRollup = checks,
				checks = checks,
				updatedAt = safe_str(best.updatedAt, 40),
				createdAt = safe_str(best.createdAt, 40),
			}, nil)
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
