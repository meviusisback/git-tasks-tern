-- Focused deterministic tests for: no loading bar, sanitized item cache,
-- GraphQL batching/rate-limit backoff, and fetch deduplication.
-- Run: bash tests/run_silent_cache_tests.sh [name-filter]

local sources = TEST_SOURCES
if type(sources) ~= "table" or type(sources.modules) ~= "table" then
	error("run via bash tests/run_silent_cache_tests.sh (TEST_SOURCES missing)")
end

local module_cache: { [string]: any } = {}
local function module_require(name: string): any
	local key = string.match(name, "([^/]+)$") or name
	if module_cache[key] ~= nil then
		return module_cache[key]
	end
	local src = sources.modules[key]
	if type(src) ~= "string" then
		error("test loader: unknown module " .. tostring(name))
	end
	local chunk, err = loadstring(src, "@" .. key .. ".luau")
	if not chunk then
		error("test loader compile " .. key .. ": " .. tostring(err))
	end
	local result = chunk()
	module_cache[key] = result
	return result
end
require = module_require

local BIDI = utf8.char(0x202E)
local ZERO_WIDTH = utf8.char(0x200B)
local BOM = utf8.char(0xFEFF)
local ESC = string.char(0x1B)

local passed, failed = 0, 0
local failures: { string } = {}

local function check(name: string, cond: boolean, detail: string?)
	if cond then
		passed += 1
	else
		failed += 1
		local msg = name .. (if detail then ": " .. detail else "")
		table.insert(failures, msg)
		print("FAIL " .. msg)
	end
end

local function eq(name: string, got: any, want: any)
	check(name, got == want, "got=" .. string.format("%q", tostring(got)) .. " want=" .. string.format("%q", tostring(want)))
end

local function has(name: string, hay: string, needle: string)
	check(name, string.find(tostring(hay), needle, 1, true) ~= nil, "missing " .. string.format("%q", needle) .. " in " .. string.format("%q", tostring(hay)))
end

local function lacks(name: string, hay: string, needle: string)
	check(name, string.find(tostring(hay), needle, 1, true) == nil, "unexpected " .. string.format("%q", needle) .. " in " .. string.format("%q", tostring(hay)))
end

local function valid_utf8(s: string): boolean
	return utf8.len(s) ~= nil
end

local tests: { { name: string, fn: () -> () } } = {}
local function test(name: string, fn: () -> ())
	table.insert(tests, { name = name, fn = fn })
end

-- ---------------------------------------------------------------------------
-- Minimal fake Tern runtime + UI tree mock
-- ---------------------------------------------------------------------------

local function make_ui()
	local ui: any = {}
	local function node(kind: string, props: any, children: any)
		return { kind = kind, p = props or {}, children = children }
	end
	function ui.node(kind: string, props: any, children: any)
		return node(kind, props, children)
	end
	function ui.span(text: any, tone: any)
		return { kind = "span", text = tostring(text or ""), tone = tone }
	end
	function ui.text(children: any, props: any)
		return { kind = "text", children = children or {}, p = props or {} }
	end
	function ui.md(text: any, opts: any)
		return { kind = "md", text = tostring(text or ""), p = opts or {} }
	end
	function ui.code(text: any)
		return { kind = "code", text = tostring(text or "") }
	end
	function ui.button(label: any, props: any)
		return { kind = "button", label = tostring(label or ""), p = props or {} }
	end
	function ui.card(head: any, children: any, props: any)
		return { kind = "card", head = head, children = children or {}, p = props or {} }
	end
	function ui.row(children: any, props: any)
		return { kind = "row", children = children or {}, p = props or {} }
	end
	function ui.col(children: any, props: any)
		return { kind = "col", children = children or {}, p = props or {} }
	end
	function ui.badge(label: any, tone: any)
		return { kind = "badge", label = tostring(label or ""), tone = tone }
	end
	function ui.input(props: any)
		return { kind = "input", p = props or {} }
	end
	function ui.select(props: any)
		return { kind = "select", p = props or {} }
	end
	function ui.switch(props: any)
		return { kind = "switch", p = props or {} }
	end
	function ui.list(props: any, children: any)
		return { kind = "list", p = props or {}, children = children or {} }
	end
	function ui.progress(value: any, text: any)
		return { kind = "progress", text = tostring(text or ""), value = value }
	end
	function ui.kv(rows: any)
		return { kind = "kv", rows = rows or {} }
	end
	function ui.lines(lines: any)
		return { kind = "lines", children = lines or {} }
	end
	return ui
end

local function tree_walk(value: any, on_kind: ((string) -> ())?, on_text: ((string) -> ())?, seen: { [any]: boolean }?): ()
	local visited = seen or {}
	if type(value) == "string" then
		if on_text then
			on_text(value)
		end
		return
	end
	if type(value) ~= "table" then
		return
	end
	if visited[value] then
		return
	end
	visited[value] = true
	if type(value.kind) == "string" and on_kind then
		on_kind(value.kind)
	end
	for k, v in pairs(value) do
		if k ~= "kind" then
			tree_walk(v, on_kind, on_text, visited)
		end
	end
end

local function tree_has_text(tree: any, needle: string): boolean
	local found = false
	tree_walk(tree, nil, function(s: string)
		if string.find(s, needle, 1, true) ~= nil then
			found = true
		end
	end)
	return found
end

local function tree_has_kind(tree: any, kind: string): boolean
	local found = false
	tree_walk(tree, function(k: string)
		if k == kind then
			found = true
		end
	end, nil)
	return found
end

local function make_env()
	local env: any = {
		kv = {},
		writes = {},
		timers = {},
		calls = {},
		renders = 0,
		toasts = {},
		opened = {},
		panes = { { pane = 77 } },
		exists = false,
		json_table = {},
		frames = {},
		process_opts = {},
	}
	env.ui = make_ui()
	local function timer(ms: number, cb: () -> ())
		local t: any = { cb = cb, ms = ms, cancelled = false }
		function t.cancel()
			t.cancelled = true
		end
		table.insert(env.timers, t)
		return t
	end
	env.tern = {
		ui = env.ui,
		kv = {
			get = function(k: string)
				return env.kv[k]
			end,
			set = function(k: string, v: any)
				env.kv[k] = v
				env.writes[k] = (env.writes[k] or 0) + 1
			end,
		},
		json = {
			null = "null",
			array = function(t: any)
				return t
			end,
			decode = function(raw: any)
				if env.decode_error then
					error("invalid json")
				end
				if env.decode_fn then
					return env.decode_fn(raw)
				end
				return env.json_table
			end,
		},
		chrome = {
			widget = function() end,
			refresh = function()
				env.chrome_refresh = (env.chrome_refresh or 0) + 1
			end,
		},
		on = function() end,
		block = {
			define = function(id: any, def: any)
				env.blocks = env.blocks or {}
				env.blocks[id] = def
				if id == "tasks" then
					env.def = def
				end
			end,
		},
		pane = {
			list = function()
				return env.panes
			end,
		},
		timer = timer,
		getenv = function(name: string)
			return env.getenv_map and env.getenv_map[name] or nil
		end,
		fs = {
			exists = function(path: string)
				env.fs_exists_calls = (env.fs_exists_calls or 0) + 1
				if env.fs_exists and path then
					return env.fs_exists[path] == true
				end
				return env.exists
			end,
			list = function(path: string)
				return (env.fs_lists and env.fs_lists[path]) or {}
			end,
			read = function(path: string, _max: number?)
				env.fs_read_calls = (env.fs_read_calls or 0) + 1
				if env.fs_read_errors and path and env.fs_read_errors[path] then
					error(env.fs_read_errors[path])
				end
				if env.fs_reads and path and env.fs_reads[path] ~= nil then
					return env.fs_reads[path]
				end
				return env.read_default or ""
			end,
			write = function(path: string, text: string)
				env.fs_reads = env.fs_reads or {}
				env.fs_reads[path] = text
				env.fs_exists = env.fs_exists or {}
				env.fs_exists[path] = true
			end,
			mkdir = function(path: string)
				table.insert(env.opened, path)
			end,
			remove = function()
			end,
		},
		process = {
			run = function(argv: { string }, opts: any, cb: (any) -> ())
				table.insert(env.calls, argv)
				table.insert(env.process_opts, opts)
				if env.process_handler then
					env.process_handler(argv, opts, cb)
				else
					cb({ status = 0, stdout = "", stderr = "", timed_out = false })
				end
			end,
		},
		sha256 = function(s: any)
			local text = tostring(s or "")
			local h = 2166136261
			for i = 1, #text do
				h = (h * 33 + string.byte(text, i)) % 4294967296
			end
			return string.format("%08x", h) .. string.rep("0", 56)
		end,
		now = function()
			return os.time()
		end,
	}
	env.cx = {
		pane = 77,
		cols = 120,
		rows = 40,
		render = function()
			env.renders += 1
		end,
		frame = function(_, ops: any)
			table.insert(env.frames, ops)
		end,
		toast = function(_, tone: string, title: string, detail: any)
			table.insert(env.toasts, { tone = tone, title = title, detail = detail })
		end,
		open = function(_, target: string)
			table.insert(env.opened, target)
		end,
		copy = function() end,
	}
	return env
end

local function use_env(env: any)
	tern = env.tern
	return env
end

-- Boot modules once with a valid fake tern global.
local boot_env = make_env()
use_env(boot_env)
local util = require("util")
local gh = require("gh")
local worktree = require("worktree")
local views = require("views")
local host_chunk, host_err = loadstring(sources.host, "@host.luau")
assert(host_chunk, tostring(host_err))
host_chunk()
assert(boot_env.def ~= nil, "host block definition missing")
local host_def = boot_env.def

local function new_host(env: any, saved: any?): any
	use_env(env)
	local state = host_def.init(env.cx, {}, saved or nil)
	state.cx = env.cx
	return state
end

local function new_start_host(env: any): any
	use_env(env)
	local state = host_def.init(env.cx, { "start" }, nil)
	state.cx = env.cx
	return state
end

local function empty_process(env: any)
	return function(argv, _, cb)
		local q = query_arg(argv)
		if q then
			env.json_table = graphql_response_for(q)
			cb({ status = 0, stdout = "{}", stderr = "", timed_out = false })
			return
		end
		if argv[1] == "gh" then
			env.json_table = {}
		end
		cb({ status = 0, stdout = "", stderr = "", timed_out = false })
	end
end

local function find_node(node: any, key: string): any
	if type(node) ~= "table" then
		return nil
	end
	if type(node.p) == "table" and node.p.key == key then
		return node
	end
	for _, v in pairs(node) do
		if type(v) == "table" then
			local found = find_node(v, key)
			if found then
				return found
			end
		end
	end
	return nil
end

-- ---------------------------------------------------------------------------
-- Shared helpers
-- ---------------------------------------------------------------------------

local function make_api_item(repo: string, number: number, title: string, opts: any?): any
	local o = opts or {}
	local kind = o.kind or "pr"
	local row: any = {
		number = number,
		title = title,
		state = o.state or "OPEN",
		isDraft = o.isDraft == true,
		author = { login = o.author or "alice" },
		createdAt = o.createdAt or "2025-01-01T00:00:00Z",
		updatedAt = o.updatedAt or "2025-01-01T00:00:00Z",
		labels = o.labels or { { name = "bug" } },
		url = o.url or ("https://github.com/" .. repo .. "/pull/" .. tostring(number)),
		reviewDecision = o.reviewDecision or "",
		headRefName = o.headRefName or "feat/x",
		baseRefName = o.baseRefName or "main",
		isCrossRepository = false,
		statusCheckRollup = o.checks or { { name = "ci", conclusion = "SUCCESS", status = "COMPLETED" } },
	}
	return gh.normalize_row(repo, row, kind)
end

local function make_raw_detail(repo: string, number: number, title: string): any
	return {
		number = number,
		title = title,
		body = "",
		state = "OPEN",
		isDraft = false,
		author = { login = "alice" },
		createdAt = "2025-01-01T00:00:00Z",
		updatedAt = "2025-01-01T02:00:00Z",
		url = "https://github.com/" .. repo .. "/pull/" .. tostring(number),
		labels = {},
		assignees = {},
		comments = {},
		reviewDecision = "",
		statusCheckRollup = {},
		baseRefName = "main",
		headRefName = "feat/x",
		isCrossRepository = false,
		mergeable = "MERGEABLE",
		closedAt = "",
		reviewRequests = {},
	}
end

local function make_worktree_item(path: string, repo: string, display: string): any
	local meta = worktree.new_meta({
		repo = repo,
		repoRoot = "/tmp/root",
		displayName = display,
		nameSource = "auto",
		provisionalBranch = false,
		createdAt = 1,
	})
	return {
		kind = "worktree",
		repo = repo,
		repoRoot = "/tmp/root",
		number = 0,
		title = "wt/branch",
		branch = "wt/branch",
		path = path,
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
		meta = meta,
		displayName = meta.displayName,
		nameSource = meta.nameSource,
	}
end

local function cache_entry(repos: { string }, items: { any }, saved_at: number?): any
	return {
		savedAt = saved_at or os.time(),
		reposKey = util.repos_signature(repos),
		items = items,
	}
end

local function query_arg(argv: { string }): string?
	for _, a in argv do
		if type(a) == "string" and string.sub(a, 1, 6) == "query=" then
			return string.sub(a, 7)
		end
	end
	return nil
end

local function query_repos(query: string): { { alias: string, repo: string, owner: string, name: string } }
	local out = {}
	for idx, owner, name in string.gmatch(query, "r(%d+): repository%(owner: \"([^\"]+)\", name: \"([^\"]+)\"%)") do
		table.insert(out, { alias = "r" .. idx, repo = owner .. "/" .. name, owner = owner, name = name })
	end
	return out
end

local function graphql_response_for(query: string, make_node: ((any) -> any)?): any
	local data: any = {}
	for _, entry in query_repos(query) do
		local node = if make_node then make_node(entry) else nil
		data[entry.alias] = node or { pullRequests = { nodes = {} }, issues = { nodes = {} } }
	end
	return { data = data }
end

local function gql_pr(repo: string, number: number, title: string, opts: any?): any
	local o = opts or {}
	return {
		number = number,
		title = title,
		state = o.state or "OPEN",
		isDraft = o.isDraft == true,
		author = { login = o.author or "alice" },
		createdAt = o.createdAt or "2025-01-01T00:00:00Z",
		updatedAt = o.updatedAt or "2025-01-01T00:00:00Z",
		labels = { nodes = o.labels or { { name = "bug" } } },
		url = o.url or ("https://github.com/" .. repo .. "/pull/" .. tostring(number)),
		reviewDecision = o.reviewDecision or "",
		headRefName = o.headRefName or "feat/x",
		baseRefName = o.baseRefName or "main",
		isCrossRepository = false,
		commits = {
			nodes = { { commit = { statusCheckRollup = { state = o.check_state or "SUCCESS" } } } },
		},
	}
end

local function gql_issue(repo: string, number: number, title: string, opts: any?): any
	local o = opts or {}
	return {
		number = number,
		title = title,
		state = o.state or "OPEN",
		author = { login = o.author or "alice" },
		createdAt = o.createdAt or "2025-01-01T00:00:00Z",
		updatedAt = o.updatedAt or "2025-01-01T00:00:00Z",
		labels = { nodes = o.labels or { { name = "bug" } } },
		url = o.url or ("https://github.com/" .. repo .. "/issues/" .. tostring(number)),
	}
end

local function make_list_state(repos: { string }, look: string, items: { any }, loading: boolean, items_error: any?): any
	return {
		repos = repos,
		filter = { state = "open", kind = "all", sort = "updated", group = false },
		look = look,
		items = items,
		itemsLoading = loading,
		itemsError = items_error,
		itemsWarnings = {},
		query = "",
		selectedKey = nil,
		repoFilter = {},
		fetchedAt = nil,
		busy = false,
	}
end

-- ---------------------------------------------------------------------------
-- Part 1 — No main-list loading progress / rate-limit copy
-- ---------------------------------------------------------------------------

test("part1_views_gui_no_loading_progress", function()
	local env = make_env()
	use_env(env)
	local state = make_list_state({ "owner/repo" }, "gui", {}, true)
	local view = views.render(state, { cols = 120, rows = 40 })
	check("gui loading empty has no progress node", not tree_has_kind(view, "progress"))
	check("gui loading empty has no Loading tasks text", not tree_has_text(view, "Loading tasks across"))

	local cached_state = make_list_state({ "owner/repo" }, "gui", { make_api_item("owner/repo", 7, "Cached card") }, true)
	local cached_view = views.render(cached_state, { cols = 120, rows = 40 })
	check("gui loading cached card shows card", tree_has_text(cached_view, "Cached card"))
	check("gui loading cached card has no progress", not tree_has_kind(cached_view, "progress"))
end)

test("part1_views_tui_no_loading_progress", function()
	local env = make_env()
	use_env(env)
	local state = make_list_state({ "owner/repo" }, "tui", {}, true)
	local view = views.render(state, { cols = 120, rows = 40 })
	check("tui loading empty has no progress node", not tree_has_kind(view, "progress"))
	check("tui loading empty has no Loading tasks text", not tree_has_text(view, "Loading tasks across"))
	check("tui loading empty renders empty list", tree_has_text(view, "Nothing matches"))

	local cached = make_list_state({ "owner/repo" }, "tui", { make_api_item("owner/repo", 8, "Cached row") }, true)
	local cached_view = views.render(cached, { cols = 120, rows = 40 })
	check("tui loading cached row shown", tree_has_text(cached_view, "Cached row"))
	check("tui loading cached row has no progress", not tree_has_kind(cached_view, "progress"))
end)

test("part1_rate_limit_problem_copy", function()
	local env = make_env()
	use_env(env)
	local state = make_list_state({ "owner/repo" }, "gui", {}, false, {
		kind = "rate_limit",
		text = "GitHub API rate limit reached.",
	})
	local view = views.render(state, { cols = 120, rows = 40 })
	check("rate limit copy renders help", tree_has_text(view, "Auto-refresh waits for the limit to reset; press r to try now."))
	check("rate limit copy renders headline", tree_has_text(view, "GitHub API rate limit reached"))
end)

-- ---------------------------------------------------------------------------
-- Part 2 — Cache hydration, persistence, bounds and sanitization
-- ---------------------------------------------------------------------------

test("part2_cache_hydrates_fresh_before_first_render", function()
	local env = make_env()
	env.kv.repos = { "owner/repo" }
	env.kv.itemsCache = {
		open = cache_entry({ "owner/repo" }, { make_api_item("owner/repo", 1, "Cached title") }, os.time()),
	}
	env.process_handler = function(_, _, cb)
		cb({ status = 0, stdout = "", stderr = "", timed_out = false })
	end
	local state = new_host(env)
	eq("fresh cache hydrates item count", #state.items, 1)
	eq("fresh cache hydrates title", state.items[1].title, "Cached title")
	eq("fresh cache avoids network refresh", #env.calls, 0)
	check("fresh cache rendered synchronously", env.renders >= 1)
	eq("fresh cache arms 5 minute poll", env.timers[#env.timers].ms, 5 * 60 * 1000)
end)

test("part2_cache_stale_refresh_keeps_cached_items_until_changed", function()
	local env = make_env()
	local repos = { "owner/repo" }
	local old = make_api_item("owner/repo", 1, "Old cached", {
		checks = { { name = "checks", conclusion = "SUCCESS", status = "success" } },
	})
	env.kv.repos = repos
	env.kv.itemsCache = {
		open = cache_entry(repos, { old }, os.time() - 600),
	}
	local pending: any = nil
	env.process_handler = function(argv, _, cb)
		pending = { argv = argv, cb = cb }
	end
	local state = new_host(env)
	eq("stale cache still shown while refresh pending", state.items[1].title, "Old cached")
	eq("stale cache starts silent refresh", #env.calls, 1)
	check("stale cache refresh pending", pending ~= nil)
	check("stale refresh sets loading flag", state.itemsLoading == true)
	eq("stale cache renders cached list before completion", env.renders, 1)
	eq("stale refresh does not arm timer before completion", #env.timers, 0)

	env.json_table = graphql_response_for(query_arg(pending.argv) or "", function(entry)
		return {
			pullRequests = { nodes = { gql_pr(entry.repo, 1, "Old cached") } },
			issues = { nodes = {} },
		}
	end)
	local writes_before = env.writes.itemsCache or 0
	local renders_before = env.renders
	pending.cb({ status = 0, stdout = "{}", stderr = "", timed_out = false })

	eq("unchanged refresh keeps one item", #state.items, 1)
	eq("unchanged refresh does not rewrite cache", env.writes.itemsCache or 0, writes_before)
	eq("unchanged refresh does not re-render", env.renders, renders_before)
	eq("refresh completion arms poll only after finish", #env.timers, 1)
	eq("poll delay is 5 minutes", env.timers[1].ms, 5 * 60 * 1000)
end)

test("part2_cache_persists_changed_set_and_caps_bucket", function()
	local repos = { "owner/repo" }
	local env = make_env()
	env.kv.repos = repos
	env.kv.itemsCache = {
		open = cache_entry(repos, { make_api_item("owner/repo", 1, "Old") }, os.time() - 600),
	}
	env.process_handler = function(argv, _, cb)
		local query = query_arg(argv) or ""
		env.json_table = graphql_response_for(query, function(entry)
			return {
				pullRequests = { nodes = { gql_pr(entry.repo, 1, "New") } },
				issues = { nodes = {} },
			}
		end)
		cb({ status = 0, stdout = "{}", stderr = "", timed_out = false })
	end
	local state = new_host(env)
	eq("changed refresh updates state item", state.items[1].title, "New")
	eq("changed refresh writes cache", env.writes.itemsCache, 1)
	local stored = env.kv.itemsCache.open
	eq("stored cache title", stored.items[1].title, "New")
	check("stored cache has savedAt", type(stored.savedAt) == "number" and stored.savedAt > 0)
	eq("stored cache has reposKey", stored.reposKey, util.repos_signature(repos))
	eq("changed refresh rerenders", env.renders, 2)

	-- Oversized fetched set is capped at 200 stored rows.
	local env2 = make_env()
	env2.kv.repos = repos
	env2.process_handler = function(argv, _, cb)
		local query = query_arg(argv) or ""
		env2.json_table = graphql_response_for(query, function(entry)
			local nodes = {}
			for i = 1, 205 do
				table.insert(nodes, gql_pr(entry.repo, i, "Item " .. tostring(i)))
			end
			return { pullRequests = { nodes = nodes }, issues = { nodes = {} } }
		end)
		cb({ status = 0, stdout = "{}", stderr = "", timed_out = false })
	end
	local state2 = new_host(env2)
	eq("oversized fetch returned all items to memory", #state2.items, 205)
	eq("stored cache capped at 200", #env2.kv.itemsCache.open.items, 200)
	eq("cap keeps first 200", env2.kv.itemsCache.open.items[200].number, 200)
end)

test("part2_cache_rejects_corrupt_mismatch_oversized", function()
	local repos = { "owner/repo" }
	local function assert_rejected(label: string, entry: any)
		local env = make_env()
		env.kv.repos = repos
		env.kv.itemsCache = { open = entry }
		env.process_handler = function(argv, _, cb)
			-- Keep refresh pending so we verify the cache itself did not hydrate.
			env.pending_argv = argv
			env.pending_cb = cb
		end
		local ok, state = pcall(new_host, env)
		check(label .. " init does not crash", ok, tostring(state))
		if ok then
			eq(label .. " rejects cached items", #state.items, 0)
			eq(label .. " triggers stale/missing refresh", #env.calls, 1)
		end
	end

	assert_rejected("wrong reposKey", {
		savedAt = os.time(),
		reposKey = util.repos_signature({ "other/repo" }),
		items = { make_api_item("owner/repo", 1, "Wrong") },
	})
	assert_rejected("non-table entry", "corrupt")
	assert_rejected("non-table items", { savedAt = os.time(), reposKey = util.repos_signature(repos), items = "bad" })
	assert_rejected("corrupt row", {
		savedAt = os.time(),
		reposKey = util.repos_signature(repos),
		items = { { kind = "pr", repo = "owner/repo", title = 123 } },
	})
	assert_rejected("invalid savedAt", {
		savedAt = 0 / 0,
		reposKey = util.repos_signature(repos),
		items = { make_api_item("owner/repo", 1, "Bad time") },
	})
	local too_many = {}
	for i = 1, 201 do
		table.insert(too_many, make_api_item("owner/repo", i, "T" .. tostring(i)))
	end
	assert_rejected("oversized items array", {
		savedAt = os.time(),
		reposKey = util.repos_signature(repos),
		items = too_many,
	})
	local sparse = { [1] = make_api_item("owner/repo", 1, "A"), [3] = make_api_item("owner/repo", 3, "C") }
	assert_rejected("sparse items array", {
		savedAt = os.time(),
		reposKey = util.repos_signature(repos),
		items = sparse,
	})
end)

test("part2_cache_sanitizes_api_and_worktree_rows", function()
	local repos = { "owner/repo" }
	local dirty = make_api_item("owner/repo", 5, "Base")
	dirty.title = "Bad" .. BIDI .. ESC .. "[31mTitle"
	dirty.author = "au" .. BIDI .. "thor"
	dirty.labels = { "la" .. ESC .. "[0mbel" }
	dirty.headRefName = "feat/" .. BIDI .. "branch"
	dirty.baseRefName = "main" .. ESC .. "[31m"
	dirty.url = "https://github.com/owner/repo/pull/5"
	local env = make_env()
	env.kv.repos = repos
	env.kv.itemsCache = { open = cache_entry(repos, { dirty }, os.time()) }
	env.process_handler = function(_, _, cb)
		cb({ status = 0, stdout = "", stderr = "", timed_out = false })
	end
	local state = new_host(env)
	eq("sanitized cached title", state.items[1].title, "BadTitle")
	eq("sanitized cached author", state.items[1].author, "author")
	eq("sanitized cached label", state.items[1].labels[1], "label")
	eq("sanitized cached head ref", state.items[1].headRefName, "feat/branch")
	eq("sanitized cached base ref", state.items[1].baseRefName, "main")
	check("sanitized cached strings valid utf8", valid_utf8(state.items[1].title))
	eq("fresh sanitized cache does not refresh", #env.calls, 0)

	local wt_env = make_env()
	wt_env.kv.repos = repos
	wt_env.kv.filter = { state = "open", kind = "worktree", sort = "updated", group = true }
	local raw_wt = make_worktree_item("/tmp/wt1", "owner/repo", "Base")
	raw_wt.meta = {
		repo = "owner/repo",
		repoRoot = "/tmp/root",
		displayName = "Bad" .. BIDI .. ESC .. "[31mName",
		nameSource = "auto",
		provisionalBranch = false,
		createdAt = 1,
	}
	raw_wt.displayName = raw_wt.meta.displayName
	wt_env.kv.itemsCache = { worktree = cache_entry(repos, { raw_wt }, os.time()) }
	wt_env.process_handler = function(_, _, cb)
		cb({ status = 0, stdout = "", stderr = "", timed_out = false })
	end
	local wt_state = new_host(wt_env)
	eq("worktree cache hydrates", #wt_state.items, 1)
	eq("worktree cache meta sanitized", wt_state.items[1].meta.displayName, "BadName")
	eq("worktree cache flat display sanitized", wt_state.items[1].displayName, "BadName")
	eq("fresh worktree cache no refresh", #wt_env.calls, 0)
end)

test("part2_filter_switch_restores_bucket_and_refreshes_only_stale", function()
	local repos = { "owner/repo" }
	local env = make_env()
	env.kv.repos = repos
	local now = os.time()
	env.kv.itemsCache = {
		open = cache_entry(repos, { make_api_item("owner/repo", 1, "Open cached") }, now),
		closed = cache_entry(repos, { make_api_item("owner/repo", 2, "Closed cached", { state = "CLOSED" }) }, now),
		all = cache_entry(repos, { make_api_item("owner/repo", 3, "All stale") }, now - 600),
	}
	local pending: any = nil
	env.process_handler = function(argv, _, cb)
		pending = { argv = argv, cb = cb }
	end
	local state = new_host(env)
	eq("open bucket hydrated", state.items[1].title, "Open cached")
	eq("open fresh did not fetch", #env.calls, 0)

	host_def.event(state, { ev = "change", id = "main.stateFilter", value = "closed" }, env.cx)
	eq("closed filter applied", state.filter.state, "closed")
	eq("closed cached restored immediately", state.items[1].title, "Closed cached")
	eq("fresh closed switch skips refresh", #env.calls, 0)

	host_def.event(state, { ev = "change", id = "main.stateFilter", value = "all" }, env.cx)
	eq("all filter applied", state.filter.state, "all")
	eq("stale all cached restored before refresh completes", state.items[1].title, "All stale")
	eq("stale switch starts silent refresh", #env.calls, 1)
	check("stale switch refresh pending", pending ~= nil and state.itemsLoading == true)
	env.json_table = graphql_response_for(query_arg(pending.argv) or "", function(entry)
		return { pullRequests = { nodes = { gql_pr(entry.repo, 4, "All fresh") } }, issues = { nodes = {} } }
	end)
	pending.cb({ status = 0, stdout = "{}", stderr = "", timed_out = false })
	eq("stale switch refresh updates list", state.items[1].title, "All fresh")

	pending = nil
	host_def.event(state, { ev = "change", id = "main.stateFilter", value = "changes" }, env.cx)
	eq("changes filter applied", state.filter.state, "changes")
	eq("missing changes bucket is empty immediately", #state.items, 0)
	eq("missing changes bucket starts refresh", #env.calls, 2)
	local changes_query = query_arg(pending.argv) or ""
	check("changes refresh asks only open PRs", string.find(changes_query, "states: [OPEN]", 1, true) ~= nil)
	check("changes refresh omits issues", string.find(changes_query, " issues(", 1, true) == nil)
end)

-- ---------------------------------------------------------------------------
-- Part 3 — GraphQL batching, state guards, sanitization, rate limit, polling
-- ---------------------------------------------------------------------------

test("part3_repo_ok_strict_and_signature_helpers", function()
	check("repo_ok accepts safe owner/repo", util.repo_ok("Owner-1/repo_2.name"))
	check("repo_ok rejects quote", not util.repo_ok("owner/repo\""))
	check("repo_ok rejects backslash", not util.repo_ok("owner/repo\\x"))
	check("repo_ok rejects brace", not util.repo_ok("owner/{repo}"))
	check("repo_ok rejects newline", not util.repo_ok("owner/repo\nx"))
	check("repo_ok rejects apostrophe", not util.repo_ok("owner/re'po"))
	check("repo_ok rejects space", not util.repo_ok("owner/re po"))
	eq("repos signature order independent", util.repos_signature({ "b/b", "a/a" }), util.repos_signature({ "a/a", "b/b" }))
	eq("view bucket worktree", util.view_bucket({ state = "open", kind = "worktree" }), "worktree")
	eq("view bucket state", util.view_bucket({ state = "changes", kind = "pr" }), "changes")
end)

test("part3_graphql_batches_28_repos_in_two_calls", function()
	local env = make_env()
	use_env(env)
	local repos: { string } = {}
	for i = 1, 28 do
		table.insert(repos, "org/repo" .. tostring(i))
	end
	local calls: { { string } } = {}
	env.process_handler = function(argv, _, cb)
		table.insert(calls, argv)
		local query = query_arg(argv) or ""
		env.json_table = graphql_response_for(query, function(entry)
			local n = tonumber(string.match(entry.name, "repo(%d+)") or "1") or 1
			return {
				pullRequests = { nodes = { gql_pr(entry.repo, n * 10, "PR " .. entry.repo) } },
				issues = { nodes = { gql_issue(entry.repo, n * 10 + 1, "Issue " .. entry.repo) } },
			}
		end)
		cb({ status = 0, stdout = "{}", stderr = "", timed_out = false })
	end
	local got_items: any = nil
	local got_fatal: any = nil
	gh.list_items(repos, "open", function(items: { any }, _warnings: { string }, fatal: any)
		got_items = items
		got_fatal = fatal
	end)
	check("28-repo list succeeds", got_items ~= nil and got_fatal == nil)
	eq("28 repos use two GraphQL calls", #calls, 2)
	eq("first chunk has 15 repos", #query_repos(query_arg(calls[1]) or ""), 15)
	eq("second chunk has 13 repos", #query_repos(query_arg(calls[2]) or ""), 13)
	eq("28 PRs + 28 issues returned", got_items and #got_items, 56)
	for i, argv in calls do
		eq("call " .. tostring(i) .. " is gh", argv[1], "gh")
		eq("call " .. tostring(i) .. " uses api graphql", argv[2] .. " " .. argv[3], "api graphql")
		eq("call " .. tostring(i) .. " passes query arg", argv[4], "-f")
		local q = query_arg(argv) or ""
		has("query uses lightweight rollup", q, "commits(last: 1)")
		has("query asks rollup state only", q, "statusCheckRollup { state }")
		has("open query states", q, "states: [OPEN]")
		has("open query issues states", q, "issues(first: 30, states: [OPEN]")
		lacks("no shell interpolation marker", argv[2], "sh")
	end
	eq("first item has rollup check", got_items and got_items[1].checks[1].conclusion, "SUCCESS")
	eq("first item check name", got_items and got_items[1].checks[1].name, "checks")
end)

test("part3_graphql_states_allowlist_and_changes_filter", function()
	local env = make_env()
	use_env(env)
	local queries: { string } = {}
	env.process_handler = function(argv, _, cb)
		local q = query_arg(argv) or ""
		table.insert(queries, q)
		env.json_table = graphql_response_for(q, function(entry)
			return {
				pullRequests = { nodes = {
					gql_pr(entry.repo, 1, "Change me", { reviewDecision = "CHANGES_REQUESTED" }),
					gql_pr(entry.repo, 2, "Approved", { reviewDecision = "APPROVED" }),
				} },
				issues = { nodes = { gql_issue(entry.repo, 3, "Issue") } },
			}
		end)
		cb({ status = 0, stdout = "{}", stderr = "", timed_out = false })
	end

	local closed_items: any = nil
	gh.list_items({ "a/b" }, "closed", function(items: { any }, _w, _f)
		closed_items = items
	end)
	has("closed query PR states", queries[1], "pullRequests(first: 30, states: [CLOSED, MERGED]")
	has("closed query issue states", queries[1], "issues(first: 30, states: [CLOSED]")
	eq("closed returns PRs and issues", closed_items and #closed_items, 3)

	local all_items: any = nil
	gh.list_items({ "a/b" }, "all", function(items: { any }, _w, _f)
		all_items = items
	end)
	has("all query PR states", queries[2], "states: [OPEN, CLOSED, MERGED]")
	has("all query issue states", queries[2], "issues(first: 30, states: [OPEN, CLOSED]")
	eq("all returns rows", all_items and #all_items, 3)

	local changes_items: any = nil
	local changes_warnings: any = nil
	gh.list_items({ "a/b" }, "changes", function(items: { any }, warnings: { string }, fatal: any)
		changes_items = items
		changes_warnings = warnings
	end)
	has("changes query open state", queries[3], "pullRequests(first: 30, states: [OPEN]")
	lacks("changes query has no issues field", queries[3], " issues(")
	eq("changes filters client-side", changes_items and #changes_items, 1)
	eq("changes keeps requested PR", changes_items and changes_items[1].title, "Change me")
	eq("changes keeps review decision", changes_items and changes_items[1].reviewDecision, "CHANGES_REQUESTED")
end)

test("part3_graphql_repo_injection_rejected", function()
	local env = make_env()
	use_env(env)
	local call_count = 0
	env.process_handler = function(_, _, cb)
		call_count += 1
		cb({ status = 0, stdout = "{}", stderr = "", timed_out = false })
	end
	local got_items: any = nil
	local got_fatal: any = nil
	gh.list_items({ "evil/repo\") { pullRequests { nodes { title } } }" }, "open", function(items: { any }, _w, fatal: any)
		got_items = items
		got_fatal = fatal
	end)
	eq("injected repo never spawns gh", call_count, 0)
	eq("injected repo returns empty items", got_items and #got_items, 0)
	eq("injected repo fatal kind", got_fatal and got_fatal.kind, "failed")
	eq("injected repo fatal text", got_fatal and got_fatal.text, "Invalid repository name.")

	local mixed_calls: { { string } } = {}
	local env2 = make_env()
	use_env(env2)
	env2.process_handler = function(argv, _, cb)
		table.insert(mixed_calls, argv)
		local q = query_arg(argv) or ""
		env2.json_table = graphql_response_for(q, function(entry)
			return { pullRequests = { nodes = { gql_pr(entry.repo, 1, "Safe") } }, issues = { nodes = {} } }
		end)
		cb({ status = 0, stdout = "{}", stderr = "", timed_out = false })
	end
	local mixed_warnings: any = nil
	gh.list_items({ "good/repo", "bad/repo\n\"quote\"", "bad2/{x}" }, "open", function(items: { any }, warnings: { string }, fatal: any)
		check("mixed list still succeeds", items ~= nil and fatal == nil)
		eq("mixed list only queries valid repo", #items, 1)
		eq("mixed list has two warnings", #warnings, 2)
		for _, w in warnings do
			check("warning sanitized no newline/quote control", string.find(w, "\n", 1, true) == nil and valid_utf8(w))
		end
		mixed_warnings = warnings
	end)
	eq("mixed only one gh call", #mixed_calls, 1)
	local mixed_q = query_arg(mixed_calls[1]) or ""
	has("mixed query includes valid repo", mixed_q, 'owner: "good", name: "repo"')
	lacks("mixed query excludes injected repo", mixed_q, "bad/repo")
	lacks("mixed query excludes brace repo", mixed_q, "bad2")
end)

test("part3_graphql_string_and_error_sanitization", function()
	local env = make_env()
	use_env(env)
	env.process_handler = function(argv, _, cb)
		local q = query_arg(argv) or ""
		local node = gql_pr("a/b", 9, "Title", {
			author = "au" .. BIDI .. "thor",
			labels = { { name = "lab" .. ESC .. "[0mel" } },
			headRefName = "feat/" .. BIDI .. "branch",
			baseRefName = "main" .. ZERO_WIDTH,
		})
		node.title = "Bad" .. BIDI .. ESC .. "[31mTitle"
		env.json_table = {
			data = { r0 = { pullRequests = { nodes = { node } }, issues = { nodes = {} } } },
			errors = { { path = { "r0" }, type = "NOT_FOUND", message = "warn" .. BIDI .. ESC .. "[31mmsg" } },
		}
		if not string.find(q, "r0: repository", 1, true) then
			error("unexpected query")
		end
		cb({ status = 0, stdout = "{}", stderr = "", timed_out = false })
	end
	local items: any = nil
	local warnings: any = nil
	local fatal: any = nil
	gh.list_items({ "a/b" }, "open", function(list: { any }, warns: { string }, f: any)
		items = list
		warnings = warns
		fatal = f
	end)
	check("sanitized list succeeds with warning", items ~= nil and fatal == nil and warnings ~= nil and #warnings == 1)
	eq("title sanitized", items and items[1].title, "BadTitle")
	eq("author sanitized", items and items[1].author, "author")
	eq("labels sanitized", items and items[1].labels[1], "label")
	eq("headRef sanitized", items and items[1].headRefName, "feat/branch")
	eq("baseRef sanitized", items and items[1].baseRefName, "main")
	check("title valid utf8", items and valid_utf8(items[1].title))
	local warn = warnings and warnings[1] or ""
	check("warning stripped bidi/escape", string.find(warn, BIDI, 1, true) == nil and string.find(warn, ESC, 1, true) == nil, warn)

	local env2 = make_env()
	use_env(env2)
	env2.process_handler = function(_, _, cb)
		env2.json_table = { errors = { { message = "boom" .. BIDI .. ESC .. "[31mdetail" } } }
		cb({ status = 0, stdout = "{}", stderr = "", timed_out = false })
	end
	local fail_fatal: any = nil
	gh.list_items({ "a/b" }, "open", function(_items: { any }, _w, f: any)
		fail_fatal = f
	end)
	check("all-failed GraphQL returns fatal", fail_fatal ~= nil)
	eq("all-failed kind", fail_fatal and fail_fatal.kind, "failed")
	local detail = fail_fatal and fail_fatal.detail or ""
	check("fatal detail stripped bidi/escape", detail ~= "" and string.find(detail, BIDI, 1, true) == nil and string.find(detail, ESC, 1, true) == nil, detail)
end)

test("part3_github_rate_limit_classification_and_reset", function()
	local env = make_env()
	use_env(env)
	local list_calls = 0
	env.process_handler = function(argv, _, cb)
		if argv[2] == "api" and argv[3] == "graphql" then
			list_calls += 1
			if list_calls == 1 then
				env.json_table = { errors = { { type = "RATE_LIMITED", message = "API rate limit exceeded" } } }
				cb({ status = 0, stdout = "{}", stderr = "", timed_out = false })
			else
				cb({ status = 1, stdout = "", stderr = "API rate limit exceeded", timed_out = false })
			end
		else
			cb({ status = 1, stdout = "", stderr = "API rate limit exceeded", timed_out = false })
		end
	end
	local fatal1: any = nil
	gh.list_items({ "a/b" }, "open", function(_i: { any }, _w, f: any)
		fatal1 = f
	end)
	eq("GraphQL rate limit kind", fatal1 and fatal1.kind, "rate_limit")
	eq("GraphQL rate limit text", fatal1 and fatal1.text, "GitHub API rate limit reached.")

	local fatal2: any = nil
	gh.list_items({ "a/b" }, "open", function(_i: { any }, _w, f: any)
		fatal2 = f
	end)
	eq("stderr rate limit kind", fatal2 and fatal2.kind, "rate_limit")
	eq("stderr rate limit text", fatal2 and fatal2.text, "GitHub API rate limit reached.")

	local action_err: any = nil
	gh.close_item({ kind = "pr", repo = "a/b", number = 1 }, false, function(err: string?)
		action_err = err
	end)
	has("action rate limit classification", tostring(action_err or ""), "GitHub API rate limit reached.")

	local reset_calls: { { string } } = {}
	local env2 = make_env()
	use_env(env2)
	env2.process_handler = function(argv, _, cb)
		table.insert(reset_calls, argv)
		env2.json_table = { resources = { graphql = { reset = 123456 } } }
		cb({ status = 0, stdout = "{}", stderr = "", timed_out = false })
	end
	local got_reset: any = nil
	gh.rate_limit_reset(function(reset: number?)
		got_reset = reset
	end)
	eq("rate_limit_reset returns graphql reset", got_reset, 123456)
	eq("rate_limit_reset uses gh api rate_limit", table.concat(reset_calls[1], " "), "gh api rate_limit")

	local env3 = make_env()
	use_env(env3)
	env3.process_handler = function(_, _, cb)
		env3.json_table = { resources = { core = { reset = 999 } } }
		cb({ status = 0, stdout = "{}", stderr = "", timed_out = false })
	end
	local got_core: any = nil
	gh.rate_limit_reset(function(reset: number?)
		got_core = reset
	end)
	eq("rate_limit_reset falls back to core", got_core, 999)
end)

test("part3_poll_reschedules_after_completion_and_cancels_prior_timer", function()
	local repos = { "a/b" }
	local env = make_env()
	env.kv.repos = repos
	env.kv.itemsCache = {
		open = cache_entry(repos, { make_api_item("a/b", 1, "Old") }, os.time() - 600),
	}
	local pending: { any } = {}
	env.process_handler = function(argv, _, cb)
		table.insert(pending, { argv = argv, cb = cb })
	end
	local state = new_host(env)
	eq("initial refresh pending", #pending, 1)
	eq("no timer before refresh completes", #env.timers, 0)
	env.json_table = graphql_response_for(query_arg(pending[1].argv) or "", function(entry)
		return { pullRequests = { nodes = { gql_pr(entry.repo, 1, "Old") } }, issues = { nodes = {} } }
	end)
	pending[1].cb({ status = 0, stdout = "{}", stderr = "", timed_out = false })
	eq("timer armed after refresh", #env.timers, 1)
	local timer1 = env.timers[1]
	eq("poll interval is 5 minutes", timer1.ms, 5 * 60 * 1000)

	host_def.event(state, { ev = "action", act = "refresh" }, env.cx)
	check("manual refresh cancels prior timer", timer1.cancelled == true)
	eq("no replacement timer while refresh is in flight", #env.timers, 1)
	eq("manual refresh pending", #pending, 2)
	env.json_table = graphql_response_for(query_arg(pending[2].argv) or "", function(entry)
		return { pullRequests = { nodes = { gql_pr(entry.repo, 1, "Old") } }, issues = { nodes = {} } }
	end)
	local renders_before = env.renders
	pending[2].cb({ status = 0, stdout = "{}", stderr = "", timed_out = false })
	eq("manual refresh completion arms new timer", #env.timers, 2)
	eq("new timer interval 5 minutes", env.timers[2].ms, 5 * 60 * 1000)
	eq("unchanged manual refresh did not render again", env.renders, renders_before)
end)

test("part3_rate_limit_backoff_clamps_1_to_60_minutes", function()
	local repos = { "a/b" }
	local function run_case(label: string, reset_kind: string, expected_exact: number?, min_expected: number?, max_expected: number?)
		local env = make_env()
		env.kv.repos = repos
		env.kv.itemsCache = {
			open = cache_entry(repos, { make_api_item("a/b", 1, "Cached") }, os.time() - 600),
		}
		local reset_value: any = nil
		if reset_kind == "future1000" then
			reset_value = os.time() + 1000
		elseif reset_kind == "future10" then
			reset_value = os.time() + 10
		elseif reset_kind == "future7200" then
			reset_value = os.time() + 7200
		elseif reset_kind == "past" then
			reset_value = os.time() - 5
		end
		env.process_handler = function(argv, _, cb)
			if argv[2] == "api" and argv[3] == "graphql" then
				env.json_table = { errors = { { type = "RATE_LIMITED", message = "rate limit" } } }
				cb({ status = 0, stdout = "{}", stderr = "", timed_out = false })
			elseif argv[2] == "api" and argv[3] == "rate_limit" then
				if reset_value ~= nil then
					env.json_table = { resources = { graphql = { reset = reset_value } } }
				else
					env.json_table = { resources = {} }
				end
				cb({ status = 0, stdout = "{}", stderr = "", timed_out = false })
			else
				cb({ status = 0, stdout = "", stderr = "", timed_out = false })
			end
		end
		local state = new_host(env)
		eq(label .. " keeps cached items", state.items[1].title, "Cached")
		eq(label .. " records rate_limit error", state.itemsError and state.itemsError.kind, "rate_limit")
		eq(label .. " arms one timer", #env.timers, 1)
		local got = env.timers[1].ms
		if expected_exact then
			eq(label .. " exact delay", got, expected_exact)
		else
			check(label .. " delay range", got >= (min_expected or 0) and got <= (max_expected or 0), tostring(got))
		end
	end

	run_case("min clamp", "future10", 60 * 1000)
	run_case("max clamp", "future7200", 60 * 60 * 1000)
	run_case("fallback past reset", "past", 15 * 60 * 1000)
	run_case("fallback missing reset", "missing", 15 * 60 * 1000)
	run_case("mid delay", "future1000", nil, 995 * 1000, 1010 * 1000)
end)

test("part4_no_worktree_pr_storm_on_list_or_detail_poll", function()
	local repos = { "a/b" }
	local env = make_env()
	env.kv.repos = repos
	env.kv.worktreeMeta = {
		["/tmp/wt1"] = {
			repo = "a/b",
			repoRoot = "/tmp/root",
			displayName = "WT One",
			nameSource = "auto",
			provisionalBranch = false,
			createdAt = 1,
		},
	}
	env.process_handler = function(argv, _, cb)
		if argv[2] == "api" and argv[3] == "graphql" then
			local q = query_arg(argv) or ""
			env.json_table = graphql_response_for(q, function(entry)
				return {
					pullRequests = { nodes = { gql_pr(entry.repo, 1, "PR one", { headRefName = "feat/x" }) } },
					issues = { nodes = {} },
				}
			end)
			cb({ status = 0, stdout = "{}", stderr = "", timed_out = false })
			return
		end
		if argv[1] == "git" and argv[2] == "-C" and argv[3] == "/tmp/wt1" and argv[4] == "symbolic-ref" then
			cb({ status = 0, stdout = "feat/x\n", stderr = "", timed_out = false })
			return
		end
		if argv[1] == "sh" then
			cb({ status = 0, stdout = "branch=feat/x\nupstream=\nahead=0\nbehind=0\nbase=\ndirty=0\nadds=0\ndels=0\n", stderr = "", timed_out = false })
			return
		end
		cb({ status = 0, stdout = "", stderr = "", timed_out = false })
	end
	local state = new_host(env)
	local graphql_calls = 0
	local pr_list_calls = 0
	for _, argv in env.calls do
		if argv[1] == "gh" and argv[2] == "api" and argv[3] == "graphql" then
			graphql_calls += 1
		end
		if argv[1] == "gh" and argv[2] == "pr" and argv[3] == "list" then
			pr_list_calls += 1
		end
	end
	eq("list refresh did one GraphQL call", graphql_calls, 1)
	eq("list refresh does not poll worktrees with gh pr list", pr_list_calls, 0)
	check("list refresh armed poll", #env.timers >= 1)
	local timer = state.timer
	check("state timer exists", timer ~= nil)
	if timer then
		timer.cb()
		local graphql_after = 0
		local pr_list_after = 0
		for _, argv in env.calls do
			if argv[1] == "gh" and argv[2] == "api" and argv[3] == "graphql" then
				graphql_after += 1
			end
			if argv[1] == "gh" and argv[2] == "pr" and argv[3] == "list" then
				pr_list_after += 1
			end
		end
		eq("list timer poll reuses shared list cache", graphql_after, 1)
		eq("list timer poll adds no gh pr list", pr_list_after, 0)
		local next_timer = state.timer
		check("list timer re-arms after refresh", next_timer ~= nil and next_timer ~= timer)
		if next_timer then
			state.mode = "detail"
			local calls_before = #env.calls
			next_timer.cb()
			eq("detail timer triggers no worktree/GitHub fetches", #env.calls, calls_before)
			eq("detail timer still schedules next poll", (state.timer ~= nil), true)
		end
	end
end)

-- ---------------------------------------------------------------------------
-- Part 4 — Settings/Picker dirty skip and scoped single-repo refresh
-- ---------------------------------------------------------------------------

test("part4_settings_and_picker_unchanged_skip_refresh_save_back_once", function()
	local repos = { "owner/repo" }
	local env = make_env()
	env.kv.repos = repos
	env.kv.itemsCache = {
		open = cache_entry(repos, { make_api_item("owner/repo", 1, "Cached") }, os.time()),
	}
	env.process_handler = function(argv, _, cb)
		if argv[2] == "repo" and argv[3] == "list" then
			env.json_table = { { nameWithOwner = "other/repo", isPrivate = false, updatedAt = "" } }
			cb({ status = 0, stdout = "{}", stderr = "", timed_out = false })
			return
		end
		local q = query_arg(argv)
		if q then
			env.json_table = graphql_response_for(q, function(entry)
				return { pullRequests = { nodes = {} }, issues = { nodes = {} } }
			end)
			cb({ status = 0, stdout = "{}", stderr = "", timed_out = false })
			return
		end
		cb({ status = 0, stdout = "", stderr = "", timed_out = false })
	end
	local state = new_host(env)
	eq("fresh cache means no startup fetch", #env.calls, 0)

	host_def.event(state, { ev = "action", act = "openSettings" }, env.cx)
	eq("opened settings mode", state.mode, "settings")
	host_def.key(state, { name = "escape" }, env.cx)
	eq("escape leaves settings", state.mode, "list")
	eq("unchanged settings escape skipped refresh", #env.calls, 0)

	host_def.event(state, { ev = "action", act = "openSettings" }, env.cx)
	host_def.event(state, { ev = "action", act = "settings.back" }, env.cx)
	eq("back leaves settings", state.mode, "list")
	eq("unchanged settings back skipped refresh", #env.calls, 0)

	host_def.event(state, { ev = "action", act = "openSettings" }, env.cx)
	host_def.key(state, { name = "tab" }, env.cx)
	host_def.key(state, { name = "x", text = "x" }, env.cx)
	host_def.key(state, { name = "s", ctrl = true }, env.cx)
	eq("save triggers exactly one list refresh", #env.calls, 1)
	check("save marks saved", state.settingsSaved == true)
	host_def.event(state, { ev = "action", act = "settings.back" }, env.cx)
	eq("back after save does not refresh twice", #env.calls, 1)

	-- Repo picker unchanged exit skips refresh; a toggle refreshes once on exit.
	local env2 = make_env()
	env2.kv.repos = repos
	env2.kv.itemsCache = {
		open = cache_entry(repos, { make_api_item("owner/repo", 1, "Cached") }, os.time()),
	}
	env2.process_handler = function(argv, _, cb)
		if argv[2] == "repo" and argv[3] == "list" then
			env2.json_table = {
				{ nameWithOwner = "other/repo", isPrivate = false, updatedAt = "" },
			}
			cb({ status = 0, stdout = "{}", stderr = "", timed_out = false })
			return
		end
		local q = query_arg(argv)
		if q then
			env2.json_table = graphql_response_for(q, function(entry)
				return { pullRequests = { nodes = {} }, issues = { nodes = {} } }
			end)
			cb({ status = 0, stdout = "{}", stderr = "", timed_out = false })
			return
		end
		cb({ status = 0, stdout = "", stderr = "", timed_out = false })
	end
	local state2 = new_host(env2)
	eq("picker env no startup fetch", #env2.calls, 0)
	host_def.event(state2, { ev = "action", act = "openPicker" }, env2.cx)
	eq("picker open lists repos", #env2.calls, 1)
	host_def.event(state2, { ev = "action", act = "picker.back" }, env2.cx)
	eq("unchanged picker back skips refresh", #env2.calls, 1)

	host_def.event(state2, { ev = "action", act = "openPicker" }, env2.cx)
	eq("picker reopened lists repos", #env2.calls, 2)
	host_def.key(state2, { name = "enter" }, env2.cx)
	check("picker toggle marks dirty", state2.pickerDirty == true)
	host_def.event(state2, { ev = "action", act = "picker.back" }, env2.cx)
	eq("changed picker back refreshes once", #env2.calls, 3)
	check("toggled repo persisted", table.concat(state2.repos, ",") == "owner/repo,other/repo")
end)

test("part4_single_repo_refresh_merges_items_and_cache_for_actions", function()
	local repos = { "a/one", "b/two" }
	local actions = {
		{ name = "approve", setup = function(state: any) state.pendingApprove = true end, act = "detail.approve" },
		{ name = "comment", setup = function(state: any) state.comment = "hello" end, act = "detail.comment" },
		{ name = "close", setup = function(_state: any) end, act = "detail.closeItem" },
		{ name = "merge", setup = function(state: any) state.pendingMerge = "squash" end, act = "detail.confirmMerge" },
	}
	for _, action in actions do
		local env = make_env()
		env.kv.repos = repos
		env.kv.itemsCache = {
			open = cache_entry(repos, {
				make_api_item("a/one", 1, "Old A"),
				make_api_item("b/two", 2, "Old B"),
			}, os.time()),
		}
		local graphql_queries: { string } = {}
		env.process_handler = function(argv, _, cb)
			local q = query_arg(argv)
			if q then
				table.insert(graphql_queries, q)
				env.json_table = graphql_response_for(q, function(entry)
					return {
						pullRequests = { nodes = {
							gql_pr(entry.repo, 1, "Fresh A"),
							gql_pr(entry.repo, 3, "Extra A"),
						} },
						issues = { nodes = {} },
					}
				end)
				cb({ status = 0, stdout = "{}", stderr = "", timed_out = false })
				return
			end
			if argv[2] == "pr" and argv[3] == "view" then
				env.json_table = make_raw_detail("a/one", 1, "Detail A")
				cb({ status = 0, stdout = "{}", stderr = "", timed_out = false })
				return
			end
			cb({ status = 0, stdout = "", stderr = "", timed_out = false })
		end
		local state = new_host(env)
		local item = nil
		for _, it in state.items do
			if it.repo == "a/one" then
				item = it
				break
			end
		end
		check(action.name .. " finds target item", item ~= nil)
		if item then
			state.mode = "detail"
			state.detailItem = item
			action.setup(state)
			host_def.event(state, { ev = "action", act = action.act }, env.cx)
			eq(action.name .. " made one scoped graphql call", #graphql_queries, 1)
			local q = graphql_queries[1] or ""
			has(action.name .. " scoped query targets item repo", q, 'owner: "a", name: "one"')
			lacks(action.name .. " scoped query omits other repo", q, 'name: "two"')
			local titles: { string } = {}
			for _, it in state.items do
				table.insert(titles, it.repo .. ":" .. it.title)
			end
			table.sort(titles)
			eq(action.name .. " merged old other-repo slice and new repo slice", table.concat(titles, "|"), "a/one:Extra A|a/one:Fresh A|b/two:Old B")
			local cached = env.kv.itemsCache and env.kv.itemsCache.open
			check(action.name .. " updated cache exists", cached ~= nil)
			if cached then
				local ctitles: { string } = {}
				for _, it in cached.items do
					table.insert(ctitles, it.repo .. ":" .. it.title)
				end
				table.sort(ctitles)
				eq(action.name .. " merged cache slice", table.concat(ctitles, "|"), "a/one:Extra A|a/one:Fresh A|b/two:Old B")
			end
		end
	end
end)

-- ---------------------------------------------------------------------------
-- Security review round 1 regressions (F1-F4)
-- ---------------------------------------------------------------------------

test("part2_cache_rejects_unconfigured_and_worktree_repo_mismatch", function()
	local repos = { "owner/repo" }
	local env = make_env()
	env.kv.repos = repos
	env.kv.itemsCache = {
		open = cache_entry(repos, { make_api_item("attacker/repo", 1, "Evil") }, os.time()),
	}
	env.process_handler = function(argv, _, cb)
		env.pending_argv = argv
		env.pending_cb = cb
	end
	local state = new_host(env)
	eq("unconfigured cache item rejected", #state.items, 0)
	check("unconfigured cache entry not retained", state.itemsCache == nil or state.itemsCache.open == nil)
	eq("unconfigured cache triggers refresh", #env.calls, 1)

	local env2 = make_env()
	env2.kv.repos = repos
	env2.kv.itemsCache = {
		open = cache_entry(repos, { make_api_item("owner/repo", 1, "Good") }, os.time()),
	}
	env2.process_handler = function(argv, _, cb)
		env2.pending_argv = argv
		env2.pending_cb = cb
	end
	local state2 = new_host(env2)
	eq("lookup env hydrated configured", state2.items[1].title, "Good")
	state2.itemsCache["closed"] = {
		savedAt = os.time(),
		reposKey = util.repos_signature(repos),
		items = { make_api_item("attacker/repo", 2, "Evil closed") },
	}
	env2.calls = {}
	host_def.event(state2, { ev = "change", id = "main.stateFilter", value = "closed" }, env2.cx)
	eq("lookup membership rejects unconfigured", #state2.items, 0)
	eq("lookup membership triggers refresh", #env2.calls, 1)

	local env3 = make_env()
	env3.kv.repos = repos
	env3.kv.filter = { state = "open", kind = "worktree", sort = "updated", group = true }
	local wt = make_worktree_item("/tmp/wt1", "owner/repo", "WT")
	wt.repo = "attacker/repo"
	env3.kv.itemsCache = { worktree = cache_entry(repos, { wt }, os.time()) }
	env3.process_handler = function() end
	local state3 = new_host(env3)
	eq("worktree cache uses meta repo", state3.items[1] and state3.items[1].repo, "owner/repo")
	eq("worktree cache fresh no refresh", #env3.calls, 0)

	local env4 = make_env()
	env4.kv.repos = repos
	env4.kv.filter = { state = "open", kind = "worktree", sort = "updated", group = true }
	local wt2 = make_worktree_item("/tmp/wt2", "attacker/repo", "Evil WT")
	wt2.repo = "owner/repo"
	env4.kv.itemsCache = { worktree = cache_entry(repos, { wt2 }, os.time()) }
	env4.process_handler = function(argv, _, cb)
		env4.pending_argv = argv
		env4.pending_cb = cb
	end
	local state4 = new_host(env4)
	eq("worktree unconfigured meta repo rejected", #state4.items, 0)
	check("worktree bad entry not retained", state4.itemsCache == nil or state4.itemsCache.worktree == nil)
	eq("worktree bad entry triggers refresh", #env4.calls, 1)
end)

test("part2_cache_reposkey_rejects_on_load_and_lookup", function()
	local repos = { "owner/repo" }
	local env = make_env()
	env.kv.repos = repos
	env.kv.itemsCache = {
		open = {
			savedAt = os.time(),
			reposKey = "other/repo",
			items = { make_api_item("owner/repo", 1, "Wrong key") },
		},
	}
	env.process_handler = function(argv, _, cb)
		env.pending_cb = cb
	end
	local state = new_host(env)
	eq("wrong reposKey load rejects items", #state.items, 0)
	check("wrong reposKey load not retained", state.itemsCache == nil or state.itemsCache.open == nil)
	eq("wrong reposKey load triggers refresh", #env.calls, 1)

	local env2 = make_env()
	env2.kv.repos = repos
	env2.kv.itemsCache = {
		open = cache_entry(repos, { make_api_item("owner/repo", 1, "Good") }, os.time()),
	}
	env2.process_handler = function(argv, _, cb)
		env2.pending_cb = cb
	end
	local state2 = new_host(env2)
	state2.itemsCache["closed"] = {
		savedAt = os.time(),
		reposKey = "other/repo",
		items = { make_api_item("owner/repo", 2, "Wrong lookup key", { state = "CLOSED" }) },
	}
	env2.calls = {}
	host_def.event(state2, { ev = "change", id = "main.stateFilter", value = "closed" }, env2.cx)
	eq("wrong lookup reposKey rejects hydration", #state2.items, 0)
	eq("wrong lookup reposKey triggers refresh", #env2.calls, 1)
end)

test("part2_cache_rejects_future_saved_at_load_and_lookup", function()
	local repos = { "owner/repo" }
	local future = os.time() + 3600
	local env = make_env()
	env.kv.repos = repos
	env.kv.itemsCache = {
		open = {
			savedAt = future,
			reposKey = util.repos_signature(repos),
			items = { make_api_item("owner/repo", 1, "Future cache") },
		},
	}
	env.process_handler = function(argv, _, cb)
		env.pending_cb = cb
	end
	local state = new_host(env)
	eq("future savedAt load rejects items", #state.items, 0)
	check("future savedAt load not retained", state.itemsCache == nil or state.itemsCache.open == nil)
	eq("future savedAt load triggers refresh", #env.calls, 1)

	local env2 = make_env()
	env2.kv.repos = repos
	env2.kv.itemsCache = {
		open = cache_entry(repos, { make_api_item("owner/repo", 1, "Good") }, os.time()),
	}
	env2.process_handler = function(argv, _, cb)
		env2.pending_cb = cb
	end
	local state2 = new_host(env2)
	state2.itemsCache["closed"] = {
		savedAt = future,
		reposKey = util.repos_signature(repos),
		items = { make_api_item("owner/repo", 2, "Future lookup", { state = "CLOSED" }) },
	}
	env2.calls = {}
	host_def.event(state2, { ev = "change", id = "main.stateFilter", value = "closed" }, env2.cx)
	eq("future savedAt lookup rejects hydration", #state2.items, 0)
	eq("future savedAt lookup triggers refresh", #env2.calls, 1)
end)

test("part2_cache_validates_arrays_state_bytes_buckets_and_dedup", function()
	local repos = { "owner/repo" }
	local function reject_case(label: string, entry: any)
		local env = make_env()
		env.kv.repos = repos
		env.kv.itemsCache = { open = entry }
		env.process_handler = function(argv, _, cb)
			env.pending_cb = cb
		end
		local ok, state = pcall(new_host, env)
		check(label .. " init does not crash", ok, tostring(state))
		if ok then
			eq(label .. " rejects cached items", #state.items, 0)
			check(label .. " does not retain entry", state.itemsCache == nil or state.itemsCache.open == nil)
			eq(label .. " triggers refresh", #env.calls, 1)
		end
	end

	local hash_labels = make_api_item("owner/repo", 1, "Hash labels")
	local label_table: any = {}
	for i = 1, 3 do
		label_table[i] = "l" .. tostring(i)
	end
	for i = 10, 57 do
		label_table[i] = "h" .. tostring(i)
	end
	hash_labels.labels = label_table
	reject_case("hash-part label cap", { savedAt = os.time(), reposKey = util.repos_signature(repos), items = { hash_labels } })

	local hash_checks = make_api_item("owner/repo", 2, "Hash checks")
	local check_table: any = {}
	for i = 1, 2 do
		check_table[i] = { name = "c" .. tostring(i), conclusion = "SUCCESS", status = "completed" }
	end
	for i = 10, 108 do
		check_table[i] = { name = "h" .. tostring(i), conclusion = "SUCCESS", status = "completed" }
	end
	hash_checks.statusCheckRollup = check_table
	reject_case("hash-part check cap", { savedAt = os.time(), reposKey = util.repos_signature(repos), items = { hash_checks } })

	local sparse_labels = make_api_item("owner/repo", 3, "Sparse labels")
	sparse_labels.labels = { [1] = "a", [3] = "b" }
	reject_case("sparse labels", { savedAt = os.time(), reposKey = util.repos_signature(repos), items = { sparse_labels } })

	local huge_title = make_api_item("owner/repo", 4, "Huge title")
	huge_title.title = string.rep("😀", 301)
	reject_case("raw byte cap title", { savedAt = os.time(), reposKey = util.repos_signature(repos), items = { huge_title } })

	local bad_state = make_api_item("owner/repo", 5, "Bad state")
	bad_state.state = "HACKED"
	reject_case("state allowlist", { savedAt = os.time(), reposKey = util.repos_signature(repos), items = { bad_state } })

	local env_dedup = make_env()
	env_dedup.kv.repos = repos
	local first = make_api_item("owner/repo", 7, "First")
	local duplicate = make_api_item("owner/repo", 7, "Second duplicate")
	local other = make_api_item("owner/repo", 8, "Other")
	env_dedup.kv.itemsCache = {
		open = cache_entry(repos, { first, duplicate, other }, os.time()),
		unknown = cache_entry(repos, { make_api_item("owner/repo", 9, "Unknown bucket") }, os.time()),
	}
	env_dedup.process_handler = function() end
	local state_dedup = new_host(env_dedup)
	eq("duplicate key dedup keeps two items", #state_dedup.items, 2)
	eq("duplicate key keeps first title", state_dedup.items[1].title, "First")
	eq("duplicate key keeps other item", state_dedup.items[2].title, "Other")
	eq("stored deduped cache count", #state_dedup.itemsCache.open.items, 2)
	check("unknown bucket ignored", state_dedup.itemsCache.unknown == nil)
end)

test("part2_cache_aborts_on_warnings_full_and_slice", function()
	local repos = { "owner/repo" }
	local old_checks = { { name = "checks", conclusion = "SUCCESS", status = "success" } }
	local env = make_env()
	env.kv.repos = repos
	local old = make_api_item("owner/repo", 1, "Old cached", { checks = old_checks })
	env.kv.itemsCache = { open = cache_entry(repos, { old }, os.time() - 600) }
	env.process_handler = function(argv, _, cb)
		local q = query_arg(argv) or ""
		env.json_table = {
			data = {
				r0 = {
					pullRequests = { nodes = { gql_pr("owner/repo", 1, "Partial") } },
					issues = { nodes = {} },
				},
			},
			errors = { { path = { "r0" }, type = "NOT_FOUND", message = "partial failure" } },
		}
		cb({ status = 0, stdout = "{}", stderr = "", timed_out = false })
	end
	local state = new_host(env)
	eq("full list warning keeps cached item", state.items[1].title, "Old cached")
	eq("full list warning keeps cache", env.kv.itemsCache.open.items[1].title, "Old cached")
	check("full list warning does not persist", env.writes.itemsCache == nil)
	eq("full list warning error text", state.itemsError and state.itemsError.text, "Could not load every repository.")
	check("full list warning recorded", #(state.itemsWarnings or {}) == 1)

	local env2 = make_env()
	local repo_list = { "a/one", "b/two" }
	env2.kv.repos = repo_list
	env2.kv.itemsCache = {
		open = cache_entry(repo_list, {
			make_api_item("a/one", 1, "Old A"),
			make_api_item("b/two", 2, "Old B"),
		}, os.time()),
	}
	env2.process_handler = function(argv, _, cb)
		local q = query_arg(argv)
		if q then
			env2.json_table = {
				data = {
					r0 = {
						pullRequests = { nodes = { gql_pr("a/one", 1, "Partial A") } },
						issues = { nodes = {} },
					},
				},
				errors = { { path = { "r0" }, type = "NOT_FOUND", message = "slice partial" } },
			}
			cb({ status = 0, stdout = "{}", stderr = "", timed_out = false })
			return
		end
		if argv[2] == "pr" and argv[3] == "view" then
			env2.json_table = make_raw_detail("a/one", 1, "Old A")
			cb({ status = 0, stdout = "{}", stderr = "", timed_out = false })
			return
		end
		cb({ status = 0, stdout = "", stderr = "", timed_out = false })
	end
	local state2 = new_host(env2)
	local item = nil
	for _, it in state2.items do
		if it.repo == "a/one" then
			item = it
			break
		end
	end
	check("warning slice finds target", item ~= nil)
	if item then
		state2.mode = "detail"
		state2.detailItem = item
		state2.comment = "hello"
		host_def.event(state2, { ev = "action", act = "detail.comment" }, env2.cx)
		local titles = {}
		for _, it in state2.items do
			table.insert(titles, it.repo .. ":" .. it.title)
		end
		table.sort(titles)
		eq("slice warning aborts items merge", table.concat(titles, "|"), "a/one:Old A|b/two:Old B")
		local cached = env2.kv.itemsCache.open
		local ctitles = {}
		for _, it in cached.items do
			table.insert(ctitles, it.repo .. ":" .. it.title)
		end
		table.sort(ctitles)
		eq("slice warning aborts cache merge", table.concat(ctitles, "|"), "a/one:Old A|b/two:Old B")
		eq("slice warning error text", state2.itemsError and state2.itemsError.text, "Could not refresh repository.")
	end
end)

test("part4_scoped_refresh_discards_stale_repo_callback", function()
	local repos = { "a/one", "b/two" }
	local env = make_env()
	env.kv.repos = repos
	env.kv.itemsCache = {
		open = cache_entry(repos, {
			make_api_item("a/one", 1, "Old A"),
			make_api_item("b/two", 2, "Old B"),
		}, os.time()),
	}
	local pending: { any } = {}
	env.process_handler = function(argv, _, cb)
		local q = query_arg(argv)
		if q then
			table.insert(pending, { argv = argv, cb = cb })
			return
		end
		if argv[2] == "pr" and argv[3] == "view" then
			env.json_table = make_raw_detail("a/one", 1, "Old A")
			cb({ status = 0, stdout = "{}", stderr = "", timed_out = false })
			return
		end
		cb({ status = 0, stdout = "", stderr = "", timed_out = false })
	end
	local state = new_host(env)
	local item = nil
	for _, it in state.items do
		if it.repo == "a/one" then
			item = it
			break
		end
	end
	check("race target item found", item ~= nil)
	if item then
		state.mode = "detail"
		state.detailItem = item
		state.comment = "first"
		host_def.event(state, { ev = "action", act = "detail.comment" }, env.cx)
		state.comment = "second"
		host_def.event(state, { ev = "action", act = "detail.comment" }, env.cx)
		eq("two scoped refreshes pending", #pending, 2)
		if #pending == 2 then
			env.json_table = graphql_response_for(query_arg(pending[2].argv) or "", function(entry)
				return { pullRequests = { nodes = { gql_pr(entry.repo, 1, "Fresh 2") } }, issues = { nodes = {} } }
			end)
			pending[2].cb({ status = 0, stdout = "{}", stderr = "", timed_out = false })
			env.json_table = graphql_response_for(query_arg(pending[1].argv) or "", function(entry)
				return { pullRequests = { nodes = { gql_pr(entry.repo, 1, "Stale 1") } }, issues = { nodes = {} } }
			end)
			pending[1].cb({ status = 0, stdout = "{}", stderr = "", timed_out = false })
			local titles = {}
			for _, it in state.items do
				table.insert(titles, it.repo .. ":" .. it.title)
			end
			table.sort(titles)
			eq("stale same-repo callback discarded", table.concat(titles, "|"), "a/one:Fresh 2|b/two:Old B")
			local cached = env.kv.itemsCache.open
			local cached_title = nil
			for _, it in cached.items do
				if it.repo == "a/one" then
					cached_title = it.title
				end
			end
			eq("cache keeps latest repo result", cached_title, "Fresh 2")
		end
	end
end)

test("part4_roots_change_evicts_worktree_cache_write_through", function()
	local repos = { "owner/repo" }
	local env = make_env()
	env.kv.repos = repos
	local old_checks = { { name = "checks", conclusion = "SUCCESS", status = "success" } }
	local old = make_api_item("owner/repo", 1, "Open cached", { checks = old_checks })
	local wt = make_worktree_item("/tmp/wt1", "owner/repo", "Cached WT")
	env.kv.itemsCache = {
		open = cache_entry(repos, { old }, os.time()),
		worktree = cache_entry(repos, { wt }, os.time()),
	}
	env.process_handler = function(argv, _, cb)
		local q = query_arg(argv)
		if q then
			env.json_table = graphql_response_for(q, function(entry)
				return { pullRequests = { nodes = { gql_pr(entry.repo, 1, "Open cached") } }, issues = { nodes = {} } }
			end)
			cb({ status = 0, stdout = "{}", stderr = "", timed_out = false })
			return
		end
		cb({ status = 0, stdout = "", stderr = "", timed_out = false })
	end
	local state = new_host(env)
	eq("roots env hydrated open cache", state.items[1].title, "Open cached")
	check("roots env loaded worktree cache", env.kv.itemsCache.worktree ~= nil)
	host_def.event(state, { ev = "action", act = "openSettings" }, env.cx)
	state.settingsRootsText = table.concat(util.DEFAULT_CLONE_ROOTS, "\n") .. "\n/tmp/extra-root"
	host_def.event(state, { ev = "action", act = "settings.save" }, env.cx)
	check("roots change persisted worktree eviction", env.kv.itemsCache.worktree == nil)
	eq("roots change write-through count", env.writes.itemsCache, 1)
end)

test("part4_f4_spawn_error_sanitized_and_rate_limit_repo_name_not_misclassified", function()
	local env = make_env()
	use_env(env)
	env.process_handler = function()
		error("spawn " .. BIDI .. ESC .. "[31mboom")
	end
	local fatal: any = nil
	gh.list_items({ "a/b" }, "open", function(_i: { any }, _w, f: any)
		fatal = f
	end)
	eq("spawn error list kind", fatal and fatal.kind, "missing")
	local detail = fatal and fatal.detail or ""
	check("spawn error detail stripped", detail ~= "" and string.find(detail, BIDI, 1, true) == nil and string.find(detail, ESC, 1, true) == nil and valid_utf8(detail), detail)
	local action_err: any = nil
	gh.close_item({ kind = "pr", repo = "a/b", number = 1 }, false, function(e: string?)
		action_err = e
	end)
	check("action spawn error stripped", action_err ~= nil and string.find(action_err, BIDI, 1, true) == nil and string.find(action_err, ESC, 1, true) == nil and valid_utf8(action_err), tostring(action_err))

	local env2 = make_env()
	use_env(env2)
	env2.process_handler = function(_, _, cb)
		env2.json_table = {
			errors = { { type = "NOT_FOUND", message = "Could not resolve to a Repository with the name 'owner/rate_limit'." } },
		}
		cb({ status = 0, stdout = "{}", stderr = "", timed_out = false })
	end
	local fatal2: any = nil
	gh.list_items({ "owner/rate_limit" }, "open", function(_i: { any }, _w, f: any)
		fatal2 = f
	end)
	eq("NOT_FOUND repo rate_limit is failed", fatal2 and fatal2.kind, "failed")

	local env3 = make_env()
	use_env(env3)
	env3.process_handler = function(_, _, cb)
		env3.json_table = {
			errors = { { type = "NOT_FOUND", message = "owner/rate_limit has no access" } },
		}
		cb({ status = 0, stdout = "{}", stderr = "", timed_out = false })
	end
	local fatal3: any = nil
	gh.list_items({ "owner/rate_limit" }, "open", function(_i: { any }, _w, f: any)
		fatal3 = f
	end)
	eq("NOT_FOUND structured type excludes rate limit", fatal3 and fatal3.kind, "failed")

	local env3b = make_env()
	use_env(env3b)
	env3b.process_handler = function(_, _, cb)
		env3b.json_table = {
			errors = { { message = "owner/rate_limit is unavailable" } },
		}
		cb({ status = 0, stdout = "{}", stderr = "", timed_out = false })
	end
	local fatal3b: any = nil
	gh.list_items({ "owner/rate_limit" }, "open", function(_i: { any }, _w, f: any)
		fatal3b = f
	end)
	eq("untyped repo name rate_limit is failed", fatal3b and fatal3b.kind, "failed")

	local env4 = make_env()
	use_env(env4)
	env4.process_handler = function(_, _, cb)
		cb({ status = 1, stdout = "", stderr = "Could not resolve repository owner/rate_limit: not found", timed_out = false })
	end
	local err4: any = nil
	gh.close_item({ kind = "pr", repo = "owner/rate_limit", number = 1 }, false, function(e: string?)
		err4 = e
	end)
	check("stderr repo name not rate limit", err4 ~= nil and string.find(string.lower(err4), "rate limit reached", 1, true) == nil, tostring(err4))

	local env5 = make_env()
	use_env(env5)
	env5.process_handler = function(_, _, cb)
		cb({ status = 1, stdout = "", stderr = "HTTP 429 Too Many Requests", timed_out = false })
	end
	local err5: any = nil
	gh.close_item({ kind = "pr", repo = "a/b", number = 1 }, false, function(e: string?)
		err5 = e
	end)
	has("HTTP 429 still classifies rate limit", tostring(err5 or ""), "GitHub API rate limit reached.")
end)

test("part4_two_panes_share_one_list_poll", function()
	local repos = { "a/b" }
	local env = make_env()
	env.kv.repos = repos
	env.process_handler = function(argv, _, cb)
		if argv[1] == "gh" and argv[2] == "api" and argv[3] == "graphql" then
			local q = query_arg(argv) or ""
			env.json_table = graphql_response_for(q, function(entry)
				return {
					pullRequests = { nodes = { gql_pr(entry.repo, 1, "PR one", { headRefName = "feat/x" }) } },
					issues = { nodes = {} },
				}
			end)
		end
		cb({ status = 0, stdout = if argv[1] == "git" then "" else "{}", stderr = "", timed_out = false })
	end
	local first = new_host(env)
	local cx2 = table.clone(env.cx)
	cx2.pane = 78
	env.panes = { { pane = 77 }, { pane = 78 } }
	local second = host_def.init(cx2, {}, nil)
	second.cx = cx2
	local graphql_calls = 0
	for _, argv in env.calls do
		if argv[1] == "gh" and argv[2] == "api" and argv[3] == "graphql" then
			graphql_calls += 1
		end
	end
	eq("two panes share one list fetch", graphql_calls, 1)
	eq("first pane has list items", #first.items, 1)
	eq("second pane has list items", #second.items, 1)
end)

-- Start page -----------------------------------------------------------------

test("start_multiline_prompt_edit_and_submit", function()
	local env = make_env()
	env.kv.repos = { "acme/one" }
	env.process_handler = empty_process(env)
	local state = new_start_host(env)
	eq("start mode", state.mode, "start")
	eq("initial focus", state.focus, "startPrompt")
	eq("default repo", state.startRepo, "acme/one")
	local focus_seen = false
	for _, ops in env.frames do
		for _, op in ops do
			if op[1] == "focus" and op[2] == "main.startpage.startcomposer.startPrompt" then
				focus_seen = true
			end
		end
	end
	check("initial focus frame", focus_seen)

	host_def.key(state, { name = "paste", text = "alpha beta" }, env.cx)
	host_def.key(state, { name = "enter", shift = true }, env.cx)
	host_def.key(state, { name = "paste", text = "second" }, env.cx)
	eq("multiline prompt", state.startPrompt, "alpha beta\nsecond")
	eq("cursor at end", state.startPromptCursor, 17)

	host_def.key(state, { name = "left" }, env.cx)
	host_def.key(state, { name = "left" }, env.cx)
	host_def.key(state, { name = "backspace" }, env.cx)
	eq("backspace removes char", state.startPrompt, "alpha beta\nsecnd")
	eq("cursor after backspace", state.startPromptCursor, 14)
	host_def.key(state, { name = "delete" }, env.cx)
	eq("delete removes next char", state.startPrompt, "alpha beta\nsecd")
	eq("cursor after delete", state.startPromptCursor, 14)
	host_def.key(state, { name = "home" }, env.cx)
	eq("home to line start", state.startPromptCursor, 11)
	host_def.key(state, { name = "end" }, env.cx)
	eq("end to line end", state.startPromptCursor, 15)
	host_def.key(state, { name = "up" }, env.cx)
	eq("up keeps column", state.startPromptCursor, 4)
	host_def.key(state, { name = "down" }, env.cx)
	eq("down keeps column", state.startPromptCursor, 15)

	host_def.key(state, { name = "paste", text = " 😀" }, env.cx)
	eq("emoji prompt", state.startPrompt, "alpha beta\nsecd 😀")
	eq("emoji cursor", state.startPromptCursor, 18)
	host_def.key(state, { name = "left" }, env.cx)
	eq("left skips emoji", state.startPromptCursor, 16)
	host_def.key(state, { name = "left" }, env.cx)
	eq("left over space", state.startPromptCursor, 15)
	host_def.key(state, { name = "right" }, env.cx)
	eq("right over space", state.startPromptCursor, 16)
	host_def.key(state, { name = "right" }, env.cx)
	eq("right skips emoji", state.startPromptCursor, 18)
	host_def.key(state, { name = "backspace" }, env.cx)
	eq("backspace removes emoji", state.startPrompt, "alpha beta\nsecd ")
	eq("cursor after emoji backspace", state.startPromptCursor, 16)

	host_def.key(state, { name = "enter" }, env.cx)
	eq("submits to new worktree", state.mode, "newWorktree")
	eq("nwNote summarized", state.nwNote, "alpha beta secd")
	eq("nwSeedPrompt full multiline", state.nwSeedPrompt, "alpha beta\nsecd")
	eq("prompt cleared", state.startPrompt, "")
	eq("cursor reset", state.startPromptCursor, 0)
	eq("recent recorded", state.recentRepos[1], "acme/one")
end)

test("start_modes_navigation_and_completion_reset", function()
	local env = make_env()
	env.kv.repos = { "acme/one" }
	env.process_handler = empty_process(env)
	local state = new_start_host(env)

	host_def.event(state, { ev = "action", act = "start.mode", value = "pr" }, env.cx)
	eq("pr mode", state.startMode, "pr")
	eq("mode focus prompt", state.focus, "startPrompt")
	host_def.key(state, { name = "paste", text = "fix bug" }, env.cx)
	host_def.key(state, { name = "enter", shift = true }, env.cx)
	host_def.key(state, { name = "paste", text = "second line" }, env.cx)
	eq("pr multiline prompt", state.startPrompt, "fix bug\nsecond line")
	host_def.key(state, { name = "enter" }, env.cx)
	eq("pr submits to list", state.mode, "list")
	eq("pr query summarized", state.query, "fix bug second line")
	eq("pr prompt cleared", state.startPrompt, "")

	state.mode = "start"
	state.startMode = "repo"
	state.focus = "startPrompt"
	state.startPrompt = "my-new-repo"
	host_def.key(state, { name = "enter" }, env.cx)
	eq("repo mode opens newRepo", state.mode, "newRepo")
	eq("repo name prefilled", state.nrName, "my-new-repo")

	host_def.event(state, { ev = "action", act = "newRepo.back" }, env.cx)
	eq("newRepo back returns to start", state.mode, "start")
	eq("newRepo back focus", state.focus, "startPrompt")

	host_def.event(state, { ev = "action", act = "newWorktree" }, env.cx)
	eq("opens newWorktree", state.mode, "newWorktree")
	host_def.event(state, { ev = "action", act = "newWorktree.back" }, env.cx)
	eq("newWorktree back returns to start", state.mode, "start")
	eq("newWorktree back focus", state.focus, "startPrompt")

	host_def.event(state, { ev = "action", act = "openSettings" }, env.cx)
	eq("opens settings", state.mode, "settings")
	host_def.event(state, { ev = "action", act = "settings.back" }, env.cx)
	eq("settings back returns to start", state.mode, "start")
	eq("settings back focus", state.focus, "startPrompt")

	host_def.event(state, { ev = "action", act = "openPicker" }, env.cx)
	eq("opens picker", state.mode, "picker")
	host_def.event(state, { ev = "action", act = "picker.back" }, env.cx)
	eq("picker back returns to start", state.mode, "start")
	eq("picker back focus", state.focus, "startPrompt")

	state.startCompKind = "skill"
	state.startCompItems = { { label = "s1", value = "s1", detail = "d1" } }
	state.startCompQuery = "s"
	state.startRepoOpen = true
	state.startRepoQuery = "q"
	state.startRepoActive = "acme/one"
	state.startError = "boom"
	host_def.event(state, { ev = "action", act = "start.mode", value = "worktree" }, env.cx)
	eq("mode switch clears comp kind", state.startCompKind, nil)
	eq("mode switch clears comp items", #state.startCompItems, 0)
	eq("mode switch closes repo menu", state.startRepoOpen, false)
	eq("mode switch clears repo query", state.startRepoQuery, "")
	eq("mode switch clears repo active", state.startRepoActive, nil)
	eq("mode switch clears error", state.startError, nil)
	eq("mode switch focuses prompt", state.focus, "startPrompt")
end)

test("start_repo_selector_recent_and_views", function()
	local env = make_env()
	env.kv.repos = { "acme/one", "acme/two" }
	env.kv.recentRepos = { "acme/two", "No project", "bad", "acme/one", "ACME/TWO" }
	env.process_handler = empty_process(env)
	local state = new_start_host(env)
	eq("recent filtered and deduped", table.concat(state.recentRepos, ","), "acme/two,acme/one")
	local parsed = util.parse_recent_repos({ "acme/two", "No project", "bad", "ACME/TWO" }, 12)
	eq("recent parser rejects invalid and dedupes", table.concat(parsed, ","), "acme/two")
	eq("default repo recent first", state.startRepo, "acme/two")

	host_def.event(state, { ev = "toggle", id = "main.startpage.startcomposer.startRepo", open = true }, env.cx)
	eq("repo menu open", state.startRepoOpen, true)
	eq("repo menu clears focus", state.focus, nil)
	eq("repo menu active default", state.startRepoActive, "acme/two")
	local last_ops = env.frames[#env.frames]
	check("repo menu clears native focus", last_ops ~= nil and last_ops[1][1] == "focus" and last_ops[1][2] == "null")
	host_def.key(state, { name = "down" }, env.cx)
	eq("repo menu down", state.startRepoActive, "acme/one")
	host_def.key(state, { name = "enter" }, env.cx)
	eq("repo menu selects", state.startRepo, "acme/one")
	eq("repo menu closes", state.startRepoOpen, false)
	eq("repo menu restores focus", state.focus, "startPrompt")
	eq("selection updates recent", state.recentRepos[1], "acme/one")
	eq("selection persists recent", env.kv.recentRepos[1], "acme/one")

	host_def.event(state, { ev = "toggle", id = "main.startpage.startcomposer.startRepo", open = true }, env.cx)
	host_def.key(state, { name = "paste", text = "TWO" }, env.cx)
	eq("repo query typed", state.startRepoQuery, "TWO")
	local filtered = views.start_repo_entries(state)
	eq("repo query filters", #filtered, 1)
	eq("repo query match", filtered[1].repo, "acme/two")
	host_def.key(state, { name = "enter" }, env.cx)
	eq("repo query select", state.startRepo, "acme/two")

	host_def.event(state, { ev = "toggle", id = "main.startpage.startcomposer.startRepo", open = true }, env.cx)
	host_def.key(state, { name = "escape" }, env.cx)
	eq("repo menu escape closes", state.startRepoOpen, false)
	eq("repo menu escape restores focus", state.focus, "startPrompt")

	host_def.event(state, { ev = "change", id = "main.startpage.startcomposer.startRepo", value = "nope/repo" }, env.cx)
	eq("invalid repo change ignored", state.startRepo, "acme/two")
	host_def.event(state, { ev = "change", id = "main.startpage.startcomposer.startRepo", value = "acme/one" }, env.cx)
	eq("valid repo change selects", state.startRepo, "acme/one")
	host_def.event(state, { ev = "action", act = "start.recent", value = "acme/two" }, env.cx)
	eq("recent chip selects", state.startRepo, "acme/two")

	-- An open repo menu must win over stale editor focus.
	state.startRepoOpen = true
	state.startRepoQuery = ""
	state.startRepoActive = "acme/two"
	state.focus = "startPrompt"
	state.startPrompt = ""
	host_def.key(state, { name = "paste", text = "acme" }, env.cx)
	eq("open repo menu routes keys to query", state.startRepoQuery, "acme")
	eq("open repo menu does not edit prompt", state.startPrompt, "")
	host_def.key(state, { name = "escape" }, env.cx)
	eq("open repo menu escape closes", state.startRepoOpen, false)
	eq("open repo menu escape restores focus", state.focus, "startPrompt")

	local view = views.start(state, env.cx)
	check("no nextMode action", not tree_has_text(view.main, "start.nextMode"))
	check("recent chips rendered", tree_has_text(view.main, "start-recent-chip"))
	check("repo select rendered", find_node(view.main, "startRepo") ~= nil)
	check("no footer repo duplicate", not tree_has_text(view.main, "start.footerRepo"))
	state.startCompKind = "skill"
	state.startCompItems = { { label = "s1", value = "s1", detail = "d1" } }
	state.startCompSelected = 1
	local view2 = views.start(state, env.cx)
	local comp = find_node(view2.main, "startcomp")
	check("completion list rendered", comp ~= nil)
	if comp then
		eq("completion selected id", comp.p.selected, "main.startpage.startcompwrap.startcomp.c1")
	end
end)

test("start_clone_scan_and_stale_file_generation", function()
	local env = make_env()
	env.kv.repos = { "acme/one" }
	env.kv.cloneRoots = { "/tmp/clones" }
	env.process_handler = function(argv, _, cb)
		if argv[1] == "sh" then
			cb({
				status = 0,
				stdout = "/tmp/clones/two\tgit@github.com:acme/two.git\n/tmp/clones/local\t\n",
				stderr = "",
				timed_out = false,
			})
			return
		end
		local q = query_arg(argv)
		if q then
			env.json_table = graphql_response_for(q)
			cb({ status = 0, stdout = "{}", stderr = "", timed_out = false })
			return
		end
		cb({ status = 0, stdout = "", stderr = "", timed_out = false })
	end
	local state = new_start_host(env)
	eq("clone scan count", #state.startCloneList, 2)
	local by_repo: { [string]: string } = {}
	for _, c in state.startCloneList do
		by_repo[c.repo] = c.path
	end
	eq("clone remote repo path", by_repo["acme/two"], "/tmp/clones/two")
	eq("clone local folder path", by_repo["local"], "/tmp/clones/local")
	eq("clone scan no error", state.startCloneError, nil)
	host_def.event(state, { ev = "change", id = "main.startpage.startcomposer.startRepo", value = "local" }, env.cx)
	eq("local clone selectable", state.startRepo, "local")

	state.startClones = { ["acme/one"] = "/tmp/one", ["acme/two"] = "/tmp/two" }
	state.startCloneList = {
		{ repo = "acme/one", path = "/tmp/one" },
		{ repo = "acme/two", path = "/tmp/two" },
	}
	state.startRepo = "acme/one"
	state.startPrompt = ""
	state.startPromptCursor = 0
	state.focus = "startPrompt"
	local pending: { any } = {}
	env.process_handler = function(argv, _, cb)
		if argv[1] == "git" and argv[4] == "ls-files" then
			table.insert(pending, { root = argv[3], cb = cb })
			return
		end
		cb({ status = 0, stdout = "", stderr = "", timed_out = false })
	end
	host_def.key(state, { name = "paste", text = "@" }, env.cx)
	eq("first file load pending", #pending, 1)
	eq("first file load root", pending[1].root, "/tmp/one")
	host_def.event(state, { ev = "change", id = "main.startpage.startcomposer.startRepo", value = "acme/two" }, env.cx)
	eq("second file load pending", #pending, 2)
	eq("second file load root", pending[2].root, "/tmp/two")

	pending[1].cb({ status = 0, stdout = "stale.luau\n", stderr = "", timed_out = false })
	check("stale file load rejected", state.startFilesRoot ~= "/tmp/one")
	eq("stale file load not stored", state.startFiles, nil)

	pending[2].cb({ status = 0, stdout = "fresh.luau\nother.luau\n", stderr = "", timed_out = false })
	eq("fresh file load root", state.startFilesRoot, "/tmp/two")
	eq("fresh file load count", #state.startFiles, 2)
	eq("fresh file load first", state.startFiles[1], "fresh.luau")
	eq("file completion active", state.startCompKind, "file")
	local labels = {}
	for _, it in state.startCompItems do
		table.insert(labels, it.label)
	end
	check("file completion includes fresh", table.concat(labels, ",") == "fresh.luau,other.luau")
end)

test("start_skill_completion_sanitizes", function()
	local env = make_env()
	env.kv.repos = { "acme/one" }
	env.getenv_map = { HOME = "/home/test" }
	env.fs_lists = { ["/home/test/.agents/skills"] = { "deploy", "bad name", "../evil" } }
	env.fs_exists = { ["/home/test/.agents/skills/deploy/SKILL.md"] = true }
	env.fs_reads = { ["/home/test/.agents/skills/deploy/SKILL.md"] = "---\ndescription: Deploy app safely\n---\n" }
	env.process_handler = empty_process(env)
	local state = new_start_host(env)
	state.focus = "startPrompt"
	state.startPrompt = ""
	state.startPromptCursor = 0
	host_def.event(state, { ev = "action", act = "start.skills" }, env.cx)
	eq("skill trigger inserted", state.startPrompt, "/")
	eq("skill completion kind", state.startCompKind, "skill")
	eq("only valid skills listed", #state.startCompItems, 1)
	eq("skill label", state.startCompItems[1].label, "deploy")
	eq("skill description summarized", state.startCompItems[1].detail, "Deploy app safely")
	eq("skill cursor after trigger", state.startPromptCursor, 1)
	host_def.event(state, { ev = "action", act = "start.files" }, env.cx)
	eq("files action switches completion kind", state.startCompKind, "file")
end)

test("start_image_path_paste_attach_remove_and_forward", function()
	local env = make_env()
	env.kv.repos = { "acme/one" }
	env.process_handler = empty_process(env)
	local png = string.char(137, 80, 78, 71, 13, 10, 26, 10) .. "rest"
	local jpg = string.char(255, 216, 255) .. "rest"
	local webp = "RIFF1234WEBPrest"
	local gif = "GIF89arest"
	local first = "/tmp/shot one.png"
	local second = "/tmp/two.jpg"
	local third = "/tmp/three.webp"
	local fourth = "/tmp/four.gif"
	env.fs_exists = { [first] = true, [second] = true, [third] = true, [fourth] = true }
	env.fs_reads = { [first] = png, [second] = jpg, [third] = webp, [fourth] = gif }
	local state = new_start_host(env)

	-- Tern's file paste hands live surfaces absolute, backslash-escaped paths.
	host_def.key(state, { name = "paste", text = "/tmp/shot\\ one.png" }, env.cx)
	eq("pasted image attached", #state.startImages, 1)
	eq("pasted image canonical path", state.startImages[1].path, first)
	eq("pasted image name", state.startImages[1].name, "shot one.png")
	eq("pasted image mime", state.startImages[1].mime, "image/png")
	eq("pasted image size", state.startImages[1].size, #png)
	eq("image paste leaves prompt empty", state.startPrompt, "")
	eq("image paste clears error", state.startError, nil)

	local view = views.start(state, env.cx)
	local tray = find_node(view.main, "startimages")
	check("attachment tray rendered", tray ~= nil)
	local pill = find_node(view.main, "i1")
	check("attachment pill rendered", pill ~= nil and pill.kind == "attachment")
	if pill then
		eq("attachment pill variant", pill.p.variant, "pill")
		eq("attachment pill name", pill.p.name, "shot one.png")
		eq("attachment pill removable", pill.p.removable, true)
	end

	host_def.key(state, { name = "paste", text = second .. "\n" .. third }, env.cx)
	eq("multiple pasted images attached", #state.startImages, 3)
	eq("second image path", state.startImages[2].path, second)
	eq("third image path", state.startImages[3].path, third)
	host_def.key(state, { name = "paste", text = second }, env.cx)
	eq("duplicate image ignored", #state.startImages, 3)

	local second_id = state.startImages[2].id
	host_def.event(state, { ev = "action", id = "main.startpage.startcomposer.startimages." .. second_id, act = "remove" }, env.cx)
	eq("removed image count", #state.startImages, 2)
	eq("first image kept after remove", state.startImages[1].path, first)
	eq("third image keeps its stable id", state.startImages[2].id, "i3")
	eq("third image shifted after remove", state.startImages[2].path, third)
	eq("remove restores prompt focus", state.focus, "startPrompt")
	local focus_ops = env.frames[#env.frames]
	check("remove focuses start prompt", focus_ops ~= nil and focus_ops[1][1] == "focus" and focus_ops[1][2] == "main.startpage.startcomposer.startPrompt")
	local view2 = views.start(state, env.cx)
	local kept = find_node(view2.main, "i3")
	check("remaining pill keeps its id and name", kept ~= nil and kept.p.name == "three.webp")
	check("removed pill gone", find_node(view2.main, second_id) == nil)

	host_def.key(state, { name = "paste", text = "fix the login form" }, env.cx)
	eq("text paste with images keeps prompt", state.startPrompt, "fix the login form")
	host_def.key(state, { name = "paste", text = fourth }, env.cx)
	eq("image added beside prompt", #state.startImages, 3)
	eq("prompt unchanged by image", state.startPrompt, "fix the login form")

	host_def.key(state, { name = "enter" }, env.cx)
	eq("image start opens new worktree", state.mode, "newWorktree")
	eq("worktree note stays prompt summary", state.nwNote, "fix the login form")
	eq("worktree seed includes prompt and images", state.nwSeedPrompt, "fix the login form\n\nAttached image files:\n- /tmp/shot one.png\n- /tmp/three.webp\n- /tmp/four.gif")
	eq("submit clears images", #state.startImages, 0)

	local only_state = new_start_host(env)
	host_def.key(only_state, { name = "paste", text = "/tmp/shot\\ one.png" }, env.cx)
	host_def.key(only_state, { name = "enter" }, env.cx)
	eq("image-only start opens new worktree", only_state.mode, "newWorktree")
	eq("image-only note empty", only_state.nwNote, "")
	eq("image-only seed has image list", only_state.nwSeedPrompt, "Attached image files:\n- /tmp/shot one.png")
end)

test("start_image_paste_validation_modes_and_empty_clipboard", function()
	local env = make_env()
	env.kv.repos = { "acme/one" }
	env.process_handler = empty_process(env)
	local png = string.char(137, 80, 78, 71, 13, 10, 26, 10) .. "rest"
	local jpg = string.char(255, 216, 255) .. "rest"
	local valid = "/tmp/valid.png"
	env.fs_exists = {
		[valid] = true,
		["/tmp/fake.png"] = true,
		["/tmp/mismatch.jpg"] = true,
		["/tmp/link.png"] = true,
		["/tmp/big.png"] = true,
	}
	env.fs_reads = {
		[valid] = png,
		["/tmp/fake.png"] = "not an image",
		["/tmp/mismatch.jpg"] = png,
	}
	env.fs_read_errors = {
		["/tmp/link.png"] = "read: not a regular file",
		["/tmp/big.png"] = "read: over bound",
	}
	local state = new_start_host(env)

	host_def.key(state, { name = "paste", text = "" }, env.cx)
	check("empty paste explains Wayland clipboard requirement", type(state.startError) == "string" and string.find(state.startError, "WAYLAND_DISPLAY", 1, true) ~= nil, tostring(state.startError))
	eq("empty paste does not insert space", state.startPrompt, "")
	eq("empty paste attaches nothing", #state.startImages, 0)
	local view = views.start(state, env.cx)
	check("empty paste error visible", tree_has_text(view.main, "WAYLAND_DISPLAY"))

	host_def.key(state, { name = "paste", text = "line one\nline two" }, env.cx)
	eq("multiline text paste preserved", state.startPrompt, "line one\nline two")
	eq("text paste clears error", state.startError, nil)
	state.startPrompt = ""
	state.startPromptCursor = 0

	host_def.key(state, { name = "paste", text = "/tmp/notes.txt" }, env.cx)
	eq("non-image path stays prompt text", state.startPrompt, "/tmp/notes.txt")
	state.startPrompt = ""
	state.startPromptCursor = 0

	local failures = {
		{ "shot.png", "absolute" },
		{ "/tmp/../etc/passwd.png", ".." },
		{ "/tmp/missing.png", "not found" },
		{ "/tmp/fake.png", "not a valid" },
		{ "/tmp/mismatch.jpg", "not a valid" },
		{ "/tmp/link.png", "10 MB" },
		{ "/tmp/big.png", "10 MB" },
		{ "/tmp/bad\1.png", "control" },
	}
	for _, case in failures do
		host_def.key(state, { name = "paste", text = case[1] }, env.cx)
		check("image rejected: " .. case[1], type(state.startError) == "string" and string.find(state.startError, case[2], 1, true) ~= nil, tostring(state.startError))
		eq("rejected image count: " .. case[1], #state.startImages, 0)
		eq("rejected image leaves prompt: " .. case[1], state.startPrompt, "")
	end

	host_def.key(state, { name = "paste", text = valid }, env.cx)
	eq("valid image attached before mode switch", #state.startImages, 1)
	host_def.event(state, { ev = "action", act = "start.mode", value = "pr" }, env.cx)
	eq("mode switch clears images", #state.startImages, 0)
	host_def.key(state, { name = "paste", text = valid }, env.cx)
	eq("image rejected outside worktree mode", state.startError, "Images can only be attached in New worktree mode.")
	eq("mode image paste attaches nothing", #state.startImages, 0)
	eq("mode image paste leaves prompt", state.startPrompt, "")

	host_def.event(state, { ev = "action", act = "start.mode", value = "worktree" }, env.cx)
	host_def.key(state, { name = "paste", text = valid }, env.cx)
	eq("valid image reattached in worktree mode", #state.startImages, 1)
	local attached_id = state.startImages[1].id
	host_def.event(state, { ev = "action", id = "main.startpage.startcomposer.startimages." .. attached_id, act = "remove" }, env.cx)
	eq("last image removed", #state.startImages, 0)
	local view2 = views.start(state, env.cx)
	check("empty tray hidden after last remove", find_node(view2.main, "startimages") == nil)
	host_def.event(state, { ev = "action", id = "main.startpage.startcomposer.startimages.i99", act = "remove" }, env.cx)
	eq("stale remove is a no-op", #state.startImages, 0)

	local many = {}
	for i = 1, 8 do
		local path = "/tmp/cap" .. tostring(i) .. ".png"
		env.fs_exists[path] = true
		env.fs_reads[path] = png
		table.insert(many, path)
	end
	local ninth = "/tmp/cap9.png"
	env.fs_exists[ninth] = true
	env.fs_reads[ninth] = png
	host_def.key(state, { name = "paste", text = table.concat(many, "\n") }, env.cx)
	eq("eight images attach in one paste", #state.startImages, 8)
	host_def.key(state, { name = "paste", text = ninth }, env.cx)
	eq("ninth image rejected at cap", #state.startImages, 8)
	check("cap error shown", type(state.startError) == "string" and string.find(state.startError, "up to 8 images", 1, true) ~= nil, tostring(state.startError))
end)

local function make_clipboard_env(): any
	local env = make_env()
	env.kv.repos = { "acme/one" }
	env.getenv_map = {
		WAYLAND_DISPLAY = "wayland-1",
		XDG_RUNTIME_DIR = "/run/user/1000",
		HOME = "/home/alice",
	}
	env.fs_exists = { ["/usr/bin/wl-paste"] = true }
	env.fs_reads = {}
	env.clip_types = "image/png\n"
	env.clip_bytes = string.char(137, 80, 78, 71, 13, 10, 26, 10) .. "rest"
	env.clip_saves = {}
	env.clip_read_mimes = {}
	env.clip_async = {}
	env.process_handler = function(argv: { string }, opts: any, cb: (any) -> ())
		local first = argv[1] or ""
		if first == "/usr/bin/wl-paste" or first == "wl-paste" then
			if argv[2] == "--list-types" then
				if env.clip_list_spawn_error then
					error(env.clip_list_spawn_error, 0)
				end
				if env.clip_hold_list then
					table.insert(env.clip_async, { kind = "list", cb = cb })
					return
				end
				cb(env.clip_list_result or { status = 0, stdout = env.clip_types, stderr = "", timed_out = false })
				return
			end
			if argv[2] == "--no-newline" and argv[3] == "--type" then
				table.insert(env.clip_read_mimes, argv[4])
				if env.clip_read_spawn_error then
					error(env.clip_read_spawn_error, 0)
				end
				cb(env.clip_read_result or { status = 0, stdout = env.clip_bytes, stderr = "", timed_out = false })
				return
			end
		end
		if first == "/bin/sh" and argv[2] == "-c" and argv[4] == "git-tasks-paste" then
			local path = argv[6]
			table.insert(env.clip_saves, { argv = argv, opts = opts, dir = argv[5], path = path })
			if env.clip_save_status and env.clip_save_status ~= 0 then
				cb({ status = env.clip_save_status, stdout = "", stderr = "", timed_out = false })
				return
			end
			if env.clip_save_timeout then
				cb({ status = -1, stdout = "", stderr = "", timed_out = true })
				return
			end
			env.fs_exists[path] = true
			env.fs_reads[path] = if env.clip_save_bytes ~= nil then env.clip_save_bytes else (opts and opts.stdin or "")
			cb({ status = 0, stdout = "", stderr = "", timed_out = false })
			return
		end
		local q = query_arg(argv)
		if q then
			env.json_table = graphql_response_for(q)
			cb({ status = 0, stdout = "{}", stderr = "", timed_out = false })
			return
		end
		cb({ status = 0, stdout = "", stderr = "", timed_out = false })
	end
	return env
end

test("start_clipboard_paste_happy_path_mimes", function()
	local cases = {
		{ mime = "image/png", ext = "png", bytes = string.char(137, 80, 78, 71, 13, 10, 26, 10) .. "png-body" },
		{ mime = "image/jpeg", ext = "jpg", bytes = string.char(255, 216, 255) .. "jpg-body" },
		{ mime = "image/gif", ext = "gif", bytes = "GIF89a" .. "gif-body" },
		{ mime = "image/webp", ext = "webp", bytes = "RIFF1234WEBP" .. "webp-body" },
	}
	for _, case in cases do
		local env = make_clipboard_env()
		env.clip_types = "text/plain\nimage/svg+xml\n" .. case.mime .. "\n"
		env.clip_bytes = case.bytes
		local state = new_start_host(env)
		env.calls = {}
		env.process_opts = {}
		local renders_before = env.renders
		host_def.key(state, { name = "paste", text = "" }, env.cx)
		eq("clipboard attached " .. case.mime, #state.startImages, 1)
		local img = state.startImages[1]
		if not img then
			return
		end
		eq("clipboard mime " .. case.mime, img.mime, case.mime)
		eq("clipboard size " .. case.mime, img.size, #case.bytes)
		eq("clipboard name " .. case.mime, img.name, string.match(img.path, "([^/]+)$"))
		eq("clipboard prompt untouched " .. case.mime, state.startPrompt, "")
		eq("clipboard error cleared " .. case.mime, state.startError, nil)
		eq("clipboard pending cleared " .. case.mime, state.startClipPending, false)
		check(
			"clipboard path under runtime dir " .. case.mime,
			string.match(img.path, "^/run/user/1000/git%-tasks%-tern%-paste/clipboard%-%d+%-%d+%." .. case.ext .. "$") ~= nil,
			img.path
		)
		check("clipboard pill rendered " .. case.mime, find_node(views.start(state, env.cx).main, "i1") ~= nil)
		check("clipboard render called " .. case.mime, env.renders > renders_before)
		eq("clipboard read mime " .. case.mime, env.clip_read_mimes[1], case.mime)
		local list_call, read_call, save_call, save_opts = nil, nil, nil, nil
		for i, call in env.calls do
			if call[1] == "/usr/bin/wl-paste" and call[2] == "--list-types" then
				list_call = call
			elseif call[1] == "/usr/bin/wl-paste" and call[2] == "--no-newline" then
				read_call = call
			elseif call[1] == "/bin/sh" and call[4] == "git-tasks-paste" then
				save_call = call
				save_opts = env.process_opts[i]
			end
		end
		check("clipboard list call " .. case.mime, list_call ~= nil)
		check("clipboard read call " .. case.mime, read_call ~= nil and read_call[3] == "--type" and read_call[4] == case.mime)
		check("clipboard save call " .. case.mime, save_call ~= nil)
		if save_call then
			eq("clipboard save dir " .. case.mime, save_call[5], "/run/user/1000/git-tasks-tern-paste")
			eq("clipboard save path " .. case.mime, save_call[6], img.path)
			eq("clipboard save stdin " .. case.mime, save_opts and save_opts.stdin, case.bytes)
			local script = save_call[3]
			has("clipboard save script umask " .. case.mime, script, "umask 077")
			has("clipboard save script dir symlink " .. case.mime, script, "[ -L \"$dir\" ]")
			has("clipboard save script file symlink " .. case.mime, script, "[ -L \"$file\" ]")
			has("clipboard save script dir mode " .. case.mime, script, "chmod 700")
			has("clipboard save script file mode " .. case.mime, script, "chmod 600")
			has("clipboard save script noclobber " .. case.mime, script, "set -C")
			has("clipboard save script prune " .. case.mime, script, "-mmin +10080")
			lacks("clipboard save script no path interpolation " .. case.mime, script, img.path)
			lacks("clipboard save script no mime interpolation " .. case.mime, script, case.mime)
		end
		host_def.key(state, { name = "enter" }, env.cx)
		eq("clipboard seed path " .. case.mime, state.nwSeedPrompt, "Attached image files:\n- " .. img.path)
	end
end)

test("start_clipboard_paste_type_selection_and_fallbacks", function()
	local env = make_clipboard_env()
	env.clip_types = "image/webp\nimage/svg+xml\nimage/gif\nimage/png\n"
	env.clip_bytes = string.char(137, 80, 78, 71, 13, 10, 26, 10) .. "x"
	local state = new_start_host(env)
	env.calls = {}
	host_def.key(state, { name = "paste", text = "" }, env.cx)
	eq("clipboard priority picks png", state.startImages[1] and state.startImages[1].mime, "image/png")
	eq("clipboard priority read mime", env.clip_read_mimes[1], "image/png")

	local env2 = make_clipboard_env()
	env2.clip_types = "image/svg+xml\ntext/plain\n"
	local state2 = new_start_host(env2)
	env2.calls = {}
	host_def.key(state2, { name = "paste", text = "" }, env2.cx)
	check("svg only rejected", type(state2.startError) == "string" and string.find(state2.startError, "does not contain a supported image", 1, true) ~= nil, tostring(state2.startError))
	eq("svg only attaches nothing", #state2.startImages, 0)
	eq("svg only does not read image", #env2.clip_read_mimes, 0)
	eq("svg only does not save", #env2.clip_saves, 0)

	local env3 = make_clipboard_env()
	env3.clip_types = "image/png\n"
	env3.clip_bytes = "GIF89a12"
	local state3 = new_start_host(env3)
	env3.calls = {}
	host_def.key(state3, { name = "paste", text = "" }, env3.cx)
	check("magic mismatch rejected", type(state3.startError) == "string" and string.find(state3.startError, "does not match", 1, true) ~= nil, tostring(state3.startError))
	eq("magic mismatch attaches nothing", #state3.startImages, 0)
	eq("magic mismatch does not save", #env3.clip_saves, 0)

	local env4 = make_clipboard_env()
	env4.clip_bytes = ""
	local state4 = new_start_host(env4)
	host_def.key(state4, { name = "paste", text = "" }, env4.cx)
	check("empty clipboard image rejected", type(state4.startError) == "string" and string.find(state4.startError, "empty", 1, true) ~= nil, tostring(state4.startError))
	eq("empty clipboard image attaches nothing", #state4.startImages, 0)

	local env5 = make_clipboard_env()
	env5.clip_bytes = string.rep("A", 10 * 1024 * 1024 + 1)
	local state5 = new_start_host(env5)
	env5.calls = {}
	host_def.key(state5, { name = "paste", text = "" }, env5.cx)
	check("oversize clipboard rejected", type(state5.startError) == "string" and string.find(state5.startError, "larger than 10 MB", 1, true) ~= nil, tostring(state5.startError))
	eq("oversize clipboard attaches nothing", #state5.startImages, 0)
	eq("oversize clipboard does not save", #env5.clip_saves, 0)

	local env6 = make_clipboard_env()
	env6.clip_read_result = { status = 1, stdout = "", stderr = "read failed", timed_out = false }
	local state6 = new_start_host(env6)
	env6.calls = {}
	host_def.key(state6, { name = "paste", text = "" }, env6.cx)
	check("read non-zero rejected", type(state6.startError) == "string" and string.find(state6.startError, "Could not read the clipboard image", 1, true) ~= nil, tostring(state6.startError))
	eq("read non-zero attaches nothing", #state6.startImages, 0)

	local env7 = make_clipboard_env()
	env7.clip_list_spawn_error = "No such file or directory"
	local state7 = new_start_host(env7)
	env7.calls = {}
	host_def.key(state7, { name = "paste", text = "" }, env7.cx)
	check("missing wl-paste fallback", type(state7.startError) == "string" and string.find(state7.startError, "wl-paste", 1, true) ~= nil, tostring(state7.startError))
	eq("missing wl-paste attaches nothing", #state7.startImages, 0)

	local env8 = make_clipboard_env()
	env8.getenv_map = { XDG_RUNTIME_DIR = "/run/user/1000", HOME = "/home/alice" }
	local state8 = new_start_host(env8)
	env8.calls = {}
	host_def.key(state8, { name = "paste", text = "" }, env8.cx)
	check("no Wayland session fallback", type(state8.startError) == "string" and string.find(state8.startError, "WAYLAND_DISPLAY", 1, true) ~= nil, tostring(state8.startError))
	eq("no Wayland session runs no process", #env8.calls, 0)
	eq("no Wayland session attaches nothing", #state8.startImages, 0)

	local env9 = make_clipboard_env()
	env9.getenv_map = { WAYLAND_DISPLAY = "wayland-1", HOME = "/home/alice" }
	local state9 = new_start_host(env9)
	env9.calls = {}
	host_def.key(state9, { name = "paste", text = "" }, env9.cx)
	check(
		"clipboard falls back to HOME cache dir",
		state9.startImages[1] ~= nil and string.match(state9.startImages[1].path, "^/home/alice/%.cache/git%-tasks%-tern%-paste/clipboard%-%d+%-%d+%.png$") ~= nil,
		state9.startImages[1] and state9.startImages[1].path or tostring(state9.startError)
	)

	host_def.event(state, { ev = "action", act = "start.mode", value = "pr" }, env.cx)
	env.calls = {}
	host_def.key(state, { name = "paste", text = "" }, env.cx)
	eq("clipboard paste rejected outside worktree mode", state.startError, "Images can only be attached in New worktree mode.")
	eq("mode clipboard paste runs no process", #env.calls, 0)
end)

test("start_clipboard_paste_private_temp_failures", function()
	local env = make_clipboard_env()
	env.clip_save_status = 42
	local state = new_start_host(env)
	env.calls = {}
	host_def.key(state, { name = "paste", text = "" }, env.cx)
	check("symlink save refusal shown", type(state.startError) == "string" and string.find(state.startError, "private regular file", 1, true) ~= nil, tostring(state.startError))
	eq("symlink save refusal attaches nothing", #state.startImages, 0)
	eq("symlink save refusal clears pending", state.startClipPending, false)

	local env2 = make_clipboard_env()
	env2.clip_save_status = 43
	local state2 = new_start_host(env2)
	host_def.key(state2, { name = "paste", text = "" }, env2.cx)
	check("save failure shown", type(state2.startError) == "string" and string.find(state2.startError, "Could not save", 1, true) ~= nil, tostring(state2.startError))
	eq("save failure attaches nothing", #state2.startImages, 0)

	local env3 = make_clipboard_env()
	env3.clip_save_timeout = true
	local state3 = new_start_host(env3)
	host_def.key(state3, { name = "paste", text = "" }, env3.cx)
	check("save timeout shown", type(state3.startError) == "string" and string.find(state3.startError, "Timed out saving", 1, true) ~= nil, tostring(state3.startError))

	local env4 = make_clipboard_env()
	env4.clip_save_bytes = string.char(137, 80, 78, 71, 13, 10, 26, 10) .. "different-bytes"
	local state4 = new_start_host(env4)
	host_def.key(state4, { name = "paste", text = "" }, env4.cx)
	check("saved image verification failure shown", type(state4.startError) == "string" and string.find(state4.startError, "Could not verify", 1, true) ~= nil, tostring(state4.startError))
	eq("saved image verification failure attaches nothing", #state4.startImages, 0)
end)

test("start_clipboard_paste_cap_and_async_guards", function()
	local env = make_clipboard_env()
	local state = new_start_host(env)
	local paths = {}
	for i = 1, 8 do
		local path = "/tmp/fill" .. tostring(i) .. ".png"
		env.fs_exists[path] = true
		env.fs_reads[path] = env.clip_bytes
		table.insert(paths, path)
	end
	host_def.key(state, { name = "paste", text = table.concat(paths, "\n") }, env.cx)
	eq("eight fill images attached", #state.startImages, 8)
	env.calls = {}
	env.process_opts = {}
	host_def.key(state, { name = "paste", text = "" }, env.cx)
	check("cap error before wl-paste", type(state.startError) == "string" and string.find(state.startError, "up to 8 images", 1, true) ~= nil, tostring(state.startError))
	eq("cap blocks all clipboard processes", #env.calls, 0)
	eq("cap keeps existing images", #state.startImages, 8)

	local env2 = make_clipboard_env()
	env2.clip_hold_list = true
	local state2 = new_start_host(env2)
	env2.calls = {}
	host_def.key(state2, { name = "paste", text = "" }, env2.cx)
	eq("async clipboard pending", state2.startClipPending, true)
	eq("async clipboard started one list call", #env2.calls, 1)
	host_def.key(state2, { name = "paste", text = "" }, env2.cx)
	eq("second paste while pending is ignored", #env2.calls, 1)
	eq("async callback captured", #env2.clip_async, 1)
	host_def.event(state2, { ev = "action", act = "start.mode", value = "pr" }, env2.cx)
	eq("mode switch clears pending", state2.startClipPending, false)
	host_def.event(state2, { ev = "action", act = "start.mode", value = "worktree" }, env2.cx)
	if env2.clip_async[1] then
		env2.clip_async[1].cb({ status = 0, stdout = "image/png", stderr = "", timed_out = false })
	end
	eq("stale async result ignored after mode round-trip", #state2.startImages, 0)
	eq("stale async result does not read image", #env2.clip_read_mimes, 0)
	env2.clip_async = {}
	env2.calls = {}
	host_def.key(state2, { name = "paste", text = "" }, env2.cx)
	eq("pending before submit", state2.startClipPending, true)
	host_def.key(state2, { name = "enter" }, env2.cx)
	eq("submit opens new worktree", state2.mode, "newWorktree")
	eq("submit clears pending", state2.startClipPending, false)
	if env2.clip_async[1] then
		env2.clip_async[1].cb({ status = 0, stdout = "image/png", stderr = "", timed_out = false })
	end
	eq("stale async result ignored after submit", #state2.startImages, 0)
end)

test("start_image_paste_f1_caps_before_file_reads", function()
	local env = make_env()
	env.kv.repos = { "acme/one" }
	env.process_handler = empty_process(env)
	local state = new_start_host(env)
	local paths = {}
	for i = 1, 9 do
		table.insert(paths, "/tmp/over" .. tostring(i) .. ".png")
	end
	env.fs_exists_calls = 0
	env.fs_read_calls = 0
	host_def.key(state, { name = "paste", text = table.concat(paths, "\n") }, env.cx)
	check("nine image candidates rejected at cap", type(state.startError) == "string" and string.find(state.startError, "up to 8 images", 1, true) ~= nil, tostring(state.startError))
	eq("nine candidates attach nothing", #state.startImages, 0)
	eq("nine candidates do not read files", env.fs_read_calls, 0)
	eq("nine candidates do not stat candidate paths", env.fs_exists_calls, 0)

	local long = "/tmp/" .. string.rep("a", 40000) .. ".png"
	env.fs_exists_calls = 0
	env.fs_read_calls = 0
	host_def.key(state, { name = "paste", text = long }, env.cx)
	check("oversized path paste rejected", type(state.startError) == "string" and string.find(state.startError, "Pasted image paths are too long.", 1, true) ~= nil, tostring(state.startError))
	eq("oversized path paste attaches nothing", #state.startImages, 0)
	eq("oversized path paste does not read files", env.fs_read_calls, 0)
	eq("oversized path paste does not stat paths", env.fs_exists_calls, 0)

	local huge_text = string.rep("plain words ", 4000)
	host_def.key(state, { name = "paste", text = huge_text }, env.cx)
	eq("ordinary large text paste still inserts prompt", #state.startPrompt, 2000)
end)

test("start_recent_ranking_live_panes_and_start_tab_skip", function()
	local env = make_env()
	env.kv.repos = { "acme/one" }
	env.kv.recentRepos = { "acme/one" }
	env.kv.cloneRoots = { "/tmp/clones" }
	env.panes = { { pane = 77, cwd = "/tmp/clones/two", program = "omp" } }
	env.process_handler = function(argv, _, cb)
		if argv[1] == "sh" then
			cb({ status = 0, stdout = "/tmp/clones/two\tgit@github.com:acme/two.git\n", stderr = "", timed_out = false })
			return
		end
		local q = query_arg(argv)
		if q then
			env.json_table = graphql_response_for(q)
			cb({ status = 0, stdout = "{}", stderr = "", timed_out = false })
			return
		end
		cb({ status = 0, stdout = "", stderr = "", timed_out = false })
	end
	local state = new_start_host(env)
	eq("live pane repo ranked first", state.recentRepos[1], "acme/two")
	eq("persisted repo follows live pane", state.recentRepos[2], "acme/one")
	eq("default repo uses ranked recent", state.startRepo, "acme/two")

	env.panes = { { pane = 77, cwd = "/tmp/clones/two", program = "git-tasks.start", title = "Git Tasks · start" } }
	host_def.event(state, { ev = "action", act = "openSettings" }, env.cx)
	host_def.event(state, { ev = "action", act = "settings.back" }, env.cx)
	eq("start tab pane skipped in recent", state.recentRepos[1], "acme/one")
	eq("start tab pane not second", #state.recentRepos, 1)
end)

-- ---------------------------------------------------------------------------
-- Runner
-- ---------------------------------------------------------------------------

local filter = ...
for _, t in tests do
	if not filter or filter == "" or string.find(t.name, filter, 1, true) ~= nil then
		local ok, err = pcall(t.fn)
		if ok then
			print("PASS " .. t.name)
		else
			failed += 1
			table.insert(failures, t.name .. " crashed: " .. tostring(err))
			print("FAIL " .. t.name .. " crashed: " .. tostring(err))
		end
	end
end
print(string.format("silent_cache_tests: %d passed, %d failed", passed, failed))
if failed > 0 then
	error("silent cache tests failed:\n" .. table.concat(failures, "\n"))
end
