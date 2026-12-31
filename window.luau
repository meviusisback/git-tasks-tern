--!strict
-- git-tasks, window half: opens or focuses the Tasks block, and claims the
-- plugin's `tern-git-tasks://open?path=...` links to start an agent (or a
-- shell fallback) in a new worktree tab.

local url = require("./lib/url")
local util = require("./lib/util")
local worktree = require("./lib/worktree")
local git = require("./lib/git")
local gh = require("./lib/gh")
local providers = require("./lib/providers")

local KIND = "git-tasks.tasks"
local PREFIX = "tern-git-tasks://"
local THREAD_MOUNT_ID = "threads"
local THREAD_UI_ENTRY = "sidebar"
local THREAD_MAX_ITEMS = 64
local THREAD_MAX_SETTLED = 20
local THREAD_DIRTY_TTL_S = 12
local thread_dirty_cache: { [string]: { dirty: boolean, at: number } } = {}
local thread_dirty_inflight: { [string]: boolean } = {}
local thread_move_gen = 0
local thread_move_inflight: { [number]: number } = {}
local THREAD_PROJECT_MISS_TTL_S = 60
local thread_project_cache: { [string]: { repo: string, root: string, at: number } } = {}
local thread_project_inflight: { [string]: boolean } = {}
local thread_panel = {
	mounted = false,
	unloaded = false,
	collapsedSettled = true,
	collapsedGroups = {},
	records = {},
	items = {},
	model_sig = "",
}
local thread_refresh: any = nil
local schedule_thread_refresh: any = nil
local schedule_worktree_title_sync: any = nil
local schedule_agent_finished_refresh: any = nil
local thread_close_tab: any = nil
local focus_after_settle: any = nil
local thread_refresh_pending = false
local ensure_git_tasks_all_tabs: any = nil
local ensure_git_tasks_in_tab: any = nil
local TASKS_TARGET_COLS = 70
local TASKS_PANEL_RATIO = 0.44
local GIT_FOLDER_TTL_S = 5
local git_folder_cache: { [string]: { ok: boolean, at: number } } = {}
local git_folder_inflight: { [string]: boolean } = {}
local git_check_gen = 0
local auto_tasks_panes: { [number]: number } = {}
local dismissed_tabs: { [number]: boolean } = {}
local last_focused_pane: number? = nil
local last_active_tab: number? = nil

local function pane_tab_id(cx: any, pane_id: any): number?
	if not cx or type(pane_id) ~= "number" then
		return nil
	end
	local ok, tab_id = pcall(function()
		return cx.session:tab_of(pane_id)
	end)
	if ok and type(tab_id) == "number" then
		return tab_id
	end
	local ok_panes, panes = pcall(function()
		return cx.session:panes()
	end)
	if ok_panes and type(panes) == "table" then
		for _, p in panes do
			if type(p) == "table" and p.pane == pane_id then
				local tab = tonumber(p.tab)
				if tab ~= nil then
					return tab
				end
			end
		end
	end
	return nil
end

local function active_tab_id(cx: WindowCx): number?
	local ok, focused = pcall(function()
		return cx.session:focused()
	end)
	if not ok or type(focused) ~= "number" then
		return nil
	end
	local ok_tab, tab_id = pcall(function()
		return cx.session:tab_of(focused)
	end)
	if ok_tab and type(tab_id) == "number" then
		return tab_id
	end
	return nil
end

local function pane_is_start(pane: any): boolean
	if type(pane) ~= "table" then
		return false
	end
	local block = pane.block or pane.block_kind or pane.blockKind or pane.plugin_kind
	if block == "git-tasks.start" or pane.program == "git-tasks.start" then
		return true
	end
	return tostring(pane.title or "") == "Git Tasks · start"
end

local function find_start_pane(cx: any, exclude_tab: number?): number?
	if not cx then
		return nil
	end
	local ok, panes = pcall(function()
		return cx.session:panes()
	end)
	if not ok or type(panes) ~= "table" then
		return nil
	end
	for _, pane in panes do
		if type(pane) == "table" and type(pane.pane) == "number" and pane_is_start(pane) then
			local tab = tonumber(pane.tab)
			if exclude_tab == nil or tab ~= exclude_tab then
				return pane.pane
			end
		end
	end
	return nil
end

local function open_start_tab(cx: any): boolean
	if not cx then
		return false
	end
	local existing = find_start_pane(cx, nil)
	if existing ~= nil then
		pcall(function()
			cx.layout:focus(existing)
		end)
		return true
	end
	local ok, pane = pcall(function()
		return cx.layout:new_tab({ block = "git-tasks.start" })
	end)
	return ok and type(pane) == "number"
end

local function tasks_share_for_cols(cols: any): number
	local total = tonumber(cols)
	if total == nil or total <= 0 then
		return TASKS_PANEL_RATIO
	end
	local share = (TASKS_TARGET_COLS + 0.5) / total
	if share < 0.12 then
		return 0.12
	elseif share > 0.85 then
		return 0.85
	end
	return share
end

local function read_block_dims(cx: WindowCx, ids: { [number]: boolean }, cb: (any, number, WindowCx) -> ()): ()
	if type(tern.process) ~= "table" or type(tern.process.run) ~= "function" then
		cb({}, 0, cx)
		return
	end
	local ok = pcall(function()
		local window_key = cx:window_key()
		local exe = "tern"
		if type(tern.getenv) == "function" then
			local configured = tern.getenv("TERN_EXE")
			if type(configured) == "string" and configured ~= "" then
				exe = configured
			end
		end
		tern.process.run({ exe, "inspect", "--window", window_key, "--json" }, { timeout_ms = 500 }, function(result: any, fresh_cx: WindowCx?)
			local dims: { [number]: { cols: number, rows: number } } = {}
			local tab_cols = 0
			if type(result) == "table" and not result.timed_out and not result.spawn_error
				and (tonumber(result.status) or 1) == 0 then
				local decoded, data = pcall(tern.json.decode, tostring(result.stdout or ""))
				if decoded and type(data) == "table" then
					local function scan(value: any): ()
						if type(value) ~= "table" then
							return
						end
						local id = value.id
						if type(id) == "number" and ids[id] then
							local cols = tonumber(value.cols)
							local rows = tonumber(value.rows)
							if cols and cols > 0 and rows and rows > 0 then
								dims[id] = { cols = cols, rows = rows }
							end
						end
						for _, child in value do
							if type(child) == "table" then
								scan(child)
							end
						end
					end
					scan(data)
					-- Widest laid-out tab in the window: Row splits add panes,
					-- Col splits stack them. A freshly created tab can still
					-- report its pane's default 80x24 size until the window
					-- lays it out, while other tabs already carry the real
					-- tab content width.
					local function walk_tree(node: any, cols_by_id: { [any]: number }): number
						if type(node) ~= "table" then
							return 0
						end
						local leaf = tonumber(node.Leaf)
						if leaf then
							return cols_by_id[leaf] or 0
						end
						local split = node.Split
						if type(split) == "table" then
							local a = walk_tree(split.a, cols_by_id)
							local b = walk_tree(split.b, cols_by_id)
							if tostring(split.axis) == "Row" then
								return a + b
							end
							return math.max(a, b)
						end
						return 0
					end
					if type(data.sessions) == "table" then
						for _, session in data.sessions do
							if type(session) == "table" and type(session.tabs) == "table" then
								for _, tab in session.tabs do
									if type(tab) == "table" and type(tab.blocks) == "table" and type(tab.splits) == "table" then
										local cols_by_id: { [any]: number } = {}
										for _, block in tab.blocks do
											if type(block) == "table" and block.id ~= nil then
												local c = tonumber(block.cols)
												if c and c > 0 then
													cols_by_id[block.id] = c
												end
											end
										end
										local width = walk_tree(tab.splits, cols_by_id)
										if width > tab_cols then
											tab_cols = width
										end
									end
								end
							end
						end
					end
				end
			end
			if fresh_cx then
				cb(dims, tab_cols, fresh_cx)
			else
				tern.timer(0, function(timer_cx: WindowCx?)
					if timer_cx then
						cb(dims, tab_cols, timer_cx)
					end
				end)
			end
		end)
	end)
	if not ok then
		cb({}, 0, cx)
	end
end

local function create_tasks_split(cx: WindowCx, tab_id: number, target: number, ratio: number, focus: boolean?): number?
	local ok, created = pcall(function()
		return cx:new_block(KIND, nil, "beside", {
			target = target,
			dir = "right",
			ratio = ratio,
			focus = focus == true,
		})
	end)
	if not ok or created == nil then
		return nil
	end
	auto_tasks_panes[created] = tab_id
	return created
end

local meta_all: { [string]: any } = {}
local meta_cache: { [string]: any } = {}
local meta_entries: { { path: string, meta: any } } = {}
local meta_entries_by_len: { { path: string, meta: any } } = {}
local meta_entry_by_path: { [string]: { path: string, meta: any } } = {}
local meta_aliases: { [string]: string } = {}
local meta_batch_depth = 0
local auto_tab_names: { [number]: string } = {}
local last_meta_sig = ""
local meta_loaded = false
local meta_timer: any = nil
local unloaded = false

local function schedule_focus_after_settle(cx: any)
	if not focus_after_settle or not cx then
		return
	end
	tern.timer(0, function(next_cx: any?)
		if next_cx and not unloaded and focus_after_settle then
			focus_after_settle(next_cx)
		end
	end)
end
local settle_scan: any = nil

schedule_thread_refresh = function(): ()
	if thread_refresh_pending or thread_panel.unloaded or not thread_panel.mounted then
		return
	end
	thread_refresh_pending = true
	tern.timer(0, function(cx: WindowCx?)
		thread_refresh_pending = false
		if cx and not thread_panel.unloaded and type(thread_refresh) == "function" then
			thread_refresh(cx)
		end
	end)
end

local function thread_note_dirty(path: any, dirty: any): boolean
	local key = worktree.canonical_path(tostring(path or ""))
	if not worktree.meta_key_ok(key) then
		return false
	end
	local value = dirty == true
	local old = thread_dirty_cache[key]
	local changed = old == nil or old.dirty ~= value
	thread_dirty_cache[key] = { dirty = value, at = os.time() }
	return changed
end

local function thread_request_dirty(path: any): ()
	local key = worktree.canonical_path(tostring(path or ""))
	if not worktree.meta_key_ok(key) or thread_dirty_inflight[key] then
		return
	end
	local cached = thread_dirty_cache[key]
	if cached and os.time() - cached.at < THREAD_DIRTY_TTL_S then
		return
	end
	thread_dirty_inflight[key] = true
	git.checkout_dirty(key, function(dirty: boolean)
		thread_dirty_inflight[key] = nil
		if thread_note_dirty(key, dirty) and type(schedule_thread_refresh) == "function" then
			schedule_thread_refresh()
		end
	end)
end

local function thread_agent_states(cx: any): { [number]: string }
	local out: { [number]: string } = {}
	if not cx then
		return out
	end
	local ok_get, agents_cx = pcall(function()
		return cx.agents
	end)
	if not ok_get or agents_cx == nil then
		return out
	end
	local ok, agents = pcall(function()
		return agents_cx:list()
	end)
	if not ok or type(agents) ~= "table" then
		return out
	end
	local pane_tabs: { [any]: any } = {}
	local ok_p, panes = pcall(function()
		return cx.session:panes()
	end)
	if ok_p and type(panes) == "table" then
		for _, pane in panes do
			if type(pane) == "table" and pane.pane ~= nil and pane.tab ~= nil then
				pane_tabs[pane.pane] = pane.tab
			end
		end
	end
	local rank: { [string]: number } = { working = 4, waiting_input = 3, idle = 2, exited = 1 }
	for _, agent in agents do
		if type(agent) == "table" then
			local state = tostring(agent.state or "")
			local tab_id = pane_tabs[agent.pane]
			if tab_id ~= nil and rank[state] then
				local old = out[tab_id]
				if old == nil or (rank[state] or 0) > (rank[old] or 0) then
					out[tab_id] = state
				end
			end
		end
	end
	return out
end

local function load_meta_cache(): boolean
	local ok, raw = pcall(function()
		return tern.kv.get("worktreeMeta")
	end)
	if not ok or type(raw) ~= "table" then
		raw = {}
	end
	local all: { [string]: any } = {}
	local cache: { [string]: any } = {}
	local entries: { { path: string, meta: any } } = {}
	local entry_by_path: { [string]: { path: string, meta: any } } = {}
	local parts: { string } = {}
	for k, v in raw do
		if type(k) == "string" and type(v) == "table" then
			local key = worktree.canonical_path(k)
			if worktree.meta_key_ok(k) and key == k then
				local norm = worktree.normalize_meta(v)
				if norm then
					all[key] = norm
					local entry = { path = key, meta = norm }
					table.insert(entries, entry)
					entry_by_path[key] = entry
					if norm.displayName ~= "" then
						cache[key] = norm
						table.insert(parts, key .. "=" .. norm.displayName .. ":" .. tostring(norm.prNumber or ":nil") .. ":" .. tostring(norm.prState or ":nil"))
					end
				end
			end
		end
	end
	table.sort(parts)
	table.sort(entries, function(a, b)
		return a.path < b.path
	end)
	local entries_by_len = table.clone(entries)
	table.sort(entries_by_len, function(a, b)
		return #a.path > #b.path
	end)
	local sig = table.concat(parts, "|")
	local changed = not meta_loaded or sig ~= last_meta_sig
	meta_all = all
	meta_cache = cache
	meta_entries = entries
	meta_entries_by_len = entries_by_len
	meta_entry_by_path = entry_by_path
	meta_aliases = worktree.read_alias_map()
	last_meta_sig = sig
	meta_loaded = true
	return changed
end

-- Refresh steps share one metadata snapshot per hook call so the KV map is
-- read and normalized once instead of once per helper.
local function ensure_meta_cache(): boolean
	if meta_batch_depth > 0 and meta_loaded then
		return false
	end
	return load_meta_cache()
end

local function with_meta_batch(fn: () -> (), meta_preloaded: boolean?): boolean
	local outer = meta_batch_depth == 0
	local changed = false
	if outer and meta_preloaded ~= true then
		changed = load_meta_cache()
	end
	meta_batch_depth += 1
	local ok, err = pcall(fn)
	meta_batch_depth -= 1
	if not ok then
		error(err, 0)
	end
	return changed
end

local function cached_meta_lookup(path: any): any?
	local key = worktree.canonical_path(path)
	if key == "" then
		return nil
	end
	if next(meta_aliases) ~= nil then
		key = worktree.resolve_alias_path(key, meta_aliases)
	end
	return meta_all[key]
end

local function lookup_worktree(cwd: any): (string?, any?)
	local raw = tostring(cwd or "")
	if raw == "" or raw == "/" then
		return nil, nil
	end
	local current = worktree.resolve_alias_path(worktree.canonical_path(raw), meta_aliases)
	while current ~= "" and current ~= "/" do
		local meta = meta_cache[current]
		if meta then
			return current, meta
		end
		local parent = string.match(current, "^(.*)/[^/]+$")
		if not parent or parent == current then
			break
		end
		current = if parent == "" then "/" else parent
	end
	return nil, nil
end

-- Metadata display name for live labels (tab title hook, sidebar rows):
-- empty when the metadata only holds the generic "New worktree (repo)"
-- placeholder, so the live pane title shows instead.
local function live_meta_name(meta: any): string
	if type(meta) ~= "table" or worktree.is_placeholder_name(meta) then
		return ""
	end
	return worktree.safe_text(meta.displayName, 80)
end

local function sync_open_tabs(cx: WindowCx)
	local ok, tabs = pcall(function()
		return cx.session:tabs()
	end)
	if ok and type(tabs) == "table" then
		for _, tab in tabs do
			local _, meta = lookup_worktree(tab.cwd)
			if meta then
				local tab_name = if type(tab.name) == "string" then tab.name else ""
				local name = live_meta_name(meta)
				if name == "" then
					-- Never pin the placeholder as a custom tab name: a custom
					-- name outranks the live pane title (what the agent or
					-- session itself shows). Clear one an earlier sync pinned.
					local placeholder = worktree.safe_text(meta.displayName, 80)
					if tab_name ~= "" and tab_name == placeholder then
						local cleared = pcall(function()
							cx.layout:name_tab(tab.id, nil)
						end)
						if cleared then
							auto_tab_names[tab.id] = nil
						end
					end
				elseif tab_name ~= name then
					local applied = pcall(function()
						cx.layout:name_tab(tab.id, name)
					end)
					if applied then
						auto_tab_names[tab.id] = name
					end
				end
			end
		end
	end
	pcall(tern.chrome.refresh)
end

local function refresh_window_titles(cx: WindowCx?)
	with_meta_batch(function()
		if cx then
			sync_open_tabs(cx)
		else
			pcall(tern.chrome.refresh)
		end
	end)
end

local function schedule_meta_poll()
	if unloaded or meta_timer then
		return
	end
	meta_timer = tern.timer(2000, function(cx: WindowCx?)
		meta_timer = nil
		if unloaded then
			return
		end
		local changed = load_meta_cache()
		with_meta_batch(function()
			if changed and cx then
				sync_open_tabs(cx)
			end
			if cx and settle_scan then
				settle_scan(cx, {})
			end
			if cx and type(thread_refresh) == "function" then
				thread_refresh(cx)
			end
			if cx and type(schedule_worktree_title_sync) == "function" then
				schedule_worktree_title_sync()
			end
			schedule_meta_poll()
		end, true)
	end)
end

load_meta_cache()

tern.chrome.tab_title(function(tab: TabInfo): string?
	local _, meta = lookup_worktree(tab.cwd)
	local name = live_meta_name(meta)
	if name == "" then
		return nil
	end
	return name
end)

tern.on("window_start", function(cx: WindowCx)
	refresh_window_titles(cx)
	schedule_meta_poll()
	if type(schedule_worktree_title_sync) == "function" then
		schedule_worktree_title_sync()
	end
	if type(ensure_git_tasks_all_tabs) == "function" then
		ensure_git_tasks_all_tabs(cx)
	end
end)

tern.on("agent_finished", function(_ev: any, cx: WindowCx)
	if type(schedule_agent_finished_refresh) == "function" then
		schedule_agent_finished_refresh(cx)
		return
	end
	refresh_window_titles(cx)
	if type(schedule_worktree_title_sync) == "function" then
		schedule_worktree_title_sync()
	end
end)

tern.on("tab_created", function(ev: any, cx: WindowCx)
	refresh_window_titles(cx)
	if type(schedule_worktree_title_sync) == "function" then
		schedule_worktree_title_sync()
	end
	if type(ensure_git_tasks_in_tab) == "function" then
		ensure_git_tasks_in_tab(cx, if type(ev) == "table" then ev.tab else nil)
	end
end)

tern.on("cwd", function(_ev: any, cx: WindowCx)
	if load_meta_cache() then
		sync_open_tabs(cx)
	end
	if type(schedule_worktree_title_sync) == "function" then
		schedule_worktree_title_sync()
	end
	if type(ensure_git_tasks_all_tabs) == "function" then
		ensure_git_tasks_all_tabs(cx)
	end
end)

tern.on("pane_closed", function(ev: any)
	local pane = if type(ev) == "table" then ev.pane else nil
	if type(pane) ~= "number" then
		return
	end
	local tab = auto_tasks_panes[pane]
	if tab then
		auto_tasks_panes[pane] = nil
		dismissed_tabs[tab] = true
	end
end)

tern.on("tab_closed", function(ev: any)
	auto_tab_names[ev.tab] = nil
	dismissed_tabs[ev.tab] = nil
	for pane, tab in auto_tasks_panes do
		if tab == ev.tab then
			auto_tasks_panes[pane] = nil
		end
	end
end)

tern.on("unload", function(_cx: WindowCx)
	unloaded = true
	if meta_timer then
		meta_timer:cancel()
		meta_timer = nil
	end
end)

schedule_meta_poll()

local function sync_after_open(cx: WindowCx)
	load_meta_cache()
	sync_open_tabs(cx)
end

local function clean_command(raw: any): string?
	local command = util.clean_agent_command(raw)
	return if command ~= "" then command else nil
end

-- The agent command configured for this plugin, for example
-- `omp-sandboxed`. `agentCommand` is plugin KV; the Tern setting is a
-- fallback for older setups.
local function configured_agent_command(cx: WindowCx): string?
	local command = clean_command(tern.kv.get("agentCommand"))
	if command then
		return command
	end
	local ok, raw = pcall(function()
		return cx.settings:get("agent_command")
	end)
	return if ok then clean_command(raw) else nil
end

-- Leading icons/symbols are dropped before comparing thread titles: OMP
-- writes its title as "󰨇 BAR: …" while a renamed tab may hold "BAR: …".
local function thread_title_key(raw: any): string
	return worktree.pane_title_key(raw)
end

local function agent_command_base(command: string?): string
	if not command then
		return ""
	end
	local token = string.match(command, "^%s*(%S+)") or ""
	return (string.match(token, "([^/]+)$") or token) .. ""
end

-- Shell single-quote for a value appended to an agent command line.
local function shell_quote_arg(value: string): string
	return "'" .. string.gsub(tostring(value), "'", "'\\''") .. "'"
end

-- Finds the OMP session a settled thread was running so unsettle can
-- reopen it with `--resume=<id>` instead of a fresh instance. OMP keeps one
-- JSONL per session per cwd under ~/.omp/agent/sessions/<slug>/; the first
-- line is its title and the second its session record with cwd. Search both
-- the current path and its renamed-folder aliases, then prefer a same-cwd
-- session (matching title first when several threads share a checkout) so
-- PR-titled or moved worktrees still resume their own history.
local function omp_resume_command(
	command: string?,
	path: string,
	title: string,
	wanted_title: string?,
	cb: (string?, any, boolean?) -> ()
): ()
	local function plain()
		cb(command, nil, true)
	end
	if not command or path == "" then
		plain()
		return
	end
	local base = agent_command_base(command)
	if base ~= "omp" and base ~= "omp-sandboxed" and string.sub(base, 1, 4) ~= "omp-" then
		plain()
		return
	end
	if type(tern.process) ~= "table" or type(tern.process.run) ~= "function" then
		plain()
		return
	end
	local home = if type(tern.getenv) == "function" then tern.getenv("HOME") or "" else ""
	if home == "" then
		plain()
		return
	end
	local aliases = worktree.read_alias_map()
	local variants = worktree.omp_session_paths(path, aliases)
	local session_root = home .. "/.omp/agent/sessions"
	local files: { string } = {}
	local seen: { [string]: boolean } = {}
	for _, variant in variants do
		local dir = session_root .. "/" .. worktree.omp_session_slug(variant, home)
		local ok_list, names = pcall(tern.fs.list, dir)
		if ok_list and type(names) == "table" then
			for _, name in names do
				if type(name) == "string" and string.sub(name, -6) == ".jsonl" then
					local file = dir .. "/" .. name
					if not seen[file] then
						seen[file] = true
						table.insert(files, file)
					end
				end
			end
		end
	end
	if #files == 0 then
		plain()
		return
	end
	local awk_script = [=[
FNR == 1 {
  t = ""
  p = index($0, "\"type\":\"title\"")
  q = index($0, "\"title\":\"")
  if (p > 0 && q > 0) {
    v = substr($0, q + 9)
    e = index(v, "\"")
    if (e > 0) t = substr(v, 1, e - 1)
  }
  next
}
FNR == 2 {
  c = ""
  if (index($0, "\"type\":\"session\"") > 0) {
    q = index($0, "\"cwd\":\"")
    if (q > 0) {
      v = substr($0, q + 7)
      e = index(v, "\"")
      if (e > 0) c = substr(v, 1, e - 1)
    }
  }
  print FILENAME "\t" t "\t" c
  nextfile
}
]=]
	local argv = { "awk", awk_script }
	for _, file in files do
		table.insert(argv, file)
	end
	local ok_run = pcall(function()
		tern.process.run(argv, { timeout_ms = 1500 }, function(result: any, fresh_cx: any)
			local best: string? = nil
			if type(result) == "table" and not result.timed_out and not result.spawn_error
				and (tonumber(result.status) or 1) == 0 then
				local records = worktree.omp_session_records_parse(result.stdout)
				best = worktree.omp_pick_session(records, path, aliases, wanted_title or title)
			end
			local id = if best then string.match(best, "_([%w%-]+)%.jsonl$") else nil
			if id and string.match(id, "^[%w%-]+$") then
				cb(command .. " --resume=" .. id, fresh_cx)
			else
				cb(command, fresh_cx)
			end
		end)
	end)
	if not ok_run then
		plain()
	end
end

local function open_tasks(cx: WindowCx)
	-- Prefer a Tasks block in the current tab; otherwise focus any Tasks block.
	local focused = cx.session:focused()
	local preferred: number? = nil
	local any_pane: number? = nil
	for _, pane in cx.session:panes() do
		if pane.kind == "plugin" and string.sub(pane.title, 1, #"Git Tasks") == "Git Tasks" then
			any_pane = any_pane or pane.pane
			if focused ~= nil and cx.session:tab_of(focused) == pane.tab then
				preferred = pane.pane
				break
			end
		end
	end
	local target = preferred or any_pane
	if target then
		local tab = nil
		pcall(function()
			local pane = cx.session:pane(target)
			tab = pane and pane.tab
		end)
		if type(tab) == "number" then
			dismissed_tabs[tab] = nil
		end
		auto_tasks_panes[target] = nil
		cx.layout:focus(target)
		return
	end
	if type(focused) == "number" then
		read_block_dims(cx, { [focused] = true }, function(dims: any, _tab_cols: number, live_cx: WindowCx)
			if unloaded then
				return
			end
			local dim = dims[focused]
			local ratio = tasks_share_for_cols(if dim then dim.cols else nil)
			local tab_now = active_tab_id(live_cx)
			if tab_now == nil then
				return
			end
			local pane_ok, pane = pcall(function()
				return live_cx.session:pane(focused)
			end)
			if not pane_ok or type(pane) ~= "table" then
				return
			end
			dismissed_tabs[tab_now] = nil
			local created = create_tasks_split(live_cx, tab_now, focused, ratio, true)
			if created == nil then
				live_cx:toast("error", "Git Tasks is not loaded on this host", "Install the plugin where your panes run.")
			end
		end)
		return
	end
	local created = cx:new_block(KIND, nil, "beside", { dir = "right", ratio = TASKS_PANEL_RATIO })
	if created == nil then
		cx:toast("error", "Git Tasks is not loaded on this host", "Install the plugin where your panes run.")
	end
end

local PERSIST_TABS_KEY = "persistGitTasksAcrossTabs"

local function persist_tabs_enabled(): boolean
	local ok, value = pcall(function()
		return tern.kv.get(PERSIST_TABS_KEY)
	end)
	return not (ok and value == false)
end

local function pane_is_git_tasks(cx: WindowCx, pane_id: any): boolean
	local ok, pane = pcall(function()
		return cx.session:pane(pane_id)
	end)
	if not ok or type(pane) ~= "table" or pane.kind ~= "plugin" then
		return false
	end
	local kind = pane.block or pane.block_kind or pane.blockKind or pane.plugin_kind
	if type(kind) == "string" and kind == KIND then
		return true
	end
	local title = tostring(pane.title or "")
	return string.sub(title, 1, #"Git Tasks") == "Git Tasks"
end

local function tab_has_git_tasks(cx: WindowCx, tab_id: number): boolean
	local ok, layout = pcall(function()
		return cx.session:layout(tab_id)
	end)
	if not ok or type(layout) ~= "table" then
		return false
	end
	local function walk(node: any): boolean
		if type(node) ~= "table" then
			return false
		end
		if node.pane ~= nil and pane_is_git_tasks(cx, node.pane) then
			return true
		end
		if walk(node[1]) then
			return true
		end
		return walk(node[2])
	end
	if walk(layout.root) then
		return true
	end
	if type(layout.floats) == "table" then
		for _, float in layout.floats do
			if type(float) == "table" and float.pane ~= nil and pane_is_git_tasks(cx, float.pane) then
				return true
			end
		end
	end
	return false
end


local function focused_pane_and_cwd(cx: WindowCx): (number?, any?)
	local ok, focused = pcall(function()
		return cx.session:focused()
	end)
	if not ok or type(focused) ~= "number" then
		return nil, nil
	end
	local ok_pane, pane = pcall(function()
		return cx.session:pane(focused)
	end)
	if ok_pane and type(pane) == "table" then
		return focused, pane
	end
	return focused, nil
end

local function target_spans_tab_width(cx: WindowCx, tab_id: number, target: number): boolean?
	local ok_layout, layout = pcall(function()
		return cx.session:layout(tab_id)
	end)
	if not ok_layout or type(layout) ~= "table" then
		return nil
	end
	local function walk(node: any, full_width: boolean): boolean?
		if type(node) ~= "table" then
			return nil
		end
		if tonumber(node.pane) == target then
			return full_width
		end
		local child_full = full_width
		if tostring(node.split) == "right" then
			child_full = false
		end
		local left = walk(node[1], child_full)
		if left ~= nil then
			return left
		end
		return walk(node[2], child_full)
	end
	return walk(layout.root, true)
end

local function ensure_tab_has_tasks(
	cx: WindowCx,
	active: number,
	attempt: number?,
	target_override: number?,
	on_ready: ((WindowCx) -> ())?
): ()
	if dismissed_tabs[active] or tab_has_git_tasks(cx, active) then
		if on_ready then
			on_ready(cx)
		end
		return
	end
	local ok, tabs = pcall(function()
		return cx.session:tabs()
	end)
	if not ok or type(tabs) ~= "table" then
		if on_ready then
			on_ready(cx)
		end
		return
	end
	for _, tab in tabs do
		if type(tab) == "table" and tab.id == active then
			local target = target_override or tonumber(tab.pane)
			if not target then
				local ok_layout, layout = pcall(function()
					return cx.session:layout(tab.id)
				end)
				if ok_layout and type(layout) == "table" then
					target = tonumber(layout.focus)
				end
			end
			if not target then
				if on_ready then
					on_ready(cx)
				end
				return
			end
			local tries = attempt or 0
			read_block_dims(cx, { [target] = true }, function(dims: any, tab_cols: number, live_cx: WindowCx)
				if unloaded then
					return
				end
				if active_tab_id(live_cx) ~= active or dismissed_tabs[active] or tab_has_git_tasks(live_cx, active) then
					if on_ready then
						on_ready(live_cx)
					end
					return
				end
				local pane_ok, pane = pcall(function()
					return live_cx.session:pane(target)
				end)
				if not pane_ok or type(pane) ~= "table" or pane.tab ~= active then
					if on_ready then
						on_ready(live_cx)
					end
					return
				end
				local single_pane = true
				local ok_panes, panes = pcall(function()
					return live_cx.session:panes()
				end)
				if ok_panes and type(panes) == "table" then
					local count = 0
					for _, p in panes do
						if type(p) == "table" and p.tab == active then
							count += 1
						end
					end
					single_pane = count <= 1
				end
				local dim = dims[target]
				-- A brand-new tab can report its pane's default 80x24 size
				-- before the window lays the tab out; defer briefly so the
				-- share comes from the real width instead of clamping to 0.85.
				local unlaid = dim == nil or (single_pane and dim.cols <= 80 and (tab_cols <= 0 or tab_cols <= dim.cols))
				if unlaid and tries < 4 then
					tern.timer(60, function(next_cx: WindowCx?)
						if next_cx and not unloaded then
							ensure_tab_has_tasks(next_cx, active, tries + 1, target_override, on_ready)
						end
					end)
					return
				end
				local spans_full = single_pane or target_spans_tab_width(live_cx, active, target) == true
				local base_cols = if spans_full and tab_cols > 0
					then tab_cols
					elseif dim then dim.cols
					else nil
				local ratio = tasks_share_for_cols(base_cols)
				create_tasks_split(live_cx, active, target, ratio, false)
				if on_ready then
					on_ready(live_cx)
				end
			end)
			return
		end
	end
	if on_ready then
		on_ready(cx)
	end
end

local function ensure_active_tab(cx: WindowCx): ()
	if not persist_tabs_enabled() then
		return
	end
	local active = active_tab_id(cx)
	if active == nil or dismissed_tabs[active] then
		return
	end
	if tab_has_git_tasks(cx, active) then
		return
	end
	local focused, pane = focused_pane_and_cwd(cx)
	if type(pane) ~= "table" or pane_is_git_tasks(cx, focused) then
		return
	end
	if pane.kind ~= "terminal" and pane.kind ~= "agent" then
		return
	end
	local cwd = pane.cwd
	if type(cwd) ~= "string" or cwd == "" or cwd == "/" then
		return
	end
	local now = os.time()
	local cached = git_folder_cache[cwd]
	if cached and now - cached.at < GIT_FOLDER_TTL_S then
		if cached.ok then
			ensure_tab_has_tasks(cx, active)
		end
		return
	end
	if git_folder_inflight[cwd] then
		return
	end
	git_folder_inflight[cwd] = true
	git_check_gen += 1
	local gen = git_check_gen
	git.toplevel(cwd, function(root: string?, err: string?)
		git_folder_inflight[cwd] = nil
		local is_git = err == nil and type(root) == "string" and root ~= ""
		git_folder_cache[cwd] = { ok = is_git, at = os.time() }
		if not is_git then
			return
		end
		tern.timer(0, function(live_cx: WindowCx?)
			if not live_cx or unloaded or gen ~= git_check_gen then
				return
			end
			if active_tab_id(live_cx) ~= active then
				return
			end
			local focused_now, pane_now = focused_pane_and_cwd(live_cx)
			if focused_now ~= focused or type(pane_now) ~= "table" or pane_now.cwd ~= cwd then
				return
			end
			ensure_tab_has_tasks(live_cx, active)
		end)
	end)
end

ensure_git_tasks_in_tab = function(cx: WindowCx, tab_id: any): ()
	if cx == nil or type(tab_id) ~= "number" or not persist_tabs_enabled() then
		return
	end
	if active_tab_id(cx) ~= tab_id then
		return
	end
	ensure_active_tab(cx)
end

ensure_git_tasks_all_tabs = function(cx: WindowCx, force: boolean?): ()
	if cx == nil or (force ~= true and not persist_tabs_enabled()) then
		return
	end
	ensure_active_tab(cx)
end

tern.on("focus", function(ev: any, cx: WindowCx)
	local pane = if type(ev) == "table" then ev.pane else nil
	local active_now = active_tab_id(cx)
	if active_now ~= nil then
		last_active_tab = active_now
	end
	local previous = last_focused_pane
	if type(previous) == "number" and auto_tasks_panes[previous] then
		local tab = auto_tasks_panes[previous]
		local ok, still = pcall(function()
			return cx.session:pane(previous)
		end)
		if not ok or still == nil then
			auto_tasks_panes[previous] = nil
			if type(tab) == "number" then
				dismissed_tabs[tab] = true
			end
		end
	end
	if type(pane) == "number" then
		last_focused_pane = pane
	end
	if type(ensure_git_tasks_all_tabs) == "function" then
		ensure_git_tasks_all_tabs(cx)
	end
end)

tern.command({
	id = "pinTabs",
	title = "Pin Git Tasks in all tabs",
	icon = "list",
	run = function(cx: WindowCx)
		local enabled = persist_tabs_enabled()
		pcall(function()
			tern.kv.set(PERSIST_TABS_KEY, not enabled)
		end)
		if not enabled then
			for tab in dismissed_tabs do
				dismissed_tabs[tab] = nil
			end
			ensure_git_tasks_all_tabs(cx, true)
		end
	end,
})

tern.command({
	id = "open",
	title = "Open Git Tasks",
	icon = "list",
	run = open_tasks,
})

tern.command({
	id = "openStart",
	title = "Open Git Tasks start page",
	icon = "sparkle",
	run = open_start_tab,
})

tern.bind("alt+shift+cmd+g", "plugin.git-tasks.open")

tern.timer(500, function(cx: WindowCx?)
	if cx and type(ensure_git_tasks_all_tabs) == "function" then
		ensure_git_tasks_all_tabs(cx)
	end
end)

tern.route.link(function(link: LinkRequest, cx: WindowCx): RouteDecision?
	local target = link.url
	if string.sub(target, 1, #PREFIX) ~= PREFIX then
		return nil
	end
	local query = string.match(target, "%?(.*)$") or ""
	local params = url.parse_query(query)
	local action = if string.sub(target, 1, #"tern-git-tasks://diff") == "tern-git-tasks://diff"
		and (#target == #"tern-git-tasks://diff" or string.sub(target, #"tern-git-tasks://diff" + 1, #"tern-git-tasks://diff" + 1) == "?")
		then "diff" else "open"
	local raw_path = params.path or ""
	if raw_path == "" then
		cx:toast("error", "Git Tasks link has no worktree path")
		return { handled = true }
	end
	local path = worktree.canonical_path(raw_path)
	if #raw_path > 4096
		or string.find(raw_path, "[%z\1-\31\127]") ~= nil
		or worktree.has_dotdot(raw_path)
		or string.sub(raw_path, 1, 1) ~= "/"
		or path == ""
		or path ~= raw_path
		or worktree.safe_text(raw_path, 1000) ~= raw_path then
		cx:toast("error", "Git Tasks link has an unsafe worktree path")
		return { handled = true }
	end

	-- The host queues one entry per worktree link it opens. Requiring it means
	-- a crafted link (in untrusted Markdown, or from another app) cannot pick
	-- the directory a new tab starts in.
	local pending = tern.kv.get("pendingOpen")
	if type(pending) ~= "table" or pending[path] == nil then
		cx:toast("error", "Git Tasks link is not pending")
		return { handled = true }
	end
	local payload = pending[path]
	if action == "diff" then
		if type(payload) ~= "table" or payload.kind ~= "diff" then
			cx:toast("error", "Git Tasks link is not pending")
			return { handled = true }
		end
	elseif type(payload) == "table" and payload.kind == "diff" then
		cx:toast("error", "Git Tasks link is not pending")
		return { handled = true }
	end
	if not util.pending_open_valid(payload) then
		pending[path] = nil
		if next(pending) == nil then
			tern.kv.set("pendingOpen", nil)
		else
			tern.kv.set("pendingOpen", pending)
		end
		cx:toast("error", "Git Tasks link has expired")
		return { handled = true }
	end
	local provider_id = providers.normalize_id(if type(payload) == "table" then payload.provider else nil)
	local model_id = providers.normalize_model(provider_id, if type(payload) == "table" then payload.model else nil)
	local function selected_agent_command(): string?
		return providers.resolve_command(provider_id, configured_agent_command(cx), model_id)
	end
	local prompt = ""
	if type(payload.prompt) == "string" then
		prompt = util.safe_text(payload.prompt, true)
		if #prompt > 16384 then
			prompt = util.truncate_utf8(prompt, 16384)
		end
	end

	local exists = false
	pcall(function()
		exists = tern.fs.exists(path)
	end)
	if not exists then
		cx:toast("error", "Git Tasks link points to an unknown worktree path")
		return { handled = true }
	end
	load_meta_cache()
	if meta_cache[path] == nil then
		cx:toast("error", "Git Tasks link points to an unknown worktree path")
		return { handled = true }
	end

	if action == "diff" then
		local current = tern.kv.get("pendingOpen")
		if type(current) == "table" and current[path] ~= nil then
			current[path] = nil
			if next(current) == nil then
				tern.kv.set("pendingOpen", nil)
			else
				tern.kv.set("pendingOpen", current)
			end
		end
		return { block = "git-tasks.diff", args = { path } }
	end

	local consumed = false
	local function consume()
		if consumed then
			return
		end
		consumed = true
		local current = tern.kv.get("pendingOpen")
		if type(current) == "table" and current[path] ~= nil then
			current[path] = nil
			if next(current) == nil then
				tern.kv.set("pendingOpen", nil)
			else
				tern.kv.set("pendingOpen", current)
			end
		end
	end

	-- An empty prompt means plain navigation: open the configured agent block
	-- in the worktree and leave it idle. Only explicit actions (such as PR
	-- review) queue a first prompt.
	local function open_idle(): boolean
		local command = selected_agent_command()
		local ok, pane = pcall(function()
			if command then
				return cx.layout:new_tab({ cwd = path, command = command })
			end
			return cx.layout:new_tab({ cwd = path })
		end)
		if ok and pane then
			consume()
			sync_after_open(cx)
			cx:toast("success", if command then "Opened worktree agent" else "Opened worktree", path)
			return true
		end
		-- Fall back to a plain shell tab when no agent command is configured.
		local shell_ok, shell = pcall(function()
			return cx.layout:new_tab({ cwd = path })
		end)
		if shell_ok and shell then
			consume()
			sync_after_open(cx)
			cx:toast("success", "Opened worktree", path)
			return true
		end
		cx:toast("error", "Could not open worktree", tostring(shell or pane))
		return false
	end

	if prompt == "" then
		if open_idle() then
			consume()
		end
		return { handled = true }
	end

	local command = selected_agent_command()
	local function start_agent(agent_command: string?)
		return cx.agents:start({
			prompt = prompt,
			cwd = path,
			how = "tab",
			command = agent_command,
		})
	end
	local ok, res = pcall(start_agent, command)
	if command and not (ok and res) then
		cx:toast("warning", "Configured agent did not start; using Tern's default", tostring(res))
		ok, res = pcall(start_agent, nil)
	end
	if ok and res then
		consume()
		sync_after_open(cx)
		cx:toast("success", "Opened worktree agent", path)
		consume()
	else
		local tab, tab_err = cx.layout:new_tab({ cwd = path })
		if tab then
			consume()
			sync_after_open(cx)
			cx:toast("success", "Opened worktree", path)
			consume()
		else
			cx:toast("error", "Could not open worktree", tostring(tab_err or res))
		end
	end
	return { handled = true }
end)

-- ---------------------------------------------------------------------------
-- Contextual branch panel (sidebar.panel window mount). It follows the
-- focused pane's checkout and offers the next git/PR step for an open agent.
-- ---------------------------------------------------------------------------

local PANEL_MOUNT_ID = "branch"
local PANEL_UI_ENTRY = "branch"
local PANEL_POLL_MS = 5000
-- Re-query a PR's state at most this often; terminal PRs (merged/closed) are
-- never polled again unless a user action forces a refresh.
local PANEL_PR_TTL = 300
local PANEL_NOTICE_MS = 10000

local branch_panel: any = {
	mounted = false,
	unloaded = false,
	collapsed = false,
	context = nil,
	state = nil,
	pr = nil,
	pr_err = nil,
	pr_key = "",
	pr_loading = false,
	pr_cache = {},
	pr_gen = 0,
	busy = false,
	busy_label = "",
	agent_active = "",
	has_agent = false,
	notice = nil,
	notice_gen = 0,
	notice_timer = nil,
	gen = 0,
	refreshing = false,
	pending = false,
	force_pr = false,
	poll_timer = nil,
	model_sig = "",
	merge_prompt_id = 0,
}

local panel_refresh: any = nil
local panel_finish_refresh: any = nil
local panel_publish: any = nil

local function panel_text(value: any, max_len: number): string
	return worktree.safe_text(tostring(value or ""), max_len)
end

local function panel_pr_title(value: any): string
	return util.neutralize_untrusted(tostring(value or ""), 120)
end

local function panel_meta_pr(meta: any): any
	if type(meta) ~= "table" then
		return nil
	end
	local n = meta.prNumber
	if type(n) ~= "number" or n ~= n or n <= 0 or n > 1000000000 or n ~= math.floor(n) then
		return nil
	end
	local state = worktree.parse_pr_state(meta.prState) or ""
	local url_value = if type(meta.prUrl) == "string" and util.external_url_ok(meta.prUrl) then meta.prUrl else ""
	local title = ""
	if type(meta.displayName) == "string" and meta.nameSource == "pr" then
		title = string.gsub(meta.displayName, "^#%d+%s*", "")
	end
	return {
		number = n,
		url = url_value,
		title = title,
		state = state,
		isDraft = false,
		baseRefName = "",
		headRefName = if type(meta.prBranch) == "string" then meta.prBranch else "",
		mergeable = "",
		reviewDecision = "",
		checks = {},
	}
end

-- When a PR is merged/closed via the Git Tasks pane (or elsewhere), worktree
-- metadata records the terminal state before the branch panel's own GitHub
-- query refreshes. Prefer that newer terminal state over a cached/OPEN PR so
-- the sidebar updates on the next poll.
local function panel_meta_override(ctx: any, pr: any): any
	local stored = panel_meta_pr(if type(ctx) == "table" then ctx.meta else nil)
	if not stored then
		return nil
	end
	local stored_state = worktree.parse_pr_state(stored.state)
	if stored_state ~= "MERGED" and stored_state ~= "CLOSED" then
		return nil
	end
	local current_number = if type(pr) == "table" then tonumber(pr.number) else nil
	local current_state = if type(pr) == "table" then worktree.parse_pr_state(pr.state) else nil
	if current_number ~= nil and current_number ~= stored.number then
		return nil
	end
	if current_state ~= nil and current_state ~= "" and current_state ~= "OPEN" then
		return nil
	end
	if current_state == stored_state then
		return nil
	end
	local out: any = {}
	if type(pr) == "table" then
		for k, v in pr do
			out[k] = v
		end
	else
		for k, v in stored do
			out[k] = v
		end
	end
	out.number = stored.number
	out.state = stored_state
	if (type(out.url) ~= "string" or out.url == "") and stored.url ~= "" then
		out.url = stored.url
	end
	if (type(out.title) ~= "string" or out.title == "") and type(stored.title) == "string" then
		out.title = stored.title
	end
	return out
end

local function panel_sync_meta(ctx: any, pr: any): ()
	if type(ctx) ~= "table" or type(pr) ~= "table" or not ctx.meta then
		return
	end
	if not util.repo_ok(ctx.repo) or type(pr.number) ~= "number" then
		return
	end
	local payload: any = { number = pr.number, state = pr.state, title = pr.title }
	if type(pr.url) == "string" and util.external_url_ok(pr.url) then
		payload.url = pr.url
	end
	if type(pr.headRefName) == "string" and util.branch_ok(pr.headRefName) then
		payload.headRefName = pr.headRefName
	end
	pcall(function()
		worktree.apply_pr_sync(ctx.path, payload, function(): boolean
			return not branch_panel.unloaded
		end)
	end)
end

local function panel_clear_notice(): ()
	branch_panel.notice_gen += 1
	branch_panel.notice = nil
	if branch_panel.notice_timer then
		branch_panel.notice_timer:cancel()
		branch_panel.notice_timer = nil
	end
end

local function panel_set_notice(tone: string, text: string): ()
	if branch_panel.unloaded or text == "" then
		return
	end
	branch_panel.notice_gen += 1
	local gen = branch_panel.notice_gen
	branch_panel.notice = { tone = tone, text = panel_text(text, 240) }
	if branch_panel.notice_timer then
		branch_panel.notice_timer:cancel()
	end
	branch_panel.notice_timer = tern.timer(PANEL_NOTICE_MS, function(_cx: any)
		branch_panel.notice_timer = nil
		if branch_panel.unloaded or branch_panel.notice_gen ~= gen then
			return
		end
		branch_panel.notice = nil
		if panel_publish then
			panel_publish()
		end
	end)
end

local settle_runtime: any = {
	inflight = {},
	tried = {},
	active_blocked = {},
}

local panel_agent_active: any = nil

local function pane_is_dead(pane: any): boolean
	if type(pane) ~= "table" then
		return false
	end
	if pane.live == false then
		return true
	end
	if pane.exited ~= nil and pane.exited ~= false then
		return true
	end
	local kind = pane.kind
	if kind == "terminal" or kind == "agent" then
		return tostring(pane.program or "") == ""
	end
	if kind == nil or kind == "" then
		return tostring(pane.program or "") == ""
	end
	return false
end

local function pane_active(pane: any): boolean
	if type(pane) ~= "table" or pane.kind == "plugin" then
		return false
	end
	if pane.busy == true then
		return true
	end
	-- Notification/completion badges set pane.alert on idle panes; only treat
	-- explicit active-work/input states as blocking settlement.
	if type(pane.alert) == "string" then
		local low = string.lower(pane.alert)
		return low == "working" or low == "waiting" or low == "waiting_input"
			or low == "needs_input" or low == "input" or low == "running"
	end
	return false
end

local function settle_window_panes(cx: any, path: string, cb: (any?, string?) -> ())
	local ok, panes = pcall(function()
		return cx.session:panes()
	end)
	if not ok or type(panes) ~= "table" then
		cb(nil, "could not inspect window panes")
		return
	end
	local targets: { string } = { path }
	local entries: { any } = {}
	for _, pane in panes do
		if type(pane) == "table" then
			local kind = pane.kind
			if (kind == "terminal" or kind == "agent" or kind == "plugin")
				and type(pane.cwd) == "string" and pane.cwd ~= "" then
				local idx = #targets + 1
				table.insert(targets, pane.cwd)
				table.insert(entries, { pane = pane, index = idx })
			end
		end
	end
	if #entries == 0 then
		cb({}, nil)
		return
	end
	worktree.resolve_physical_paths(targets, function(): boolean
		return not branch_panel.unloaded
	end, function(resolved: any, err: string?)
		if branch_panel.unloaded then
			cb(nil, "stale")
			return
		end
		if err or type(resolved) ~= "table" then
			cb(nil, tostring(err or "could not resolve pane paths"))
			return
		end
		local target = worktree.canonical_path(resolved[1])
		if target == "" then
			cb({}, nil)
			return
		end
		local resolved_panes: { any } = {}
		for _, entry in entries do
			local pane = entry.pane
			table.insert(resolved_panes, {
				pane = pane.pane,
				kind = pane.kind,
				resolved_cwd = resolved[entry.index],
				title = pane.title,
				program = pane.program,
				busy = pane.busy == true,
				alert = pane.alert,
			})
		end
		local wt_paths: { [string]: boolean } = {}
		for _, entry in worktree.entries() do
			local key = worktree.canonical_path(entry.path)
			if key ~= "" then
				wt_paths[key] = true
			end
		end
		cb(worktree.matching_panes_resolved({ target }, resolved_panes, wt_paths), nil)
	end, nil, true)
end

local function settle_one(cx: any, path: string, opts: any, cb: (any, string?, any?) -> ())
	if settle_runtime.inflight[path] then
		cb(nil, "already settling", nil)
		return
	end
	local meta = if type(opts) == "table" and type(opts.meta) == "table"
		then opts.meta
		else worktree.get_meta(path)
	if type(meta) ~= "table" then
		cb(nil, "missing worktree metadata", nil)
		return
	end
	local manual = type(opts) == "table" and opts.manual == true
	local reason: string? = nil
	if meta.settledAt == nil then
		reason = if manual
			then (worktree.parse_settle_reason(opts.reason) or worktree.settle_reason_for_pr(meta.prState) or "manual")
			else worktree.auto_settle_reason(meta)
		if not reason then
			cb(nil, "thread is not completed", nil)
			return
		end
	else
		reason = worktree.parse_settle_reason(meta.settledReason) or "manual"
	end
	settle_runtime.inflight[path] = true
	local finished = false
	local function finish(result: any, err: string?, live_cx: any)
		if finished then
			return
		end
		finished = true
		settle_runtime.inflight[path] = nil
		cb(result, err, live_cx)
	end
	settle_window_panes(cx, path, function(matched: any, perr: string?)
		-- Path resolution is asynchronous: the context that started it has
		-- expired. Continue on a fresh timer context and never retain it.
		tern.timer(0, function(live_cx: any)
			if branch_panel.unloaded then
				finish(nil, "stale", nil)
				return
			end
			if not live_cx then
				finish(nil, "stale", nil)
				return
			end
			if perr or type(matched) ~= "table" then
				finish(nil, "could not inspect live panes: " .. tostring(perr or "unknown"), live_cx)
				return
			end
			for _, pane in matched do
				if pane_active(pane) then
					finish({ active = true, settled = meta.settledAt ~= nil, deleted = false }, nil, live_cx)
					return
				end
			end
			if type(panel_agent_active) == "function" and panel_agent_active(live_cx, path) ~= "" then
				finish({ active = true, settled = meta.settledAt ~= nil, deleted = false }, nil, live_cx)
				return
			end
			local closed = 0
			if live_cx and live_cx.layout ~= nil and type(live_cx.layout.close) == "function" then
				for _, pane in matched do
					if type(pane.pane) == "number" then
						local ok = pcall(function()
							live_cx.layout:close(pane.pane)
						end)
						if ok then
							closed += 1
						end
					end
				end
			end
			worktree.settle_thread(path, {
				reason = reason,
				branch = if type(opts) == "table" then opts.branch else nil,
				deleteWorktree = false,
				guard = function(): boolean
					return not branch_panel.unloaded
				end,
			}, function(result: any, serr: string?)
				if branch_panel.unloaded then
					finish(nil, "stale", live_cx)
					return
				end
				if serr or type(result) ~= "table" then
					finish(nil, serr or "could not settle thread", live_cx)
					return
				end
				-- Worktree deletion is deferred to the host's periodic cleanup
				-- worker once the thread has been settled past the grace period.
				result.cleanupScheduled = true
				result.closedPanes = closed
				result.deleted = false
				finish(result, nil, live_cx)
			end)
		end)
	end)
end

local function settle_scan_now(cx: any, opts: any): ()
	local o = opts or {}
	local only = if type(o.path) == "string" and o.path ~= "" then worktree.canonical_path(o.path) else nil
	for _, entry in meta_entries do
		local path = entry.path
		local meta = entry.meta
		if only == nil or path == only then
			local reason = nil
			if type(meta) == "table" and meta.settledAt == nil then
				reason = worktree.auto_settle_reason(meta)
			end
			if reason then
				local sig = tostring(meta.settledAt or 0) .. ":" .. tostring(meta.settledReason or "") .. ":" .. tostring(meta.prState or "")
				local retry = o.retry == true
					or (o.panes_changed == true and settle_runtime.active_blocked[path] == true)
				local panel_busy_here = branch_panel.busy == true
					and branch_panel.context ~= nil
					and branch_panel.context.path == path
				if (settle_runtime.tried[path] ~= sig or retry)
					and not settle_runtime.inflight[path]
					and not panel_busy_here then
						settle_runtime.tried[path] = sig
						settle_one(cx, path, { auto = true, reason = reason, meta = meta }, function(result: any, err: string?, live_cx: any)
						if branch_panel.unloaded then
							return
						end
						if result and result.active == true then
							settle_runtime.active_blocked[path] = true
						elseif result and result.settled == true then
							local note = tostring(result.note or "")
							settle_runtime.active_blocked[path] = result.deleted ~= true
								and result.queued ~= true
								and string.find(note, "live pane", 1, true) ~= nil
							if live_cx and load_meta_cache() then
								sync_open_tabs(live_cx)
							end
							if live_cx and type(thread_refresh) == "function" then
								thread_refresh(live_cx)
							end
							tern.timer(0, function(cx2: any)
								if cx2 then
									panel_refresh(cx2, { force_pr = false })
								end
							end)
						elseif err and err ~= "thread is not completed" and err ~= "missing worktree metadata" then
							settle_runtime.active_blocked[path] = true
						end
					end)
				end
			end
		end
	end
end

settle_scan = function(cx: any, opts: any): ()
	if branch_panel.unloaded or not cx then
		return
	end
	with_meta_batch(function()
		settle_scan_now(cx, opts)
	end)
end

local panel_has_agent_pane: any = nil

local function panel_run_settle(cx: any): ()
	if branch_panel.busy then
		return
	end
	local ctx = branch_panel.context
	if type(ctx) ~= "table" or not worktree.meta_key_ok(ctx.path) then
		return
	end
	if type(panel_has_agent_pane) == "function" and not panel_has_agent_pane(cx) then
		panel_set_notice("info", "Only agent threads can be settled")
		panel_publish()
		return
	end
	local path = ctx.path
	local meta = worktree.get_meta(path)
	if type(meta) ~= "table" then
		panel_set_notice("bad", "No worktree metadata to settle")
		panel_publish()
		return
	end
	if meta.settledAt ~= nil then
		panel_set_notice("info", "Thread already settled")
		panel_publish()
		return
	end
	branch_panel.busy = true
	branch_panel.busy_label = "Settling…"
	panel_clear_notice()
	panel_publish()
	settle_runtime.tried[path] = nil
	settle_runtime.active_blocked[path] = nil
		local reason = worktree.settle_reason_for_pr(meta.prState) or "manual"
		settle_one(cx, path, { manual = true, reason = reason, meta = meta }, function(result: any, err: string?, live_cx: any)
			if branch_panel.unloaded then
				return
			end
			branch_panel.busy = false
			branch_panel.busy_label = ""
			local settled_ok = false
			if err then
				panel_set_notice("bad", tostring(err))
			elseif result and result.active == true then
				panel_set_notice("warn", "Thread has active work; stop or finish it before settling")
			elseif result and result.cleanupScheduled == true then
				settled_ok = true
				panel_set_notice("ok", "Thread settled; cleanup runs after a few days")
			elseif result and result.deleted == true then
				settled_ok = true
				panel_set_notice("ok", "Thread settled; worktree deleted")
			elseif result and result.settled == true then
				settled_ok = true
				local note = tostring(result.note or "")
				panel_set_notice("warn", "Thread settled; worktree kept" .. (if note ~= "" then ": " .. note else ""))
			else
				panel_set_notice("bad", "Could not settle thread")
			end
		if result and result.cleanupScheduled == true and live_cx then
			pcall(function()
				live_cx:toast("success", "Thread settled", "Cleanup runs after a few days")
			end)
		end
		load_meta_cache()
		panel_publish()
		if live_cx and type(thread_refresh) == "function" then
			thread_refresh(live_cx)
		end
		tern.timer(0, function(cx2: any)
			if cx2 then
				panel_refresh(cx2, { force_pr = false })
			end
		end)
		if settled_ok then
			schedule_focus_after_settle(live_cx or cx)
		end
	end)
end

local function thread_toast(live_cx: any, level: string, text: string, sub: string?): ()
	if live_cx and live_cx.toast ~= nil and type(live_cx.toast) == "function" then
		pcall(function()
			live_cx:toast(level, text, sub)
		end)
	end
end

local function thread_settle_plain(cx: any, item: any): ()
	local cwd = tostring(item.cwd or "")
	local project = tostring(item.project or "")
	local title = tostring(item.title or "")
	local is_start = item.startTab == true or title == "Git Tasks · start"
	local can_record = not is_start and project ~= "No project" and util.repo_ok(project)
	if can_record and worktree.meta_key_ok(cwd) then
		local record = {
			path = cwd,
			repo = project,
			repoRoot = cwd,
			displayName = tostring(item.title or "Thread"),
			branch = tostring(item.branch or ""),
			settledAt = os.time(),
			settledReason = "manual",
			worktreeDeleted = false,
			branchDeleted = false,
			note = "tab closed",
		}
		local pr_number = tonumber(item.prNumber)
		if pr_number and pr_number > 0 then
			record.prNumber = pr_number
			record.prState = tostring(item.prState or "")
			record.prUrl = tostring(item.prUrl or "")
		end
		worktree.upsert_settled(record)
	end
	thread_close_tab(cx, item)
	thread_toast(cx, "success", "Thread settled")
	schedule_focus_after_settle(cx)
	thread_panel.model_sig = ""
	if type(schedule_thread_refresh) == "function" then
		schedule_thread_refresh()
	end
end

local function thread_run_settle(cx: any, path: any): ()
	if branch_panel.unloaded or not cx then
		return
	end
	local key = worktree.canonical_path(path)
	if not worktree.meta_key_ok(key) then
		thread_toast(cx, "error", "No worktree metadata to settle")
		return
	end
	local matches_branch = type(branch_panel.context) == "table" and branch_panel.context.path == key
	if matches_branch and branch_panel.busy then
		return
	end
	local meta = worktree.get_meta(key)
	if type(meta) ~= "table" then
		thread_toast(cx, "error", "No worktree metadata to settle")
		return
	end
	if matches_branch then
		branch_panel.busy = true
		branch_panel.busy_label = "Settling…"
		panel_clear_notice()
		panel_publish()
	end
	settle_runtime.tried[key] = nil
	settle_runtime.active_blocked[key] = nil
	local reason = worktree.settle_reason_for_pr(meta.prState) or "manual"
		settle_one(cx, key, { manual = true, reason = reason, meta = meta }, function(result: any, err: string?, live_cx: any)
		if branch_panel.unloaded then
			return
		end
		if matches_branch then
			branch_panel.busy = false
			branch_panel.busy_label = ""
		end
		local level = "success"
		local text = "Thread settled"
		local sub: string? = "Cleanup runs after a few days"
		local settled_ok = false
		if err then
			level = "error"
			text = tostring(err)
			sub = nil
		elseif result and result.active == true then
			level = "warning"
			text = "Thread has active work"
			sub = "Stop or finish it before settling"
		elseif result and result.cleanupScheduled == true then
			settled_ok = true
			level = "success"
			text = "Thread settled"
			sub = "Cleanup runs after a few days"
		elseif result and result.deleted == true then
			settled_ok = true
			level = "success"
			text = "Thread settled"
			sub = "Worktree deleted"
		elseif result and result.settled == true then
			settled_ok = true
			level = "warning"
			local note = tostring(result.note or "")
			text = "Thread settled; worktree kept" .. (if note ~= "" then ": " .. note else "")
			sub = nil
		else
			level = "error"
			text = "Could not settle thread"
			sub = nil
		end
		if matches_branch then
			local tone = if err then "bad"
				elseif result and result.active == true then "warn"
				elseif result and result.settled == true then "ok"
				else "bad"
			panel_set_notice(tone, text .. (if sub and sub ~= "" then "; " .. sub else ""))
		else
			thread_toast(live_cx or cx, level, text, sub)
		end
		load_meta_cache()
		if matches_branch and panel_publish then
			panel_publish()
		end
		if live_cx and type(thread_refresh) == "function" then
			thread_refresh(live_cx)
		end
		tern.timer(0, function(cx2: any)
			if cx2 then
				panel_refresh(cx2, { force_pr = false })
				if type(thread_refresh) == "function" then
					thread_refresh(cx2)
				end
			end
		end)
		if settled_ok then
			schedule_focus_after_settle(live_cx or cx)
		end
	end)
end

local function panel_clean_cwd(raw: any): string?
	if type(raw) ~= "string" or raw == "" or #raw > 4096 then
		return nil
	end
	if string.find(raw, "[%z\1-\31\127]") or worktree.has_dotdot(raw) then
		return nil
	end
	local clean = worktree.canonical_path(raw)
	if clean == "" or not worktree.meta_key_ok(clean) then
		return nil
	end
	return clean
end

panel_agent_active = function(cx: any, path: string): string
	if not cx or path == "" then
		return ""
	end
	local ok_get, agents_cx = pcall(function()
		return cx.agents
	end)
	if not ok_get or agents_cx == nil then
		return ""
	end
	local ok, agents = pcall(function()
		return agents_cx:list()
	end)
	if not ok or type(agents) ~= "table" then
		return ""
	end
	local working = false
	local waiting = false
	-- Worktrees live under <main>/.worktrees/<id>, so a prefix check would
	-- count an agent working in a linked worktree as working on the main
	-- checkout too. Only agents whose own checkout is `path` count.
	ensure_meta_cache()
	local wt_paths: { [string]: boolean } = {}
	for k in meta_cache do
		if type(k) == "string" then
			wt_paths[k] = true
		end
	end
	-- Renamed worktree folders leave a symlink at the old path (kept in the
	-- alias map) and pane cwds may keep reporting that old path. Resolve it to
	-- the current worktree path before deciding which checkout an agent is in.
	for old in meta_aliases do
		if type(old) == "string" then
			wt_paths[old] = true
		end
	end
	local target = worktree.resolve_alias_path(path, meta_aliases)
	for _, agent in agents do
		if type(agent) == "table" then
			local state = tostring(agent.state or "")
			if state == "working" or state == "waiting_input" then
				local cwd = panel_clean_cwd(agent.cwd)
				if cwd then
					cwd = worktree.resolve_alias_path(cwd, meta_aliases)
				end
				if cwd and worktree.cwd_in_checkout(cwd, target, wt_paths) then
					if state == "working" then
						working = true
					else
						waiting = true
					end
				end
			end
		end
	end
	if working then
		return "working"
	end
	if waiting then
		return "waiting_input"
	end
	return ""
end

panel_has_agent_pane = function(cx: any): boolean
	if not cx then
		return false
	end
	local ok_id, id = pcall(function()
		return cx.session:focused()
	end)
	if not ok_id or type(id) ~= "number" then
		return false
	end
	local ok_pane, pane = pcall(function()
		return cx.session:pane(id)
	end)
	if not ok_pane or type(pane) ~= "table" then
		return false
	end
	if pane.kind == "agent" then
		return true
	end
	local tab_id = pane.tab
	if type(tab_id) ~= "number" then
		local ok_tab, mapped = pcall(function()
			return cx.session:tab_of(id)
		end)
		if ok_tab and type(mapped) == "number" then
			tab_id = mapped
		end
	end
	if type(tab_id) ~= "number" then
		return false
	end
	local ok_panes, panes = pcall(function()
		return cx.session:panes()
	end)
	if not ok_panes or type(panes) ~= "table" then
		return false
	end
	for _, candidate in panes do
		if type(candidate) == "table" and candidate.tab == tab_id and candidate.kind == "agent" then
			return true
		end
	end
	return false
end

local function panel_focused_cwd(cx: any): string?
	local ok, id = pcall(function()
		return cx.session:focused()
	end)
	if not ok or type(id) ~= "number" then
		return nil
	end
	local ok2, pane = pcall(function()
		return cx.session:pane(id)
	end)
	if not ok2 or type(pane) ~= "table" then
		return nil
	end
	local direct = panel_clean_cwd(pane.cwd)
	if direct then
		return direct
	end
	-- A focused Git Tasks/plugin block may have no cwd; the tab's agent or
	-- terminal pane still identifies the repository the thread is working in.
	local tab_id = pane.tab
	if type(tab_id) ~= "number" then
		local ok_tab, mapped = pcall(function()
			return cx.session:tab_of(id)
		end)
		if ok_tab and type(mapped) == "number" then
			tab_id = mapped
		end
	end
	if type(tab_id) ~= "number" then
		return nil
	end
	local ok_panes, panes = pcall(function()
		return cx.session:panes()
	end)
	if not ok_panes or type(panes) ~= "table" then
		return nil
	end
	local fallback: string? = nil
	for _, candidate in panes do
		if type(candidate) == "table" and candidate.tab == tab_id and candidate.pane ~= id then
			local clean = panel_clean_cwd(candidate.cwd)
			if clean then
				if candidate.kind == "agent" then
					return clean
				end
				fallback = fallback or clean
			end
		end
	end
	return fallback
end

local function panel_context_for(cwd: string, cb: (any) -> ()): ()
	ensure_meta_cache()
	local meta_path, meta = lookup_worktree(cwd)
	if meta_path and meta then
		local repo = if type(meta.repo) == "string" then meta.repo else ""
		cb({
			cwd = cwd,
			path = meta_path,
			repo = repo,
			can_pr = util.repo_ok(repo),
			meta = meta,
		})
		return
	end
	git.toplevel(cwd, function(root: string?, err: string?)
		if err or not root then
			cb(nil)
			return
		end
		local key = worktree.canonical_path(root)
		if key == "" or not worktree.meta_key_ok(key) then
			cb(nil)
			return
		end
		load_meta_cache()
		local direct = meta_cache[key]
		if direct then
			cb({
				cwd = cwd,
				path = key,
				repo = tostring(direct.repo or ""),
				can_pr = util.repo_ok(direct.repo),
				meta = direct,
			})
			return
		end
		git.detect_repo(key, function(repo: string?)
			local r = if type(repo) == "string" then repo else ""
			if r ~= "" and worktree.meta_key_ok(key) then
				git.common_root(key, function(main_root: string?, root_err: string?)
					if root_err or not main_root then
						cb({
							cwd = cwd,
							path = key,
							repo = r,
							can_pr = util.repo_ok(r),
							meta = nil,
						})
						return
					end
					local prefix = main_root .. "/.worktrees/"
					if key ~= main_root and string.sub(key, 1, #prefix) == prefix and #key > #prefix then
						local ensured = worktree.ensure_meta(key, {
							repo = r,
							repoRoot = main_root,
							displayName = worktree.fallback_display(r),
							nameSource = "auto",
							provisionalBranch = false,
							createdAt = os.time(),
						})
						if ensured then
							load_meta_cache()
						end
						cb({
							cwd = cwd,
							path = key,
							repo = r,
							can_pr = util.repo_ok(r),
							meta = meta_cache[key] or ensured,
						})
						return
					end
					cb({
						cwd = cwd,
						path = key,
						repo = r,
						can_pr = util.repo_ok(r),
						meta = nil,
					})
				end)
				return
			end
			cb({
				cwd = cwd,
				path = key,
				repo = r,
				can_pr = util.repo_ok(r),
				meta = nil,
			})
		end)
	end)
end

local function panel_build_model(): any
	local p = branch_panel
	local collapsed = p.collapsed == true
	if not p.context or not p.state then
		return { active = false, collapsed = collapsed }
	end
	local st = p.state
	local ctx = p.context
	if type(st) ~= "table" or not st.exists or not st.isGit then
		return { active = false, collapsed = collapsed }
	end
	local pr = p.pr
	local pr_absent = pr == nil
	local pr_blocked = pr_absent and (p.pr_loading == true or (type(p.pr_err) == "string" and p.pr_err ~= ""))
	local can_pr = ctx.can_pr == true and not pr_blocked
	local primary = git.panel_primary(st, pr, { canPr = can_pr })
	if type(p.pr_err) == "string" and p.pr_err ~= "" and pr_absent and primary.kind == "unavailable" then
		primary = {
			kind = "unavailable",
			label = "GitHub unavailable",
			hint = panel_text(p.pr_err, 240),
			steps = {},
		}
	end
	local primary_out: any = {
		kind = tostring(primary.kind or "unavailable"),
		label = panel_text(primary.label or "", 80),
		hint = if type(primary.hint) == "string" then panel_text(primary.hint, 240) else "",
		steps = if type(primary.steps) == "table" then primary.steps else {},
		url = primary.url,
		disabled = primary.disabled == true,
	}
	if primary_out.kind == "open-pr" and not util.external_url(primary_out.url) then
		primary_out.disabled = true
		primary_out.hint = "No pull request URL"
	end
	if p.busy == true then
		primary_out.disabled = true
	end

	local actions = git.panel_actions(st, pr, { canPr = can_pr })
	local actions_out: { any } = {}
	for _, action in actions do
		if type(action) == "table" and type(action.id) == "string" then
			table.insert(actions_out, {
				id = action.id,
				label = panel_text(action.label or action.id, 80),
				disabled = action.disabled == true or p.busy == true,
			})
		end
	end
	local settled_thread = type(ctx.meta) == "table" and ctx.meta.settledAt ~= nil
	if type(ctx.meta) == "table" and not settled_thread and p.has_agent == true and worktree.meta_key_ok(ctx.path) then
		local pos = #actions_out + 1
		for i, action in actions_out do
			if action.id == "open-folder" or action.id == "refresh" then
				pos = i
				break
			end
		end
		table.insert(actions_out, pos, {
			id = "settle",
			label = "Settle thread",
			disabled = p.busy == true,
		})
	end

	local agent_active = tostring(p.agent_active or "")
	if agent_active == "working" or agent_active == "waiting_input" then
		local label = if agent_active == "working" then "Work in progress…" else "Agent waiting for input…"
		local hint = if agent_active == "working"
			then "Wait for the agent to finish before committing or pushing."
			else "Respond to the agent before committing or pushing."
		primary_out = {
			kind = "unavailable",
			label = label,
			hint = hint,
			steps = {},
			disabled = true,
		}
		actions_out = {}
	end
	local branch = if type(st.branch) == "string" then st.branch else ""
	local base = panel_text(st.base or "", 60)
	local adds = math.max(0, tonumber(st.adds) or 0)
	local dels = math.max(0, tonumber(st.dels) or 0)
	local base_ahead = math.max(0, tonumber(st.base_ahead) or 0)
	local changes = math.max(0, tonumber(st.changes) or 0)
	local untracked = math.max(0, tonumber(st.untracked) or 0)
	local summary: string
	local summary_tone: string
	if st.dirty == true then
		local n = math.max(changes, 1)
		summary = tostring(n) .. (if n == 1 then " change" else " changes")
		if untracked > 0 then
			summary ..= " · " .. tostring(untracked) .. " new"
		end
		summary_tone = "warn"
	else
		summary = "clean"
		summary_tone = "ok"
	end
	local upstream = tostring(st.upstream or "")
	local has_upstream = upstream ~= ""
	local ahead_show = if has_upstream then math.max(0, tonumber(st.ahead) or 0) else 0
	local behind_show = if has_upstream then math.max(0, tonumber(st.behind) or 0) else 0
	local sync_parts: { string } = {}
	if ahead_show > 0 then
		table.insert(sync_parts, "↑" .. tostring(ahead_show))
	end
	if behind_show > 0 then
		table.insert(sync_parts, "↓" .. tostring(behind_show))
	end
	local sync = table.concat(sync_parts, " ")
	if sync == "" then
		sync = if not has_upstream then "not pushed" else "in sync"
	end
	local has_diff = base ~= "" and (adds > 0 or dels > 0 or base_ahead > 0 or changes > 0 or untracked > 0)

	local pr_out: any = nil
	if type(pr) == "table" then
		local checks = if type(pr.checks) == "table" then pr.checks
			elseif type(pr.statusCheckRollup) == "table" then pr.statusCheckRollup else {}
		local cs = util.check_summary({ checks = checks })
		local checks_tone = if cs.tone == "ok" then "ok"
			elseif cs.tone == "fail" then "bad"
			elseif cs.tone == "pending" then "warn" else "muted"
		local rd = string.upper(tostring(pr.reviewDecision or ""))
		local review_tone = if rd == "APPROVED" then "ok" elseif rd == "CHANGES_REQUESTED" then "bad" else "muted"
		pr_out = {
			number = tonumber(pr.number) or 0,
			title = panel_pr_title(pr.title),
			state = string.upper(tostring(pr.state or "")),
			draft = pr.isDraft == true,
			baseRefName = panel_text(pr.baseRefName or "", 80),
			checks = { label = panel_text(cs.label or "", 60), tone = checks_tone },
			review = panel_text(util.review_label(pr.reviewDecision or ""), 40),
			reviewTone = review_tone,
		}
	end
	local merge_base = panel_text(primary.mergeBase or (if pr_out then pr_out.baseRefName else "") or base or "", 60)
	if merge_base == "" then
		merge_base = "main"
	end
	local notice = if type(p.notice) == "table" and tostring(p.notice.text or "") ~= "" then {
		tone = tostring(p.notice.tone or "muted"),
		text = panel_text(p.notice.text, 240),
	} else nil
	local raw_repo = if type(ctx.repo) == "string" then ctx.repo else ""
	local repo_url = if util.repo_ok(raw_repo) then "https://github.com/" .. raw_repo else ""

	return {
		active = true,
		collapsed = collapsed,
		busy = p.busy == true,
		busyLabel = panel_text(p.busy_label or "Working…", 40),
		agentActive = agent_active,
		agentWorking = agent_active == "working",
		agentWaiting = agent_active == "waiting_input",
		repo = panel_text(raw_repo, 80),
		repoUrl = repo_url,
		branch = panel_text(if branch ~= "" then branch else "detached", 80),
		detached = branch == "",
		summary = summary,
		summaryTone = summary_tone,
		sync = sync,
		base = base,
		hasDiff = has_diff,
		adds = adds,
		dels = dels,
		changes = changes,
		untracked = untracked,
		pr = pr_out,
		prLoading = p.pr_loading == true,
		prError = if type(p.pr_err) == "string" and p.pr_err ~= "" then panel_text(p.pr_err, 240) else "",
		notice = notice,
		primary = primary_out,
		mergeBase = merge_base,
		actions = actions_out,
		settled = settled_thread,
		mergePromptId = branch_panel.merge_prompt_id or 0,
	}
end

panel_publish = function(): ()
	if branch_panel.unloaded or not branch_panel.mounted then
		return
	end
	local model = panel_build_model()
	local ok, sig = pcall(tern.json.encode, model)
	local key = if ok and type(sig) == "string" then sig else ""
	if key ~= "" and key == branch_panel.model_sig then
		return
	end
	branch_panel.model_sig = key
	tern.ui.update(PANEL_MOUNT_ID, model)
	if type(schedule_thread_refresh) == "function" then
		schedule_thread_refresh()
	end
end

local function panel_schedule_poll(): ()
	if branch_panel.unloaded or branch_panel.poll_timer then
		return
	end
	if not branch_panel.context or not branch_panel.state or not branch_panel.state.isGit then
		return
	end
	branch_panel.poll_timer = tern.timer(PANEL_POLL_MS, function(cx: any)
		branch_panel.poll_timer = nil
		if branch_panel.unloaded then
			return
		end
		if cx and not branch_panel.busy then
			panel_refresh(cx, { force_pr = false })
		else
			panel_schedule_poll()
		end
	end)
end

panel_finish_refresh = function(): ()
	branch_panel.refreshing = false
	if branch_panel.unloaded then
		return
	end
	if branch_panel.pending then
		branch_panel.pending = false
		tern.timer(0, function(cx: any)
			if branch_panel.unloaded or not cx then
				return
			end
			panel_refresh(cx, { force_pr = false })
		end)
		return
	end
	panel_schedule_poll()
end

local function panel_set_inactive(): ()
	branch_panel.gen += 1
	branch_panel.pr_gen += 1
	branch_panel.context = nil
	branch_panel.state = nil
	branch_panel.pr = nil
	branch_panel.pr_err = nil
	branch_panel.pr_key = ""
	branch_panel.pr_loading = false
	branch_panel.agent_active = ""
	branch_panel.has_agent = false
	if branch_panel.poll_timer then
		branch_panel.poll_timer:cancel()
		branch_panel.poll_timer = nil
	end
	panel_publish()
end

local function panel_run_checkout(ctx: any, gen: number, force_pr: boolean): ()
	git.checkout_state(ctx.path, { repo = ctx.repo }, function(st: any)
		if branch_panel.unloaded or gen ~= branch_panel.gen then
			return
		end
		-- A poll that was already in flight when an action started must not
		-- publish the half-finished state (e.g. commit done, push pending).
		if branch_panel.busy then
			panel_finish_refresh()
			return
		end
		if type(st) ~= "table" then
			st = { exists = false, isGit = false, error = "" }
		end
		branch_panel.state = st
		if not st.exists or not st.isGit then
			panel_set_inactive()
			panel_finish_refresh()
			return
		end
		load_meta_cache()
		ctx.meta = meta_cache[ctx.path] or ctx.meta
		if thread_note_dirty(ctx.path, st.dirty == true) and type(schedule_thread_refresh) == "function" then
			schedule_thread_refresh()
		end
		local branch = if type(st.branch) == "string" then st.branch else ""
		local pr_key = if util.repo_ok(ctx.repo) and branch ~= "" then ctx.repo .. "\0" .. branch else ""
		if pr_key == "" then
			branch_panel.pr_gen += 1
			branch_panel.pr_key = ""
			branch_panel.pr = nil
			branch_panel.pr_err = nil
			branch_panel.pr_loading = false
			panel_publish()
			panel_finish_refresh()
			return
		end
		local meta_pr = panel_meta_pr(ctx.meta)
		local cached = branch_panel.pr_cache[pr_key]
		local cache_fresh = type(cached) == "table" and type(cached.at) == "number"
			and (os.time() - cached.at) <= PANEL_PR_TTL
		local current_state = if type(branch_panel.pr) == "table"
			then worktree.parse_pr_state(branch_panel.pr.state) else nil
		local terminal_pr = current_state == "MERGED" or current_state == "CLOSED"
		if not force_pr and branch_panel.pr_key == pr_key then
			local overridden = panel_meta_override(ctx, branch_panel.pr or meta_pr)
			if overridden ~= nil then
				branch_panel.pr = overridden
				local over_state = worktree.parse_pr_state(overridden.state)
				terminal_pr = over_state == "MERGED" or over_state == "CLOSED"
				if cache_fresh then
					branch_panel.pr_cache[pr_key] = { at = os.time(), pr = overridden, err = nil }
				end
				panel_publish()
			end
			-- Never re-query a merged/closed PR, and never stack a second
			-- request on top of one already in flight for this branch.
			if cache_fresh or terminal_pr or branch_panel.pr_loading == true then
				panel_finish_refresh()
				return
			end
		end
		if not force_pr and cache_fresh then
			local cached_pr = cached.pr
			if cached_pr == nil then
				cached_pr = panel_meta_pr(ctx.meta)
			end
			local overridden = panel_meta_override(ctx, cached_pr)
			if overridden ~= nil then
				cached_pr = overridden
			end
			branch_panel.pr_key = pr_key
			branch_panel.pr = cached_pr
			branch_panel.pr_err = cached.err
			branch_panel.pr_loading = false
			if cached_pr then
				panel_sync_meta(ctx, cached_pr)
			end
			panel_publish()
			panel_finish_refresh()
			return
		end
		local keep_pr = branch_panel.pr_key == pr_key and branch_panel.pr ~= nil
		branch_panel.pr_key = pr_key
		if not keep_pr then
			branch_panel.pr = meta_pr
		end
		branch_panel.pr_err = nil
		branch_panel.pr_loading = true
		branch_panel.pr_gen += 1
		local pgen = branch_panel.pr_gen
		-- Mark the attempt now so the 5 s checkout poll cannot fire another
		-- GitHub request while this one is still running.
		branch_panel.pr_cache[pr_key] = { at = os.time(), pr = branch_panel.pr, err = branch_panel.pr_err }
		panel_publish()
		panel_finish_refresh()
		gh.pr_summary_for_branch(ctx.repo, branch, function(pr: any, err: string?)
			if branch_panel.unloaded or pgen ~= branch_panel.pr_gen then
				return
			end
			if branch_panel.pr_key ~= pr_key then
				return
			end
			branch_panel.pr_loading = false
			if err then
				branch_panel.pr_err = panel_text(err, 240)
				branch_panel.pr_cache[pr_key] = { at = os.time(), pr = branch_panel.pr, err = branch_panel.pr_err }
			else
				branch_panel.pr_err = nil
				-- A merged/closed PR can disappear from the branch query while
				-- worktree metadata still records it. Keep showing that PR at
				-- the bottom of the card instead of dropping the section.
				local next_pr = pr
				if next_pr == nil then
					local stored = panel_meta_pr(ctx.meta)
					local meta_branch = if type(ctx.meta) == "table" and type(ctx.meta.prBranch) == "string"
						then ctx.meta.prBranch else ""
					if stored and (meta_branch == "" or meta_branch == branch) then
						next_pr = stored
					end
				end
				branch_panel.pr = next_pr
				branch_panel.pr_cache[pr_key] = { at = os.time(), pr = next_pr, err = nil }
				if next_pr then
					panel_sync_meta(ctx, next_pr)
				end
			end
			panel_publish()
		end)
	end)
end

local function panel_refresh_now(cx: any, opts: any): ()
	-- Do not poll the checkout mid-action: after commit the push is still
	-- running, and publishing that intermediate state flips the button to
	-- "Push" before the flow finishes and refreshes to the real result.
	if branch_panel.busy then
		panel_schedule_poll()
		return
	end
	if type(opts) == "table" and opts.force_pr == true then
		branch_panel.force_pr = true
	end
	branch_panel.pending = true
	if branch_panel.refreshing then
		return
	end
	branch_panel.refreshing = true
	branch_panel.pending = false
	branch_panel.gen += 1
	local gen = branch_panel.gen
	local force_pr = branch_panel.force_pr == true
	branch_panel.force_pr = false
	local cwd = panel_focused_cwd(cx)
	if not cwd then
		panel_set_inactive()
		panel_finish_refresh()
		return
	end
	if branch_panel.context and branch_panel.context.cwd == cwd then
		local agent_now = panel_agent_active(cx, tostring(branch_panel.context.path or ""))
		local has_agent_now = panel_has_agent_pane(cx)
		if agent_now ~= branch_panel.agent_active or has_agent_now ~= branch_panel.has_agent then
			branch_panel.agent_active = agent_now
			branch_panel.has_agent = has_agent_now
			branch_panel.model_sig = ""
			panel_publish()
		end
		panel_run_checkout(branch_panel.context, gen, force_pr)
		return
	end
	panel_context_for(cwd, function(ctx: any)
		if branch_panel.unloaded or gen ~= branch_panel.gen then
			return
		end
		if not ctx then
			panel_set_inactive()
			panel_finish_refresh()
			return
		end
		branch_panel.context = ctx
		branch_panel.state = nil
		branch_panel.pr = nil
		branch_panel.pr_err = nil
		branch_panel.pr_loading = false
		branch_panel.pr_key = ""
		branch_panel.pr_gen += 1
		branch_panel.agent_active = ""
		branch_panel.has_agent = false
		panel_clear_notice()
		panel_run_checkout(ctx, gen, force_pr)
		tern.timer(0, function(live_cx: any)
			if not live_cx or branch_panel.unloaded or branch_panel.context ~= ctx then
				return
			end
			local agent_now = panel_agent_active(live_cx, tostring(ctx.path or ""))
			local has_agent_now = panel_has_agent_pane(live_cx)
			if agent_now ~= branch_panel.agent_active or has_agent_now ~= branch_panel.has_agent then
				branch_panel.agent_active = agent_now
				branch_panel.has_agent = has_agent_now
				branch_panel.model_sig = ""
				panel_publish()
			end
		end)
	end)
end

panel_refresh = function(cx: any, opts: any): ()
	if branch_panel.unloaded or not branch_panel.mounted or not cx then
		return
	end
	with_meta_batch(function()
		panel_refresh_now(cx, opts)
	end)
end

local function panel_same_context(path: string): boolean
	return not branch_panel.unloaded and branch_panel.context ~= nil and branch_panel.context.path == path
end

local function panel_has_step(steps: { string }, want: string): boolean
	for _, step in steps do
		if step == want then
			return true
		end
	end
	return false
end

local function panel_steps_ok(steps: any, ctx: any): { string }?
	if type(ctx) ~= "table" then
		return nil
	end
	return git.panel_steps_valid(steps, {
		canPr = ctx.can_pr == true,
		repoOk = util.repo_ok(ctx.repo),
		pr = branch_panel.pr,
	})
end

local function panel_run_flow(steps: any, ctx: any, st: any, cx: any): ()
	if branch_panel.busy or type(ctx) ~= "table" or type(st) ~= "table" then
		return
	end
	local safe_steps = panel_steps_ok(steps, ctx)
	if not safe_steps then
		return
	end
	if not util.branch_ok(st.branch) or not ctx.path or not worktree.meta_key_ok(ctx.path) then
		return
	end
	local title: string? = nil
	if type(ctx.meta) == "table" and type(ctx.meta.displayName) == "string" and ctx.meta.displayName ~= "" then
		local stripped = string.gsub(ctx.meta.displayName, "^#%d+%s+", "")
		local cleaned = worktree.safe_text(stripped, 72)
		if cleaned ~= "" then
			title = cleaned
		end
	end
	local item: any = { kind = "worktree", number = 0, repo = ctx.repo, title = title, nameSource = if type(ctx.meta) == "table" then ctx.meta.nameSource else nil }
	local action: any = { steps = safe_steps }
	local want_pr = false
	for _, step in safe_steps do
		if step == "pr" then
			want_pr = true
		end
	end
	local busy_label = if want_pr then "Creating PR…"
		elseif safe_steps[#safe_steps] == "rebase" then "Rebasing…"
		elseif safe_steps[#safe_steps] == "pull-merge" then "Merging upstream…"
		elseif safe_steps[#safe_steps] == "pull" then "Pulling…"
		elseif safe_steps[#safe_steps] == "push" then "Pushing…"
		elseif safe_steps[#safe_steps] == "commit" then "Committing…"
		else "Working…"
	branch_panel.busy = true
	branch_panel.busy_label = busy_label
	panel_clear_notice()
	panel_publish()
	local path = ctx.path
	local branch = tostring(st.branch)
	local commit_title = git.commit_title(item, branch)
	git.run_flow(item, path, branch, st, action, function(pr_url: string?, err: string?)
		if branch_panel.unloaded then
			return
		end
		branch_panel.busy = false
		branch_panel.busy_label = ""
		local same = panel_same_context(path)
		if err then
			if same then
				panel_set_notice("bad", tostring(err))
			end
		else
			local same_state = branch_panel.state == st and branch_panel.context ~= nil
				and branch_panel.context.path == path
			if same_state then
				if panel_has_step(safe_steps, "commit") then
					st.dirty = false
					st.changes = 0
					st.untracked = 0
					if type(st.base) == "string" and st.base ~= "" then
						st.base_ahead = math.max(0, tonumber(st.base_ahead) or 0) + 1
					end
					if type(st.upstream) == "string" and st.upstream ~= "" then
						st.ahead = math.max(0, tonumber(st.ahead) or 0) + 1
					end
				end
				if panel_has_step(safe_steps, "push") then
					if type(st.upstream) ~= "string" or st.upstream == "" then
						st.upstream = "origin/" .. branch
					end
					st.ahead = 0
					st.behind = 0
				end
				if panel_has_step(safe_steps, "pull") or panel_has_step(safe_steps, "rebase") or panel_has_step(safe_steps, "pull-merge") then
					st.behind = 0
				end
				thread_note_dirty(path, st.dirty == true)
			end
			local number: number? = nil
			if pr_url then
				number = worktree.parse_pr_url(pr_url)
				if number then
					local base = string.gsub(tostring(st.base or ""), "^origin/", "")
					local created: any = {
						number = number,
						url = pr_url,
						title = commit_title,
						state = "OPEN",
						isDraft = false,
						baseRefName = base,
						headRefName = branch,
						mergeable = "",
						reviewDecision = "",
						checks = {},
					}
					local pr_key = if util.repo_ok(ctx.repo) then ctx.repo .. "\0" .. branch else ""
					if pr_key ~= "" and branch_panel.pr_key == pr_key then
						branch_panel.pr = created
						branch_panel.pr_err = nil
						branch_panel.pr_loading = false
						branch_panel.pr_cache[pr_key] = { at = os.time(), pr = created, err = nil }
					end
					panel_sync_meta(ctx, created)
				end
			end
			if same then
				if number then
					panel_set_notice("ok", "Created PR #" .. tostring(number) .. " — choose merge method")
				elseif pr_url then
					panel_set_notice("ok", "Pull request created")
				elseif panel_has_step(safe_steps, "rebase") then
					panel_set_notice("ok", "Rebased onto upstream")
				elseif panel_has_step(safe_steps, "pull-merge") then
					panel_set_notice("ok", "Merged upstream into branch")
				else
					panel_set_notice("ok", "Checkout updated")
				end
			end
			if want_pr then
				branch_panel.force_pr = true
				if number then
					branch_panel.merge_prompt_id = (branch_panel.merge_prompt_id or 0) + 1
				end
			end
		end
		panel_publish()
		tern.timer(0, function(cx: any)
			if branch_panel.unloaded or not cx then
				return
			end
			panel_refresh(cx, { force_pr = branch_panel.force_pr == true })
		end)
	end, { agentCommand = configured_agent_command(cx) })
end

local function panel_run_merge(method: any, cx: any): ()
	if branch_panel.busy or not git.panel_merge_method_ok(method) then
		return
	end
	local ctx = branch_panel.context
	local st = branch_panel.state
	local pr = branch_panel.pr
	if not ctx or type(st) ~= "table" or not st.isGit or type(pr) ~= "table" then
		return
	end
	local number = tonumber(pr.number)
	if type(number) ~= "number" or number ~= number or number <= 0 or number > 1000000000 or number ~= math.floor(number) then
		return
	end
	if string.upper(tostring(pr.state or "")) ~= "OPEN" then
		return
	end
	if pr.isDraft == true then
		panel_set_notice("bad", "Draft PR cannot be merged")
		panel_publish()
		return
	end
	if string.upper(tostring(pr.mergeable or "")) == "CONFLICTING" then
		panel_set_notice("bad", "Pull request has merge conflicts")
		panel_publish()
		return
	end
	if not util.repo_ok(ctx.repo) or not worktree.meta_key_ok(ctx.path) then
		return
	end
	local base = tostring(pr.baseRefName or "")
	if base == "" then
		base = string.gsub(tostring(st.base or ""), "^origin/", "")
	end
	if base == "" then
		base = "main"
	end
	local base_label = panel_text(base, 60)
	local path = ctx.path
	local pr_url = if type(pr.url) == "string" and util.external_url_ok(pr.url) then pr.url else ""
	local pr_title = tostring(pr.title or "")
	branch_panel.busy = true
	branch_panel.busy_label = "Merging PR #" .. tostring(number) .. "…"
	panel_clear_notice()
	panel_publish()
	gh.merge_pr({ kind = "pr", repo = ctx.repo, number = number }, method, function(err: string?)
		if branch_panel.unloaded then
			return
		end
		branch_panel.busy = false
		branch_panel.busy_label = ""
		local same = panel_same_context(path)
		if err then
			if same then
				panel_set_notice("bad", tostring(err))
			end
		else
			local current_pr = branch_panel.pr
			if type(current_pr) == "table" and tonumber(current_pr.number) == number then
				local merged: any = {}
				for k, v in current_pr do
					merged[k] = v
				end
				merged.state = "MERGED"
				if type(merged.headRefName) ~= "string" or merged.headRefName == "" then
					merged.headRefName = tostring(st.branch or "")
				end
				branch_panel.pr = merged
				if branch_panel.pr_key ~= "" then
					branch_panel.pr_cache[branch_panel.pr_key] = { at = os.time(), pr = merged, err = nil }
				end
				panel_sync_meta(ctx, merged)
			else
				panel_sync_meta(ctx, {
					number = number,
					url = pr_url,
					title = pr_title,
					state = "MERGED",
					headRefName = tostring(st.branch or ""),
				})
			end
			if same then
				panel_set_notice("ok", "Merged PR #" .. tostring(number) .. " into " .. base_label .. " (" .. tostring(method) .. ")")
			end
			branch_panel.force_pr = true
		end
		panel_publish()
		tern.timer(0, function(cx2: any)
			if branch_panel.unloaded or not cx2 then
				return
			end
			if not err then
				git.fetch_base(path, base, function()
					if branch_panel.unloaded then
						return
					end
					tern.timer(0, function(cx3: any)
						if branch_panel.unloaded or not cx3 then
							return
						end
						panel_refresh(cx3, { force_pr = true })
						if type(settle_scan) == "function" then
							settle_scan(cx3, { retry = true, path = path })
						end
					end)
				end)
				return
			end
			panel_refresh(cx2, { force_pr = true })
		end)
	end)
end

local function panel_open_pr(cx: any): ()
	local pr = branch_panel.pr
	local target = util.external_url(type(pr) == "table" and pr.url or nil)
	if not target then
		pcall(function()
			cx:toast("error", "No GitHub PR URL to open.")
		end)
		return
	end
	cx:open(target)
end

-- Opens Tern's native Review changes view for the checkout the branch card
-- shows. review_changes acts on the focused pane's checkout, so if focus
-- sits on a block in another directory, focus a pane of that checkout first.
local function panel_open_review(cx: any): ()
	if not cx or type(branch_panel.context) ~= "table" then
		return
	end
	local ctx = branch_panel.context
	local want_cwd = worktree.canonical_path(ctx.cwd or "")
	local function on_checkout(pane: any): boolean
		return type(pane) == "table" and type(pane.cwd) == "string"
			and want_cwd ~= "" and worktree.canonical_path(pane.cwd) == want_cwd
	end
	local ok_focus, focused = pcall(function()
		local id = cx.session:focused()
		return cx.session:pane(id)
	end)
	if not (ok_focus and on_checkout(focused)) then
		local ok_panes, panes = pcall(function()
			return cx.session:panes()
		end)
		if ok_panes and type(panes) == "table" then
			local tab_id = if type(focused) == "table" then focused.tab else nil
			local pick: any = nil
			for _, pane in panes do
				if on_checkout(pane) and (tab_id == nil or pane.tab == tab_id)
					and (pane.kind == "terminal" or pane.kind == "agent") then
					pick = pane
					break
				end
			end
			if pick and cx.layout ~= nil and type(cx.layout.focus) == "function" then
				pcall(function()
					cx.layout:focus(pick.pane)
				end)
			end
		end
	end
	local ok, err = pcall(function()
		cx:command("review_changes")
	end)
	if not ok then
		pcall(function()
			cx:toast("error", "Could not open Tern's diff review", tostring(err))
		end)
	end
end

local function panel_action(id: string, cx: any): ()
	if branch_panel.unloaded or type(id) ~= "string" or id == "" or #id > 64 then
		return
	end
	if id == "collapse" then
		branch_panel.collapsed = not branch_panel.collapsed
		pcall(function()
			tern.kv.set("branchPanelCollapsed", branch_panel.collapsed == true)
		end)
		panel_publish()
		return
	end
	if id == "refresh" then
		if branch_panel.busy then
			return
		end
		panel_clear_notice()
		panel_publish()
		panel_refresh(cx, { force_pr = true })
		if type(settle_scan) == "function" then
			settle_scan(cx, { panes_changed = true })
		end
		return
	end
	if id == "review-diff" then
		panel_open_review(cx)
		return
	end
	if id == "open-folder" then
		local ctx = branch_panel.context
		if ctx and worktree.meta_key_ok(ctx.path) then
			cx:open(ctx.path)
		end
		return
	end
	if id == "open-pr" then
		panel_open_pr(cx)
		return
	end
	if id == "open-repo" then
		local ctx = branch_panel.context
		local repo = if ctx and type(ctx.repo) == "string" then ctx.repo else ""
		if util.repo_ok(repo) then
			local target = util.external_url("https://github.com/" .. repo)
			if target then
				cx:open(target)
			end
		else
			pcall(function()
				cx:toast("error", "No GitHub repository to open.")
			end)
		end
		return
	end
	if branch_panel.busy then
		return
	end
	if branch_panel.agent_active ~= "" then
		if id == "settle" or string.sub(id, 1, 6) == "merge:" or id == "primary" then
			return
		end
		if git.panel_steps_for_action(id) then
			return
		end
	end
	if id == "settle" then
		panel_run_settle(cx)
		return
	end
	if string.sub(id, 1, 6) == "merge:" then
		local method = string.sub(id, 7)
		if #method > 0 and #method <= 16 and git.panel_merge_method_ok(method) then
			panel_run_merge(method, cx)
		end
		return
	end
	local ctx = branch_panel.context
	local st = branch_panel.state
	if not ctx or type(st) ~= "table" or not st.isGit then
		return
	end
	if id == "primary" then
		local model = panel_build_model()
		local primary = if type(model) == "table" and type(model.primary) == "table" then model.primary else nil
		if not primary or primary.disabled == true then
			return
		end
		local kind = tostring(primary.kind or "")
		if kind == "flow" then
			panel_run_flow(primary.steps, ctx, st, cx)
		elseif kind == "open-pr" then
			panel_open_pr(cx)
		end
		return
	end
	local steps = git.panel_steps_for_action(id)
	if not steps then
		return
	end
	panel_run_flow(steps, ctx, st, cx)
end

local function panel_event(ev: any, cx: any): ()
	if branch_panel.unloaded or type(ev) ~= "table" then
		return
	end
	if tostring(ev.ev or "") ~= "action" or tostring(ev.key or "") ~= "panel" then
		return
	end
	panel_action(tostring(ev.value or ""), cx)
end

local function panel_available(): boolean
	return type(tern.ui) == "table"
		and type(tern.ui.mount) == "function"
		and type(tern.ui.update) == "function"
		and type(tern.process) == "table"
		and type(tern.process.run) == "function"
end

local function settled_model_row(rec: any): any
	local title = worktree.safe_text(rec.displayName or "", 80)
	if title == "" then
		title = worktree.safe_text(rec.repo or "Settled thread", 80)
	end
	local parts: { string } = {}
	if type(rec.repo) == "string" and rec.repo ~= "" then
		table.insert(parts, worktree.safe_text(rec.repo, 80))
	end
	if rec.prNumber then
		local state = string.lower(tostring(rec.prState or ""))
		table.insert(parts, "PR #" .. tostring(rec.prNumber) .. (if state ~= "" then " " .. state else ""))
	elseif rec.settledReason == "manual" then
		table.insert(parts, "settled")
	end
	if rec.worktreeDeleted == true then
		table.insert(parts, "worktree deleted")
	else
		local note = worktree.safe_text(rec.note or "", 120)
		table.insert(parts, if note ~= "" then note else "worktree kept")
	end
	return {
		title = title,
		meta = table.concat(parts, " · "),
		open = util.external_url_ok(rec.prUrl) == true,
	}
end

local function thread_canonical_cwd(raw: any): string
	return worktree.clean_cwd(raw)
end

local function thread_tab_cwd(tab: any, panes: { any }): string
	return worktree.thread_tab_cwd(tab, panes)
end

-- The tab's live pane titles (agent pane, terminal pane), matching the
-- strings shown in the pane headers.
local function thread_tab_pane_titles(panes: any, tab_id: number): (string, string)
	if type(panes) ~= "table" then
		return "", ""
	end
	local agent_title = ""
	local terminal_title = ""
	for _, pane in panes do
		if type(pane) == "table" and pane.tab == tab_id and type(pane.title) == "string" then
			local text = worktree.safe_text(pane.title, 80)
			if text ~= "" and pane.kind == "agent" and agent_title == "" then
				agent_title = text
			elseif text ~= "" and pane.kind == "terminal" and terminal_title == "" then
				terminal_title = text
			end
		end
	end
	return agent_title, terminal_title
end

local function worktree_titles_for_window(cx: any): { [string]: { title: string, rank: number } }
	local out: { [string]: { title: string, rank: number } } = {}
	local ok_tabs, tabs = pcall(function()
		return cx.session:tabs()
	end)
	if not ok_tabs or type(tabs) ~= "table" then
		return out
	end
	local ok_panes, panes = pcall(function()
		return cx.session:panes()
	end)
	if not ok_panes or type(panes) ~= "table" then
		panes = {}
	end
	local active = active_tab_id(cx)
	for _, tab in tabs do
		if type(tab) == "table" and type(tab.id) == "number" then
			local cwd = thread_tab_cwd(tab, panes)
			local path, meta = lookup_worktree(cwd)
			if path and type(meta) == "table" and meta.settledAt == nil then
				local agent_raw, terminal_raw = thread_tab_pane_titles(panes, tab.id)
				local title = ""
				if agent_raw ~= "" then
					local cleaned = worktree.clean_pane_title(agent_raw, 80)
					if cleaned ~= "" and string.find(cleaned, "[%w]") ~= nil
						and not worktree.is_generic_agent_title(cleaned) then
						title = cleaned
					end
				elseif terminal_raw ~= "" and meta.nameSource ~= "pr" then
					local cleaned = worktree.clean_pane_title(terminal_raw, 80)
					local paths = worktree.omp_session_paths(path, meta_aliases)
					table.insert(paths, cwd)
					if cleaned ~= "" and not worktree.is_generic_terminal_title(cleaned, paths) then
						title = cleaned
					end
				end
				if title ~= "" then
					local rank = if tab.id == active then 2 else 0
					local cur = out[path]
					if not cur or rank > cur.rank then
						out[path] = { title = title, rank = rank }
					end
				end
			end
		end
	end
	return out
end

local title_sync_busy: { [string]: boolean } = {}
local stray_repair_busy: { [string]: boolean } = {}
local title_sync_pending = false

-- A worktree folder moved by git but whose metadata stayed at the old path
-- (or whose old-path symlink is missing) leaves the tab checkout path dead:
-- the Git Tasks card disappears and later renames never run. Recover the
-- moved path from git's admin gitdir entry, restore the alias symlink and
-- relocate metadata so the normal title sync can continue.
local function repair_stray_worktree(path: string, meta: any): boolean
	local key = worktree.canonical_path(path)
	if key == "" or not worktree.meta_key_ok(key) then
		return false
	end
	if stray_repair_busy[key] then
		return true
	end
	if type(meta) ~= "table" or type(meta.repoRoot) ~= "string" then
		return false
	end
	local repo_root = worktree.canonical_path(meta.repoRoot)
	if repo_root == "" then
		return false
	end
	local admin_dir = repo_root .. "/.git/worktrees"
	local ok_names, names = pcall(tern.fs.list, admin_dir)
	if not ok_names or type(names) ~= "table" then
		return false
	end
	local aliases = worktree.read_alias_map()
	local base = util.basename(key)
	local target: string? = nil
	for _, name in names do
		if type(name) == "string" and name ~= "" then
			local legacy = repo_root .. "/.worktrees/" .. name
			local resolved = worktree.resolve_alias_path(legacy, aliases)
			if name == base or legacy == key or resolved == key then
				local gfile = admin_dir .. "/" .. name .. "/gitdir"
				local ok_read, raw = pcall(tern.fs.read, gfile, 4096)
				if ok_read and type(raw) == "string" then
					local gitdir = util.trim(raw)
					local cand = string.match(gitdir, "^(.*)/%.git$")
					if cand and cand ~= "" then
						cand = worktree.canonical_path(cand)
						local prefix = repo_root .. "/.worktrees/"
						if cand ~= key and worktree.meta_key_ok(cand)
							and string.sub(cand, 1, #prefix) == prefix then
							local exists = false
							pcall(function()
								exists = tern.fs.exists(cand)
							end)
							if exists then
								target = cand
								break
							end
						end
					end
				end
			end
		end
	end
	local dest = target
	if not dest then
		return false
	end
	stray_repair_busy[key] = true
	local function done(ok: boolean)
		stray_repair_busy[key] = nil
		if not ok then
			return
		end
		load_meta_cache()
		tern.timer(0, function(live_cx: WindowCx?)
			if live_cx and not unloaded then
				if type(schedule_worktree_title_sync) == "function" then
					schedule_worktree_title_sync()
				end
				if type(thread_refresh) == "function" then
					thread_refresh(live_cx)
				end
				if type(panel_refresh) == "function" then
					panel_refresh(live_cx, { force_pr = false })
				end
			end
		end)
	end
	local function finish_meta(link_err: string?)
		if link_err then
			done(false)
			return
		end
		local moved = worktree.relocate_meta(key, dest, function(m: any)
			m.autoFolder = true
			return m
		end)
		if moved then
			done(true)
			return
		end
		local map = worktree.read_meta_map()
		if type(map[dest]) == "table" then
			local map_aliases = worktree.read_alias_map()
			map_aliases[dest] = nil
			map_aliases[key] = dest
			worktree.write_alias_map(map_aliases)
			done(true)
			return
		end
		done(false)
	end
	pcall(tern.fs.remove, key)
	git.make_symlink(util.basename(dest), key, finish_meta)
	return true
end

local function sync_worktree_folder(path: string, meta: any, title: string): ()
	if title_sync_busy[path] then
		return
	end
	local repo_root = if type(meta.repoRoot) == "string" then meta.repoRoot else ""
	if repo_root == "" then
		return
	end
	local path_exists = false
	pcall(function()
		path_exists = tern.fs.exists(path)
	end)
	if not path_exists then
		if repair_stray_worktree(path, meta) then
			return
		end
		return
	end
	local current_name = util.basename(path)
	local slug = worktree.folder_slug(title, 40)
	if slug == "" or slug == current_name then
		return
	end
	local allowed = worktree.folder_rename_allowed(meta, { oldName = current_name, newName = slug, fileExists = false })
	if not allowed then
		return
	end
	title_sync_busy[path] = true
	local function done()
		title_sync_busy[path] = nil
	end
	git.branch_and_upstream(path, function(_branch: string, upstream: string?, err: string?)
		if unloaded or err then
			done()
			return
		end
		if (upstream or "") ~= "" then
			-- Pushed worktrees keep a stable folder from here on.
			local updated = worktree.update_meta(path, nil, function(m: any)
				m.autoFolder = false
				return m
			end)
			if updated then
				meta_cache[path] = updated
			end
			done()
			return
		end
		local fresh = worktree.get_meta(path)
		local ok_now = worktree.folder_rename_allowed(fresh or meta, {
			oldName = current_name,
			newName = slug,
			upstream = upstream or "",
			fileExists = false,
		})
		if not ok_now then
			done()
			return
		end
		local dir = repo_root .. "/.worktrees"
		local names: { [string]: boolean } = {}
		local listed = pcall(function()
			for _, entry in tern.fs.list(dir) do
				if type(entry) == "string" then
					names[entry] = true
				end
			end
		end)
		if not listed then
			done()
			return
		end
		local new_name = slug
		local n = 2
		while names[new_name] and new_name ~= current_name and n < 100 do
			new_name = slug .. "-" .. tostring(n)
			n += 1
		end
		if new_name == current_name or names[new_name] then
			done()
			return
		end
		local new_path = dir .. "/" .. new_name
		local old_path = path
		git.move_worktree(repo_root, old_path, new_path, function(move_err: string?)
			if unloaded or move_err then
				done()
				return
			end
			git.make_symlink(new_name, old_path, function(link_err: string?)
				if link_err then
					git.move_worktree(repo_root, new_path, old_path, function(_err: string?)
						done()
					end)
					return
				end
				local moved, _rel_err = worktree.relocate_meta(old_path, new_path, function(m: any)
					m.autoFolder = true
					return m
				end)
				if not moved then
					pcall(function()
						tern.fs.remove(old_path)
					end)
					git.move_worktree(repo_root, new_path, old_path, function(rb_err: string?)
						if rb_err then
							-- Keep the moved folder reachable so stray recovery can
							-- restore metadata from git's admin gitdir later.
							git.make_symlink(new_name, old_path, function(_link_err: string?)
								done()
								load_meta_cache()
								tern.timer(0, function(live_cx: WindowCx?)
									if live_cx and not unloaded and type(schedule_worktree_title_sync) == "function" then
										schedule_worktree_title_sync()
									end
								end)
							end)
							return
						end
						done()
					end)
					return
				end
				done()
				load_meta_cache()
				if thread_dirty_cache[old_path] ~= nil then
					thread_dirty_cache[new_path] = thread_dirty_cache[old_path]
					thread_dirty_cache[old_path] = nil
				end
				if type(branch_panel.context) == "table" and branch_panel.context.path == old_path then
					branch_panel.context.path = new_path
					branch_panel.context.meta = moved
				end
				thread_panel.model_sig = ""
				tern.timer(0, function(live_cx: WindowCx?)
					if live_cx and not unloaded then
						if type(thread_refresh) == "function" then
							thread_refresh(live_cx)
						end
						if type(panel_refresh) == "function" then
							panel_refresh(live_cx, { force_pr = false })
						end
						if type(schedule_worktree_title_sync) == "function" then
							schedule_worktree_title_sync()
						end
					end
				end)
			end)
		end)
	end)
end

local function sync_worktree_titles(cx: any): ()
	if unloaded or cx == nil then
		return
	end
	with_meta_batch(function()
		ensure_meta_cache()
		local desired = worktree_titles_for_window(cx)
		local updates: { [string]: any } = {}
		local folder_jobs: { any } = {}
		local changed = false
		for path, want in desired do
			local meta = meta_cache[path]
			if type(meta) == "table" and meta.nameSource ~= "manual" then
				local title = want.title
				local can_name = meta.nameSource ~= "pr"
				local next_meta = meta
				if meta.threadTitle ~= title or (can_name and meta.displayName ~= title) then
					local copy = table.clone(meta)
					copy.threadTitle = title
					if copy.nameSource ~= "manual" and copy.nameSource ~= "pr" then
						copy.displayName = title
						copy.nameSource = "auto"
					end
					local norm = worktree.normalize_meta(copy)
					if norm then
						updates[path] = norm
						next_meta = norm
						changed = true
					end
				end
				if next_meta.nameSource == "auto" then
					table.insert(folder_jobs, { path = path, meta = next_meta, title = title })
				end
			end
		end
		if changed then
			local map = table.clone(meta_all)
			for path, meta in updates do
				if type(map[path]) == "table" then
					map[path] = meta
				end
			end
			worktree.write_meta_map(map)
			for path, meta in updates do
				meta_cache[path] = meta
				meta_all[path] = meta
				local entry = meta_entry_by_path[path]
				if entry then
					entry.meta = meta
				end
			end
		end
		for _, job in folder_jobs do
			sync_worktree_folder(job.path, job.meta, job.title)
		end
		if changed then
			refresh_window_titles(cx)
		end
	end)
end

schedule_worktree_title_sync = function(): ()
	if title_sync_pending or unloaded then
		return
	end
	title_sync_pending = true
	tern.timer(0, function(cx: WindowCx?)
		title_sync_pending = false
		if cx and not unloaded then
			sync_worktree_titles(cx)
		end
	end)
end

-- Resolves a project for tabs whose checkout has no worktree metadata (for
-- example an agent opened in the repository's main checkout). Cached per cwd
-- and refreshed asynchronously once git identifies the repo.
local function thread_resolve_project(cwd: string): { repo: string, root: string }?
	if cwd == "" or cwd == "/" then
		return nil
	end
	local cached = thread_project_cache[cwd]
	local now = os.time()
	if cached then
		if cached.repo ~= "" then
			return cached
		end
		if now - cached.at < THREAD_PROJECT_MISS_TTL_S then
			return nil
		end
	end
	if thread_project_inflight[cwd] then
		return nil
	end
	thread_project_inflight[cwd] = true
		git.toplevel(cwd, function(root: string?, err: string?)
			if err or not root then
				thread_project_inflight[cwd] = nil
				local had = thread_project_cache[cwd] ~= nil
				thread_project_cache[cwd] = { repo = "", root = "", at = os.time() }
				-- Let the sidebar see the confirmed non-git state so it can
				-- offer Move to repo on that thread.
				if not had and type(schedule_thread_refresh) == "function" then
					schedule_thread_refresh()
				end
				return
			end
		local key = worktree.canonical_path(root)
		git.detect_repo(key, function(repo: string?)
			thread_project_inflight[cwd] = nil
			local r = if type(repo) == "string" and repo ~= "" then worktree.safe_text(repo, 200) else ""
			if r == "" and key ~= "" then
				r = worktree.safe_text(util.basename(key), 200)
			end
			thread_project_cache[cwd] = { repo = r, root = key, at = os.time() }
			if r ~= "" and type(schedule_thread_refresh) == "function" then
				schedule_thread_refresh()
			end
		end)
	end)
	return nil
end

local function thread_match_project(cwd: string, entries_sorted: { any }): (string?, any?, string, string)
	if cwd == "" then
		return nil, nil, "", ""
	end
	local path, meta = lookup_worktree(cwd)
	if meta then
		local key = tostring(meta.repo or "")
		if key == "" then
			key = "path:" .. tostring(path or cwd)
		end
		local repo_root = if type(meta.repoRoot) == "string" and worktree.meta_key_ok(meta.repoRoot)
			then meta.repoRoot
			else ""
		return path, meta, key, repo_root
	end
	for _, entry in entries_sorted do
		local repo_root = tostring(entry.meta.repoRoot or "")
		if repo_root ~= "" and (cwd == repo_root or string.sub(cwd, 1, #repo_root + 1) == repo_root .. "/") then
			local key = tostring(entry.meta.repo or "")
			if key == "" then
				key = "path:" .. repo_root
			end
			-- The cwd is in the repository but not in a registered worktree
			-- (for example the main checkout): use the repo for grouping only,
			-- never adopt a worktree's metadata (its settled state, PR or name
			-- belong to that worktree's thread alone).
			return nil, worktree.repo_group_meta(entry.meta), key,
				if worktree.meta_key_ok(repo_root) then worktree.canonical_path(repo_root) else ""
		end
	end
	local resolved = thread_resolve_project(cwd)
	if resolved and resolved.repo ~= "" then
		local repo_root = if worktree.meta_key_ok(resolved.root) then resolved.root else ""
		return nil, { repo = resolved.repo }, resolved.repo, repo_root
	end
	return nil, nil, "", ""
end

local function thread_group_label(key: string, meta: any): string
	if key == "~none" then
		return "No project"
	end
	if type(meta) == "table" and type(meta.repo) == "string" and meta.repo ~= "" then
		return worktree.safe_text(meta.repo, 80)
	end
	if string.sub(key, 1, 5) == "path:" then
		return worktree.safe_text(util.basename(string.sub(key, 6)), 80)
	end
	return worktree.safe_text(key, 80)
end

-- A worktree is either active or settled, never both. Reconcile stale metadata
-- left by older settlement: a live terminal/agent tab makes the thread active
-- again (unsettle it), while a settled worktree with only a leftover Git Tasks
-- block closes that orphan block so it cannot take over the whole tab.
local thread_reconcile_busy = false

local function reconcile_threads(cx: any): ()
	if thread_reconcile_busy or branch_panel.unloaded or not cx then
		return
	end
	thread_reconcile_busy = true
	local ok = pcall(function()
		ensure_meta_cache()
		local ok_panes, panes = pcall(function()
			return cx.session:panes()
		end)
		if not ok_panes or type(panes) ~= "table" then
			return
		end
		local changed = false
		local close_panes: { number } = {}
		local wt_entries = meta_entries
		local wt_paths: { [string]: boolean } = {}
		for _, entry in wt_entries do
			if entry.path ~= "" then
				wt_paths[entry.path] = true
			end
		end
		local pane_rows: { any } = {}
		for _, pane in panes do
			if type(pane) == "table" and type(pane.pane) == "number" then
				local cwd = worktree.resolve_alias_path(thread_canonical_cwd(pane.cwd), meta_aliases)
				table.insert(pane_rows, { pane = pane, cwd = cwd })
			end
		end
		for _, entry in wt_entries do
			local path = entry.path
			local meta = entry.meta
			if type(meta) == "table" and meta.settledAt ~= nil then
				local target = path
				local has_agent = false
				local has_terminal = false
				local closable: { number } = {}
				for _, row in pane_rows do
					local pane = row.pane
					local cwd = row.cwd
					if cwd ~= "" and target ~= ""
						and (cwd == target or string.sub(cwd, 1, #target + 1) == target .. "/")
						and worktree.cwd_in_checkout(cwd, target, wt_paths) then
						if pane.kind == "agent" then
							if pane_is_dead(pane) then
								table.insert(closable, pane.pane)
							else
								has_agent = true
							end
						elseif pane.kind == "terminal" then
							if pane_is_dead(pane) then
								table.insert(closable, pane.pane)
							else
								has_terminal = true
							end
						elseif pane.kind == "plugin" then
							table.insert(closable, pane.pane)
						elseif pane_is_dead(pane) then
							table.insert(closable, pane.pane)
						end
					end
				end
				if has_agent then
					local updated = worktree.update_meta(path, nil, function(m: any): any
						m.settledAt = nil
						m.settledReason = nil
						local n = tonumber(m.prNumber)
						local st = worktree.parse_pr_state(m.prState)
						if n and n > 0 and st then
							m.settleDismissedKey = worktree.dismiss_key(n, st)
						end
						return m
					end)
					if type(updated) == "table" then
						worktree.remove_settled(path)
						worktree.clear_cleanup_request(path)
						settle_runtime.tried[path] = "0::" .. tostring(updated.prState or "")
						settle_runtime.active_blocked[path] = nil
						changed = true
					end
				elseif not has_terminal then
					for _, id in closable do
						table.insert(close_panes, id)
					end
				end
			end
		end
		if #close_panes > 0 and cx.layout ~= nil and type(cx.layout.close) == "function" then
			for _, id in close_panes do
				pcall(function()
					cx.layout:close(id)
				end)
			end
			changed = true
		end
		if changed then
			load_meta_cache()
			thread_panel.model_sig = ""
		end
	end)
	thread_reconcile_busy = false
	if not ok then
		return
	end
end

local function persist_thread_groups(): ()
	local out: { [string]: boolean } = {}
	for key, value in thread_panel.collapsedGroups do
		if type(key) == "string" and #key <= 200 and value == true then
			out[key] = true
		end
	end
	pcall(function()
		tern.kv.set("threadSidebarCollapsedGroups", out)
	end)
end

local function build_thread_model(cx: any): any
	ensure_meta_cache()
	local tabs: { any } = {}
	local panes: { any } = {}
	local ok_tabs, raw_tabs = pcall(function()
		return cx.session:tabs()
	end)
	if ok_tabs and type(raw_tabs) == "table" then
		tabs = raw_tabs
	end
	local ok_panes, raw_panes = pcall(function()
		return cx.session:panes()
	end)
	if ok_panes and type(raw_panes) == "table" then
		panes = raw_panes
	end
	local agent_states_by_tab = thread_agent_states(cx)
	local active_tab = active_tab_id(cx)
	local entries_sorted = meta_entries_by_len
	local groups: { [string]: any } = {}
	local group_list: { any } = {}
	local seen_threads: { [string]: any } = {}
	for _, tab in tabs do
		if type(tab) == "table" and type(tab.id) == "number" then
			local cwd = thread_tab_cwd(tab, panes)
			local entry_path, meta, key, group_root = thread_match_project(cwd, entries_sorted)
			local agent_pane_title = ""
			local terminal_pane_title = ""
			local has_agent_pane = false
			local has_terminal_pane = false
			local is_start_tab = false
			if type(panes) == "table" then
				for _, pane in panes do
					if type(pane) == "table" and pane.tab == tab.id then
						if pane.kind == "agent" then
							has_agent_pane = true
						elseif pane.kind == "terminal" then
							has_terminal_pane = true
						elseif pane.kind == "plugin" then
							if pane_is_start(pane) then
								is_start_tab = true
							end
						end
						if type(pane.title) == "string" then
							local pane_title_text = worktree.safe_text(pane.title, 80)
							if pane_title_text ~= "" and pane.kind == "agent" and agent_pane_title == "" then
								agent_pane_title = pane_title_text
							elseif pane_title_text ~= "" and pane.kind == "terminal" and terminal_pane_title == "" then
								terminal_pane_title = pane_title_text
							end
						end
					end
				end
			end
			-- Hide settled worktrees from Active unless the user opened a plain
			-- terminal tab inside that checkout (keep it reachable without
			-- unsettling the archived PR thread or treating it as an agent thread).
			local settled_meta = type(meta) == "table" and meta.settledAt ~= nil
			local hidden_settled = settled_meta and not (has_terminal_pane and not has_agent_pane)
			if not hidden_settled then
			local agent_state = tostring(agent_states_by_tab[tab.id] or "")
			local tab_busy = tab.busy == true or agent_state == "working" or agent_state == "waiting_input"
			-- Non-git conversations (cwd confirmed not in any repo) with an
			-- agent can be moved into a fresh worktree of a chosen repo.
			local can_move = false
			if key == "" and cwd ~= "" and cwd ~= "/" and type(meta) ~= "table"
				and (entry_path == nil or entry_path == "") and agent_state ~= "" then
				local project_cache = thread_project_cache[cwd]
				if type(project_cache) == "table" and project_cache.repo == "" then
					can_move = true
				end
			end
			-- Grouping is based only on the tab's own checkout. The focused
			-- branch-panel context is deliberately not used here: clicking a
			-- tab must not reclassify that tab into another project group.
			if key == "" then
				key = "~none"
			end
			local tab_name = if type(tab.name) == "string" then worktree.safe_text(tab.name, 80) else ""
			local meta_name = if type(meta) == "table" and type(meta.displayName) == "string"
				then worktree.safe_text(meta.displayName, 80)
				else ""
			-- A generic "New worktree (repo)" placeholder pinned earlier as
			-- a tab name must not outrank the live agent pane title either.
			if tab_name ~= "" and tab_name == meta_name and worktree.is_placeholder_name(meta) then
				tab_name = ""
			end
			-- Prefer a real (non-generic) agent pane title to match its header.
			-- Without one (e.g. a terminal-only tab whose title is the shell's
			-- folder/symlink basename such as "d74c0bc7"), prefer the tab name
			-- and worktree metadata over the raw terminal title.
			local _, hook_meta = lookup_worktree(cwd)
			local hook_name = live_meta_name(hook_meta)
			local clean_agent_title = if agent_pane_title ~= "" and not worktree.is_generic_agent_title(agent_pane_title)
				then agent_pane_title
				else ""
			local title = clean_agent_title
			if title == "" then
				title = tab_name
			end
			if title == "" then
				title = hook_name
			end
			if title == "" then
				title = meta_name
			end
			if title == "" then
				title = agent_pane_title
			end
			if title == "" then
				title = terminal_pane_title
			end
			if title == "" then
				title = worktree.safe_text(tab.title or "", 80)
			end
			if title == "" then
				title = "Thread"
			end
			local parts: { string } = {}
			if tab.id == active_tab and branch_panel.state and type(branch_panel.state.branch) == "string"
				and branch_panel.state.branch ~= "" then
				table.insert(parts, worktree.safe_text(branch_panel.state.branch, 60))
			end
			if #parts == 0 and entry_path ~= nil and entry_path ~= "" then
				local base = worktree.safe_text(util.basename(entry_path), 40)
				if base ~= "" and base ~= title then
					table.insert(parts, base)
				end
			end
			if #parts == 0 and cwd ~= "" then
				local base = worktree.safe_text(util.basename(cwd), 40)
				if base ~= "" then
					table.insert(parts, base)
				end
			end
			if agent_state == "working" or tab.busy == true then
				table.insert(parts, "working")
			elseif agent_state == "waiting_input" then
				table.insert(parts, "waiting")
			elseif not has_agent_pane and has_terminal_pane and not is_start_tab then
				table.insert(parts, "terminal")
			end
			if #parts == 0 and type(tab.program) == "string" and tab.program ~= "" then
				table.insert(parts, worktree.safe_text(util.basename(tab.program), 40))
			end
			local group = groups[key]
			if not group then
				group = {
					key = key,
					label = thread_group_label(key, meta),
					rows = {},
					active = false,
					repo_root = if key ~= "~none" then group_root else "",
				}
				groups[key] = group
				table.insert(group_list, group)
			elseif group.repo_root == "" and key ~= "~none" and group_root ~= "" then
				group.repo_root = group_root
			end
			local is_active = tab.id == active_tab
			if is_active then
				group.active = true
			end
			local settle_path = if type(entry_path) == "string" and worktree.meta_key_ok(entry_path) then entry_path else ""
			local dirty_path = settle_path
			if dirty_path == "" and type(meta) == "table" and cwd ~= "" and worktree.meta_key_ok(cwd) then
				dirty_path = cwd
			end
			local dirty = false
			if dirty_path ~= "" then
				local cached = thread_dirty_cache[dirty_path]
				if cached then
					dirty = cached.dirty == true
				end
				thread_request_dirty(dirty_path)
			end
			local row = {
				tab = tab.id,
				pane = tab.pane,
				path = settle_path,
				cwd = cwd,
				project = group.label,
				groupKey = key,
				branch = if tab.id == active_tab and branch_panel.state and type(branch_panel.state.branch) == "string"
					then worktree.safe_text(branch_panel.state.branch, 200)
					else "",
				prNumber = if type(meta) == "table" then meta.prNumber else nil,
				prState = if type(meta) == "table" then meta.prState else nil,
				prUrl = if type(meta) == "table" then meta.prUrl else nil,
				title = title,
				meta = table.concat(parts, " · "),
				active = is_active,
				busy = tab_busy,
				agentState = agent_state,
				hasAgent = has_agent_pane,
				canMove = can_move,
				dirty = dirty,
				startTab = is_start_tab,
			}
			-- Never collapse two live tabs (e.g. an agent thread and a terminal
			-- tab opened in the same worktree): only deduplicate orphan
			-- plugin-only tabs against a real tab sharing the worktree.
			local has_live_pane = has_agent_pane or has_terminal_pane
			local dedupe_key = if type(entry_path) == "string" and entry_path ~= "" then entry_path else ""
			local prev = if dedupe_key ~= "" then seen_threads[dedupe_key] else nil
			if prev and not has_live_pane then
				-- Skip orphan plugin-only duplicate.
			elseif prev and not prev.has_live_pane then
				prev.group.rows[prev.index] = row
				prev.group.active = prev.group.active or is_active
				prev.has_live_pane = true
			else
				local index = #group.rows + 1
				table.insert(group.rows, row)
				if dedupe_key ~= "" and (not prev or not prev.has_live_pane) then
					seen_threads[dedupe_key] = { group = group, index = index, has_live_pane = has_live_pane }
				end
			end
			end
		end
	end
	-- Group order must not depend on the focused or active tab, otherwise
	-- clicking between tabs reorders the sidebar.
	table.sort(group_list, function(a, b)
		local a_none = a.key == "~none"
		local b_none = b.key == "~none"
		if a_none ~= b_none then
			return not a_none
		end
		if a.label ~= b.label then
			return a.label < b.label
		end
		return tostring(a.key) < tostring(b.key)
	end)
	local items: { any } = {}
	local shown_threads = 0
	local total_threads = 0
	local active_total = 0
	for _, group in group_list do
		active_total += #group.rows
	end
	for _, group in group_list do
		local collapsed = thread_panel.collapsedGroups[group.key] == true
		if #items < THREAD_MAX_ITEMS then
			local can_drop = group.key ~= "~none" and type(group.repo_root) == "string" and group.repo_root ~= ""
			table.insert(items, {
				kind = "group",
				key = group.key,
				title = group.label,
				repoRoot = if can_drop then group.repo_root else "",
				canDrop = can_drop,
				tail = tostring(#group.rows),
				active = group.active,
				collapsed = collapsed,
			})
		end
		if not collapsed then
			for _, row in group.rows do
				total_threads += 1
				if #items < THREAD_MAX_ITEMS then
					shown_threads += 1
					table.insert(items, {
						kind = "thread",
						tab = row.tab,
						pane = row.pane,
						path = row.path,
						cwd = row.cwd,
						project = row.project,
						groupKey = row.groupKey,
						branch = row.branch,
						prNumber = row.prNumber,
						prState = row.prState,
						prUrl = row.prUrl,
						hasAgent = row.hasAgent == true,
						title = row.title,
						meta = row.meta,
						active = row.active,
						busy = row.busy,
						agentState = row.agentState,
						canMove = row.canMove == true,
						dirty = row.dirty == true,
						startTab = row.startTab == true,
					})
				end
			end
		end
	end
	thread_panel.items = items
	local entries = {}
	for _, rec in worktree.read_settled_entries() do
		local repo_ok = type(rec.repo) == "string" and rec.repo ~= "No project" and util.repo_ok(rec.repo)
		local meta = cached_meta_lookup(rec.path)
		if repo_ok and (type(meta) ~= "table" or meta.settledAt ~= nil) then
			table.insert(entries, rec)
		end
	end
	thread_panel.records = entries
	local records: { any } = {}
	local shown = 0
	for i, rec in entries do
		if i <= THREAD_MAX_SETTLED then
			shown += 1
			table.insert(records, settled_model_row(rec))
		end
	end
	-- The sidebar region is zoomed by the UI font size over 13; pointer
	-- event x/y are unzoomed viewport px relative to the root corner, so
	-- the bundle divides by this zoom to place elements inside the region.
	local ui_font_size = 13
	if cx and cx.settings then
		local ok_u, ufs = pcall(function() return cx.settings:get("ui_font_size") end)
		local ok_f, tfs = pcall(function() return cx.settings:get("font_size") end)
		ui_font_size = (if ok_u then tonumber(ufs) else nil) or (if ok_f then tonumber(tfs) else nil) or 13
	end
	return {
		items = items,
		itemsMore = math.max(0, total_threads - shown_threads),
		activeCount = active_total,
		regionZoom = ui_font_size / 13,
		settled = {
			collapsed = thread_panel.collapsedSettled == true,
			count = #entries,
			records = records,
			more = math.max(0, #entries - shown),
		},
	}
end

local function thread_refresh_now(cx: any): ()
	reconcile_threads(cx)
	local model = build_thread_model(cx)
	local ok, sig = pcall(tern.json.encode, model)
	local key = if ok and type(sig) == "string" then sig else ""
	if key ~= "" and key == thread_panel.model_sig then
		return
	end
	thread_panel.model_sig = key
	tern.ui.update(THREAD_MOUNT_ID, model)
end

thread_refresh = function(cx: any): ()
	if thread_panel.unloaded or not thread_panel.mounted or not cx then
		return
	end
	with_meta_batch(function()
		thread_refresh_now(cx)
	end)
end

-- After a manual settle: focus the first active thread in the sidebar list;
-- when no thread remains, show the start page in its own tab.
focus_after_settle = function(cx: any): ()
	if not cx or unloaded then
		return
	end
	if type(thread_refresh) == "function" and thread_panel.mounted and not thread_panel.unloaded then
		thread_refresh(cx)
	end
	local ok_panes, panes = pcall(function()
		return cx.session:panes()
	end)
	if not ok_panes or type(panes) ~= "table" then
		return
	end
	local pane_by_tab: { [number]: number } = {}
	for _, pane in panes do
		if type(pane) == "table" and type(pane.pane) == "number" and type(pane.tab) == "number" then
			if pane.kind == "terminal" or pane.kind == "agent" then
				if pane_by_tab[pane.tab] == nil then
					pane_by_tab[pane.tab] = pane.pane
				end
			end
		end
	end
	local target: number? = nil
	for _, item in thread_panel.items do
		if type(item) == "table" and item.kind == "thread" then
			local tab = tonumber(item.tab)
			if tab ~= nil and pane_by_tab[tab] ~= nil then
				target = pane_by_tab[tab]
				break
			end
		end
	end
	if target == nil then
		-- A collapsed group still has threads; never show the start page while
		-- any terminal/agent pane remains.
		for _, pane in panes do
			if type(pane) == "table" and type(pane.pane) == "number"
				and (pane.kind == "terminal" or pane.kind == "agent") then
				target = pane.pane
				break
			end
		end
	end
	if target ~= nil then
		pcall(function()
			cx.layout:focus(target)
		end)
		return
	end
	open_start_tab(cx)
end

local function thread_resolve_item(index_s: any, tab_s: any): any
	local index = tonumber(index_s)
	if not index or index < 1 or index ~= math.floor(index) then
		return nil
	end
	local expected = tonumber(tab_s)
	local item = thread_panel.items[index]
	if type(item) == "table" and item.kind == "thread"
		and (expected == nil or tonumber(item.tab) == expected) then
		return item
	end
	if expected ~= nil then
		for _, candidate in thread_panel.items do
			if type(candidate) == "table" and candidate.kind == "thread"
				and tonumber(candidate.tab) == expected then
				return candidate
			end
		end
	end
	return nil
end

local function thread_action_item(value: string, prefix: string): any
	if string.sub(value, 1, #prefix) ~= prefix then
		return nil
	end
	local index_s, tab_s = string.match(string.sub(value, #prefix + 1), "^(%d+):?(%d*)$")
	if not index_s then
		return nil
	end
	return thread_resolve_item(index_s, tab_s)
end

thread_close_tab = function(cx: any, item: any): ()
	if not cx then
		return
	end
	local pane = tonumber(item.pane)
	local tab_id = tonumber(item.tab)
	local closing_start = type(item) == "table"
		and (item.startTab == true or tostring(item.title or "") == "Git Tasks · start")
	local focused_ok = false
	if pane and cx.layout ~= nil and type(cx.layout.focus) == "function" then
		focused_ok = pcall(function()
			cx.layout:focus(pane)
		end)
	end
	local closed = false
	if focused_ok and tab_id ~= nil and active_tab_id(cx) == tab_id
		and cx.command ~= nil and type(cx.command) == "function" then
		closed = pcall(function()
			cx:command("close_tab")
		end)
	end
	if not closed and tab_id ~= nil and cx.layout ~= nil and type(cx.layout.close) == "function" then
		local ok_panes, panes = pcall(function()
			return cx.session:panes()
		end)
		if ok_panes and type(panes) == "table" then
			local targets: { number } = {}
			for _, candidate in panes do
				if type(candidate) == "table" and candidate.tab == tab_id
					and type(candidate.pane) == "number" then
					table.insert(targets, candidate.pane)
				end
			end
			for _, id in targets do
				pcall(function()
					cx.layout:close(id)
				end)
			end
			closed = #targets > 0
		end
	end
	if closed and closing_start and tab_id ~= nil then
		tern.timer(0, function(next_cx: any?)
			if next_cx and not unloaded then
				local target = find_start_pane(next_cx, tab_id)
				if target ~= nil then
					pcall(function()
						next_cx.layout:focus(target)
					end)
				end
			end
		end)
	end
	if type(schedule_thread_refresh) == "function" then
		schedule_thread_refresh()
	end
end

local function thread_unsettle(cx: any, index: number, on_opened: ((any, number, number?) -> ())?): ()
	if not cx then
		return
	end
	local rec = thread_panel.records[index]
	if type(rec) ~= "table" then
		return
	end
	local path = tostring(rec.path or "")
	if not worktree.meta_key_ok(path) then
		thread_toast(cx, "error", "Cannot unsettle thread")
		return
	end
	local exists = false
	pcall(function()
		exists = tern.fs.exists(path)
	end)
	if not exists then
		thread_toast(cx, "error", "Checkout no longer exists", path)
		return
	end
	local meta = worktree.get_meta(path)
	if type(meta) == "table" then
		local updated = worktree.update_meta(path, nil, function(m: any): any
			m.settledAt = nil
			m.settledReason = nil
			-- A manually unsettled PR must not auto-settle again on reload or
			-- poll; only a reopened PR clears this dismissal.
			local n = tonumber(m.prNumber)
			local st = worktree.parse_pr_state(m.prState)
			if n and n > 0 and st then
				m.settleDismissedKey = worktree.dismiss_key(n, st)
			end
			return m
		end)
		if type(updated) == "table" then
			settle_runtime.tried[path] = "0::" .. tostring(updated.prState or "")
			settle_runtime.active_blocked[path] = nil
		end
	end
	worktree.remove_settled(path)
	worktree.clear_cleanup_request(path)
	load_meta_cache()
	-- The restored thread identity: a settled record keeps the title the tab
	-- had. Only a tab with this same title belongs to the settled thread;
	-- other threads sharing the same checkout (e.g. two tabs opened in the
	-- main repo) must not be mistaken for it.
	local restored = worktree.safe_text(
		if type(meta) == "table" and meta.displayName ~= "" then meta.displayName else rec.displayName or "",
		80
	)
	-- A placeholder name carries no identity (tabs are no longer pinned to
	-- it), so such a thread matches its checkout by path alone.
	local restored_placeholder = type(meta) == "table" and worktree.is_placeholder_name(meta)

	local focused: number? = nil
	local orphan_panes: { number } = {}
	local ok_tabs, tabs = pcall(function()
		return cx.session:tabs()
	end)
	local ok_panes, panes = pcall(function()
		return cx.session:panes()
	end)
	if ok_tabs and type(tabs) == "table" and ok_panes and type(panes) == "table" then
		for _, tab in tabs do
			local tab_matches = false
			local tab_cwd = if type(tab) == "table"
				then worktree.resolve_alias_path(worktree.canonical_path(thread_tab_cwd(tab, panes)), meta_aliases)
				else ""
			if type(tab) == "table" and type(tab.id) == "number" and (restored ~= "" or restored_placeholder)
				and tab_cwd == path then
				local tab_name = if type(tab.name) == "string" then worktree.safe_text(tab.name, 80) else ""
				local tab_title = if type(tab.title) == "string" then worktree.safe_text(tab.title, 80) else ""
				tab_matches = restored_placeholder or tab_name == restored or (tab_name == "" and tab_title == restored)
			end
			if tab_matches then
				local has_thread_pane = false
				local tab_thread_pane: number? = nil
				local tab_panes: { number } = {}
				for _, pane in panes do
					if type(pane) == "table" and pane.tab == tab.id then
						if type(pane.pane) == "number" then
							table.insert(tab_panes, pane.pane)
						end
						if pane.kind == "terminal" or pane.kind == "agent" then
							has_thread_pane = true
							if tab_thread_pane == nil then
								tab_thread_pane = tonumber(pane.pane)
							end
						end
					end
				end
				if has_thread_pane and not focused then
					focused = tab_thread_pane or tonumber(tab.pane) or tab_panes[1]
				elseif not has_thread_pane then
					-- Older settlement left a Git Tasks-only tab behind; close it
					-- instead of focusing it as if it were the thread.
					for _, id in tab_panes do
						table.insert(orphan_panes, id)
					end
				end
			end
		end
	end
	local reopened = false
	if focused and cx.layout ~= nil and type(cx.layout.focus) == "function" then
		reopened = pcall(function()
			cx.layout:focus(focused)
		end)
	end
	local function close_orphans(use_cx: any): ()
		if use_cx and use_cx.layout ~= nil and type(use_cx.layout.close) == "function" then
			for _, id in orphan_panes do
				pcall(function()
					use_cx.layout:close(id)
				end)
			end
		end
	end
	local function finish_unsettled(use_cx: any, opened_pane: number?, opened_tab: number?): ()
		close_orphans(use_cx)
		if type(sync_after_open) == "function" then
			pcall(sync_after_open, use_cx)
		end
		thread_panel.model_sig = ""
		thread_refresh(use_cx)
		thread_toast(use_cx, "success", "Thread unsettled", path)
		if type(panel_publish) == "function" then
			panel_publish()
		end
		tern.timer(0, function(cx2: any)
			if cx2 and not branch_panel.unloaded then
				panel_refresh(cx2, { force_pr = false })
			end
		end)
		if on_opened ~= nil and opened_pane ~= nil then
			pcall(on_opened, use_cx, opened_pane, opened_tab)
		end
	end
	local function open_unsettled_tab(use_cx: any, open_command: string?): ()
		local created: number? = nil
		local new_err: any = nil
		if use_cx.layout ~= nil and type(use_cx.layout.new_tab) == "function" then
			if open_command then
				local ok_new, result, err = pcall(function()
					return use_cx.layout:new_tab({ cwd = path, command = open_command })
				end)
				if ok_new and type(result) == "number" then
					created = result
				else
					new_err = err or result
				end
			end
			if not created then
				local ok_shell, result, err = pcall(function()
					return use_cx.layout:new_tab({ cwd = path })
				end)
				if ok_shell and type(result) == "number" then
					created = result
				else
					new_err = new_err or err or result
				end
			end
		end
		if created == nil then
			thread_toast(use_cx, "error", "Could not reopen thread", tostring(new_err or "unknown error"))
			close_orphans(use_cx)
			thread_panel.model_sig = ""
			thread_refresh(use_cx)
			if type(panel_publish) == "function" then
				panel_publish()
			end
			return
		end
		-- new_tab returns the new pane; name_tab takes the tab id.
		local created_tab = pane_tab_id(use_cx, created)
		if created_tab and restored ~= "" and not restored_placeholder
			and use_cx.layout ~= nil and type(use_cx.layout.name_tab) == "function" then
			local named = pcall(function()
				use_cx.layout:name_tab(created_tab, restored)
			end)
			if named then
				auto_tab_names[created_tab] = restored
			end
		end
		finish_unsettled(use_cx, created, created_tab)
	end
	if reopened then
		local focused_tab = if focused then pane_tab_id(cx, focused) else nil
		finish_unsettled(cx, focused, focused_tab)
	else
		local command = configured_agent_command(cx)
		local resume_title = if type(meta) == "table" and type(meta.threadTitle) == "string" and meta.threadTitle ~= ""
			then meta.threadTitle else restored
		omp_resume_command(command, path, restored, resume_title, function(resumed_command: string?, fresh_cx: any, sync: boolean?)
			local use_cx = if sync then cx else fresh_cx
			if use_cx == nil then
				return
			end
			open_unsettled_tab(use_cx, resumed_command)
		end)
	end
end

-- Open the PR in Tern's own GitHub/git pane, after the thread tab is the
-- focused tab, so the pane lands inside the reopened thread's tab instead of
-- the tab that was active before the click.
local function open_pr_pane(cx: any, owner_pane: number, url: any, on_done: ((any) -> ())?): ()
	local target = util.external_url(url)
	if not target or not cx or type(cx.open) ~= "function" then
		if on_done then
			on_done(cx)
		end
		return
	end
	local owner_tab: number? = nil
	local before: { [number]: boolean } = {}
	pcall(function()
		local owner = cx.session:pane(owner_pane)
		if type(owner) == "table" then
			owner_tab = tonumber(owner.tab)
		end
		local panes = cx.session:panes()
		if type(panes) == "table" then
			for _, p in panes do
				if type(p) == "table" and type(p.pane) == "number" then
					before[p.pane] = true
				end
			end
		end
	end)
	local ok = pcall(function()
		cx:open(target)
	end)
	if not ok then
		if on_done then
			on_done(cx)
		end
		return
	end
	local tries = 0
	local function place(use_cx: any)
		local new_pane: number? = nil
		local new_tab: number? = nil
		pcall(function()
			local panes = use_cx.session:panes()
			if type(panes) == "table" then
				for _, p in panes do
					if type(p) == "table" and type(p.pane) == "number" and not before[p.pane] then
						if p.tab == owner_tab or new_pane == nil then
							new_pane = p.pane
							new_tab = tonumber(p.tab)
						end
					end
				end
			end
			if new_pane ~= nil then
				if new_tab ~= nil and owner_tab ~= nil and new_tab ~= owner_tab
					and use_cx.layout ~= nil and type(use_cx.layout.move_to_tab) == "function" then
					use_cx.layout:move_to_tab(new_pane, owner_tab, { focus = false })
				end
				if use_cx.layout ~= nil and type(use_cx.layout.move) == "function" then
					use_cx.layout:move(new_pane, owner_pane, "down", { focus = false })
				end
			end
		end)
		if new_pane == nil and tries < 10 then
			tries += 1
			tern.timer(60, function(next_cx: any?)
				if next_cx then
					place(next_cx)
				end
			end)
			return
		end
		if on_done then
			on_done(use_cx)
		end
	end
	place(cx)
end

local function thread_open_settled(cx: any, index: number): ()
	if unloaded or not cx then
		return
	end
	local rec = thread_panel.records[index]
	if type(rec) ~= "table" then
		return
	end
	local pr_url = util.external_url(rec.prUrl)
	local path = tostring(rec.path or "")
	local exists = false
	if worktree.meta_key_ok(path) then
		pcall(function()
			exists = tern.fs.exists(path)
		end)
	end
	if not exists then
		if pr_url and type(cx.layout) == "table" and type(cx.layout.new_tab) == "function" then
			local created = nil
			local ok = pcall(function()
				created = cx.layout:new_tab({})
			end)
			if ok and type(created) == "number" then
				open_pr_pane(cx, created, pr_url)
			end
		end
		thread_toast(cx, "warning", "Thread checkout is gone", "The PR was opened in a new tab")
		return
	end
	thread_unsettle(cx, index, function(use_cx: any, opened_pane: number, tab_id: number?)
		local id = tonumber(tab_id) or pane_tab_id(use_cx, opened_pane)
		local function pin_tasks(live_cx: any)
			if id ~= nil then
				ensure_tab_has_tasks(live_cx, id, 0, opened_pane)
			end
		end
		if id ~= nil then
			dismissed_tabs[id] = nil
		end
		if pr_url == nil then
			pin_tasks(use_cx)
			return
		end
		-- One pane at a time: the PR opens alone beside the thread, moves
		-- below it, and only then does Git Tasks split the thread pane right.
		-- No two blocks ever compete for the same right slot.
		open_pr_pane(use_cx, opened_pane, pr_url, function(live_cx: any)
			pin_tasks(live_cx)
		end)
	end)
end

local function thread_item_agent_state(cx: any, item: any): string
	if type(item) ~= "table" then
		return ""
	end
	local tab_id = tonumber(item.tab)
	local waiting = false
	if cx and tab_id ~= nil then
		local ok_get, agents_cx = pcall(function()
			return cx.agents
		end)
		if ok_get and agents_cx ~= nil then
			local ok, agents = pcall(function()
				return agents_cx:list()
			end)
			if ok and type(agents) == "table" then
				local pane_tabs: { [any]: any } = {}
				local ok_p, panes = pcall(function()
					return cx.session:panes()
				end)
				if ok_p and type(panes) == "table" then
					for _, pane in panes do
						if type(pane) == "table" and pane.pane ~= nil and pane.tab ~= nil then
							pane_tabs[pane.pane] = pane.tab
						end
					end
				end
				for _, agent in agents do
					if type(agent) == "table"
						and (agent.state == "working" or agent.state == "waiting_input") then
						local agent_tab = pane_tabs[agent.pane]
						if agent_tab ~= nil and agent_tab == tab_id then
							if agent.state == "working" then
								return "working"
							end
							waiting = true
						end
					end
				end
			end
		end
	end
	if item.busy == true then
		return "working"
	end
	if waiting then
		return "waiting_input"
	end
	return ""
end

local function thread_agent_blocks(cx: any, item: any, verb: string): boolean
	local state = thread_item_agent_state(cx, item)
	if state == "" then
		return false
	end
	local title = if state == "waiting_input" then "Agent is waiting for input" else "Agent is working"
	thread_toast(cx, "warning", title, "Wait for the agent to finish before " .. verb)
	return true
end

local function thread_tab_exists(cx: any, tab_id: number): any?
	if not cx or type(tab_id) ~= "number" then
		return nil
	end
	local ok, tabs = pcall(function()
		return cx.session:tabs()
	end)
	if not ok or type(tabs) ~= "table" then
		return nil
	end
	for _, tab in tabs do
		if type(tab) == "table" and tab.id == tab_id then
			return tab
		end
	end
	return nil
end

local function thread_tab_agent(cx: any, tab_id: number): any?
	if not cx or type(tab_id) ~= "number" then
		return nil
	end
	local ok_get, agents_cx = pcall(function()
		return cx.agents
	end)
	if not ok_get or agents_cx == nil then
		return nil
	end
	local ok, agents = pcall(function()
		return agents_cx:list()
	end)
	if not ok or type(agents) ~= "table" then
		return nil
	end
	local pane_tabs: { [any]: any } = {}
	local ok_p, panes = pcall(function()
		return cx.session:panes()
	end)
	if ok_p and type(panes) == "table" then
		for _, pane in panes do
			if type(pane) == "table" and pane.pane ~= nil and pane.tab ~= nil then
				pane_tabs[pane.pane] = pane.tab
			end
		end
	end
	local rank: { [string]: number } = { working = 4, waiting_input = 3, idle = 2, exited = 1 }
	local best: any = nil
	local best_rank = -1
	for _, agent in agents do
		if type(agent) == "table" and pane_tabs[agent.pane] == tab_id then
			local state = tostring(agent.state or "")
			local r = rank[state] or 0
			if best == nil or r > best_rank then
				best = agent
				best_rank = r
			end
		end
	end
	return best
end

local function thread_clone_roots(): { string }
	local roots = util.parse_root_array(tern.kv.get("cloneRoots"))
	if roots and #roots > 0 then
		return roots
	end
	return table.clone(util.DEFAULT_CLONE_ROOTS)
end

-- A non-git omp chat can continue in the new worktree by resuming its
-- session file with the new directory passed explicitly. Other agents have
-- no session handle in Tern and start a fresh conversation there.
local function thread_move_resume_command(command: string?, session_file: any, new_path: string): string?
	if type(command) ~= "string" or command == "" then
		return nil
	end
	local base = agent_command_base(command)
	if base ~= "omp" and base ~= "omp-sandboxed" and string.sub(base, 1, 4) ~= "omp-" then
		return nil
	end
	if type(session_file) ~= "string" or session_file == "" or string.find(session_file, "[%c]") then
		return nil
	end
	if string.sub(session_file, 1, 1) ~= "/" then
		return nil
	end
	-- omp reports a session path before the file is written (a fresh chat
	-- with no turns has none); resuming a missing path exits with code 1.
	local session_exists = false
	pcall(function()
		session_exists = tern.fs.exists(session_file)
	end)
	if not session_exists then
		return nil
	end
	local resumed = command .. " --resume=" .. shell_quote_arg(session_file)
	if new_path ~= "" and not string.find(new_path, "[%c]") then
		resumed ..= " --cwd=" .. shell_quote_arg(new_path)
	end
	return resumed
end

local function thread_move_cleanup(tab_id: number, gen: number): ()
	if thread_move_inflight[tab_id] == gen then
		thread_move_inflight[tab_id] = nil
	end
end

local function thread_move_do(cx: any, item: any, tab_id: number, choice: any): ()
	if unloaded or not cx then
		return
	end
	if thread_move_inflight[tab_id] ~= nil then
		return
	end
	local tab = thread_tab_exists(cx, tab_id)
	if type(tab) ~= "table" then
		thread_toast(cx, "error", "Thread is no longer open")
		return
	end
	local agent = thread_tab_agent(cx, tab_id)
	if (type(agent) == "table" and (agent.state == "working" or agent.state == "waiting_input"))
		or tab.busy == true then
		thread_toast(cx, "warning", "Agent is working", "Wait for the agent to finish before moving the thread")
		return
	end
	local cwd = panel_clean_cwd(item.cwd)
	if not cwd then
		thread_toast(cx, "error", "Thread has no working folder")
		return
	end
	local repo_root = tostring(choice.root or "")
	if repo_root == "" or string.find(repo_root, "[%c]") then
		thread_toast(cx, "error", "Invalid repository")
		return
	end
	local repo_label = if type(choice.repo) == "string" and choice.repo ~= ""
		then worktree.safe_text(choice.repo, 200)
		else worktree.safe_text(util.basename(repo_root), 200)
	local title = worktree.safe_text(item.title or "", 80)
	if title == "" or title == "Thread" then
		title = worktree.initial_display_name("", repo_label)
	end
	local base_command = if type(agent) == "table"
		then clean_command(if type(agent.command) == "string" then agent.command else nil)
		else nil
	if not base_command then
		-- Moving a plain terminal thread opens a fresh OMP chat there;
		-- fall back to Tern's default agent command when none is set.
		base_command = configured_agent_command(cx) or "omp"
	end
	local session_file = if type(agent) == "table" and type(agent.omp_session_file) == "string"
		then agent.omp_session_file
		else nil
	local old_pane = tonumber(tab.pane)
	thread_move_gen += 1
	local gen = thread_move_gen
	thread_move_inflight[tab_id] = gen
	local function guard(): boolean
		return not unloaded and thread_move_gen == gen
	end
	local function finish_err(msg: string)
		if not guard() then
			return
		end
		thread_move_cleanup(tab_id, gen)
		thread_toast(cx, "error", "Could not move thread", msg)
	end
	local function proceed(root: string, base: string?)
		if not guard() then
			return
		end
		local seed = table.concat({ root, tostring(tab_id), cwd, title, tostring(tern.now()), tostring(gen) }, "|")
		local short_id = string.sub(tostring(tern.sha256(seed)), 1, 8)
		local preferred = worktree.provisional_branch(title, short_id)
		local fallback = "wt/" .. short_id
		worktree.choose_unique_branch(root, preferred, fallback, guard, function(branch: string?, branch_err: string?)
			if not guard() then
				return
			end
			if branch_err or not branch then
				finish_err(branch_err or "Could not pick a branch name")
				return
			end
			git.create_isolated_worktree(root, { short_id = short_id, branch = branch, base_ref = base, guard = guard }, function(new_path: string?, err: string?)
				if not guard() then
					return
				end
				if err or not new_path then
					finish_err(err or "Could not create worktree")
					return
				end
				local key = worktree.canonical_path(new_path)
				if key == "" or not worktree.meta_key_ok(key) then
					finish_err("Invalid worktree path")
					return
				end
				local meta = worktree.new_meta({
					repo = repo_label,
					repoRoot = worktree.canonical_path(root),
					displayName = title,
					nameSource = "auto",
					provisionalBranch = true,
					threadTitle = title,
					createdAt = os.time(),
				})
				if meta then
					local map = worktree.read_meta_map()
					map[key] = meta
					worktree.write_meta_map(map)
				end
				load_meta_cache()
				tern.timer(0, function(live_cx: any)
					if unloaded or not live_cx or thread_move_gen ~= gen then
						thread_move_cleanup(tab_id, gen)
						return
					end
					local resumed_command = thread_move_resume_command(base_command, session_file, key)
					local launch_command = resumed_command or base_command
					local created: any = nil
					if launch_command then
						local launch = { cwd = key, command = launch_command }
						local ok_open, result = pcall(function()
							return live_cx.layout:new_tab(launch)
						end)
						if ok_open and result ~= nil then
							created = result
						end
					end
					if created == nil then
						local ok_plain, result = pcall(function()
							return live_cx.layout:new_tab({ cwd = key })
						end)
						if ok_plain and result ~= nil then
							created = result
						end
					end
					if created == nil then
						thread_move_cleanup(tab_id, gen)
						thread_panel.model_sig = ""
						thread_refresh(live_cx)
						thread_toast(live_cx, "error", "Worktree created, but the thread could not be reopened", key)
						return
					end
					local created_tab: number? = pane_tab_id(live_cx, created)
					if created_tab and title ~= "" and live_cx.layout ~= nil and type(live_cx.layout.name_tab) == "function" then
						local named = pcall(function()
							live_cx.layout:name_tab(created_tab, title)
						end)
						if named then
							auto_tab_names[created_tab] = title
						end
					end
					local closed_old = false
					local old_tab_now = thread_tab_exists(live_cx, tab_id)
					if type(old_tab_now) == "table" then
						local state_now = thread_item_agent_state(live_cx, { tab = tab_id })
						if old_tab_now.busy ~= true and state_now ~= "working" and state_now ~= "waiting_input" then
							thread_close_tab(live_cx, {
								tab = tab_id,
								pane = tonumber(old_tab_now.pane) or old_pane,
							})
							closed_old = true
						end
					end
					if closed_old and live_cx.layout ~= nil and type(live_cx.layout.focus) == "function" then
						pcall(function()
							live_cx.layout:focus(created)
						end)
					end
					thread_move_cleanup(tab_id, gen)
					sync_after_open(live_cx)
					refresh_window_titles(live_cx)
					if created_tab and type(ensure_git_tasks_in_tab) == "function" then
						pcall(ensure_git_tasks_in_tab, live_cx, created_tab)
					end
					thread_panel.model_sig = ""
					thread_refresh(live_cx)
					if type(panel_publish) == "function" then
						pcall(panel_publish)
					end
					tern.timer(0, function(cx2: any)
						if cx2 and not unloaded then
							panel_refresh(cx2, { force_pr = false })
						end
					end)
					local note = if resumed_command ~= nil
						then nil
						elseif launch_command ~= nil then "Started a fresh chat there"
						else "Opened a shell there"
					thread_toast(live_cx, "success", "Moved thread to " .. repo_label, note or key)
					if not closed_old then
						thread_toast(live_cx, "warning", "Old tab kept", "The old thread was still busy or could not be closed")
					end
				end)
			end)
		end)
	end
	-- A group can come from a linked worktree checkout; resolve the owning
	-- repository so `.worktrees/<id>` and metadata always point at the main
	-- clone root.
	git.common_root(repo_root, function(main_root: string?, root_err: string?)
		if not guard() then
			return
		end
		local root = worktree.canonical_path(main_root or "")
		if root == "" or not worktree.meta_key_ok(root) then
			finish_err(root_err or "Invalid repository")
			return
		end
		git.detect_base_ref(root, function(base: string?)
			if not guard() then
				return
			end
			proceed(root, base)
		end)
	end)
end

local function thread_move_prompt(cx: any, item: any): ()
	if unloaded or not cx or type(item) ~= "table" then
		return
	end
	if item.canMove ~= true then
		return
	end
	if thread_agent_blocks(cx, item, "moving the thread") then
		return
	end
	local tab_id = tonumber(item.tab)
	if not tab_id then
		return
	end
	if thread_move_inflight[tab_id] ~= nil then
		return
	end
	local agent = thread_tab_agent(cx, tab_id)
	if type(agent) ~= "table" then
		thread_toast(cx, "error", "No agent conversation in this thread")
		return
	end
	git.scan_clones(thread_clone_roots(), function(clones: any, scan_err: string?)
		if unloaded then
			return
		end
		local choices: { any } = {}
		local seen: { [string]: boolean } = {}
		if type(clones) == "table" then
			for _, clone in clones do
				if type(clone) == "table" and type(clone.path) == "string" then
					local root = clone.path
					if root ~= "" and not string.find(root, "[%c]") and not seen[root] then
						seen[root] = true
						local repo = if type(clone.repo) == "string" and clone.repo ~= "" then clone.repo else util.basename(root)
						table.insert(choices, {
							label = worktree.safe_text(repo, 200),
							detail = worktree.safe_text(root, 500),
							repo = repo,
							root = root,
						})
					end
				end
			end
		end
		table.sort(choices, function(a: any, b: any): boolean
			return tostring(a.label) < tostring(b.label)
		end)
		tern.timer(0, function(live_cx: any)
			if unloaded or not live_cx then
				return
			end
			if #choices == 0 then
				thread_toast(live_cx, "error", "No local repositories to move to", scan_err or "Clone a repository in a clone folder first")
				return
			end
			local pick_ok = pcall(function()
				live_cx:pick({
					placeholder = "Move thread to repository",
					icon = "folder",
					action = "move thread",
					items = choices,
				}):next(function(choice: any, _err: any, pick_cx: any)
					if unloaded or type(choice) ~= "table" then
						return
					end
					local use_cx = if pick_cx ~= nil then pick_cx else live_cx
					thread_move_do(use_cx, item, tab_id, choice)
				end)
			end)
			if not pick_ok then
				thread_toast(live_cx, "error", "Could not open the repository picker")
			end
		end)
	end)
end

local function thread_event(ev: any, cx: any): ()
	if thread_panel.unloaded or type(ev) ~= "table" then
		return
	end
	if tostring(ev.ev or "") ~= "action" or tostring(ev.key or "") ~= "panel" then
		return
	end
	local value = tostring(ev.value or "")
	local unsettle_prefix = "unsettle:"
	if string.sub(value, 1, #unsettle_prefix) == unsettle_prefix then
		local index = tonumber(string.sub(value, #unsettle_prefix + 1))
		if index and index >= 1 and index == math.floor(index) then
			thread_unsettle(cx, index)
		end
		return
	end
	local close_item = thread_action_item(value, "closeTab:")
	if close_item then
		if not thread_agent_blocks(cx, close_item, "closing the tab") then
			thread_close_tab(cx, close_item)
		end
		return
	end
	local move_item = thread_action_item(value, "moveThread:")
	if move_item then
		thread_move_prompt(cx, move_item)
		return
	end
	local drop_prefix = "moveThreadTo:"
	if string.sub(value, 1, #drop_prefix) == drop_prefix then
		local index_s, tab_s, target_key = string.match(string.sub(value, #drop_prefix + 1), "^(%d+):(%d*):(.+)$")
		if not index_s or not target_key or target_key == "" then
			return
		end
		local source_item = thread_resolve_item(index_s, tab_s)
		if type(source_item) ~= "table" or source_item.kind ~= "thread" then
			return
		end
		local target_item = nil
		for _, candidate in thread_panel.items do
			if type(candidate) == "table" and candidate.kind == "group"
				and tostring(candidate.key or "") == target_key then
				target_item = candidate
				break
			end
		end
		if type(target_item) ~= "table" or target_item.canDrop ~= true then
			return
		end
		local target_root = tostring(target_item.repoRoot or "")
		local source_key = tostring(source_item.groupKey or "")
		if target_root == "" or target_key == "~none" then
			return
		end
		-- A thread already in a worktree of this repo has nowhere new to go;
		-- a main-checkout (or non-git) thread may still be moved into a fresh
		-- worktree under the same repo.
		if target_key == source_key and tostring(source_item.path or "") ~= "" then
			return
		end
		if thread_agent_blocks(cx, source_item, "moving the thread") then
			return
		end
		local tab_id = tonumber(source_item.tab)
		if not tab_id then
			return
		end
		local repo_label = if string.sub(target_key, 1, 5) == "path:"
			then tostring(target_item.title or "")
			else target_key
		thread_move_do(cx, source_item, tab_id, { repo = repo_label, root = target_root })
		return
	end
		local settle_item = thread_action_item(value, "settleThread:")
		if settle_item then
			if settle_item.hasAgent ~= true then
				return
			end
			if thread_agent_blocks(cx, settle_item, "settling the thread") then
				return
			end
		local path = tostring(settle_item.path or "")
		local meta = nil
		if path ~= "" and worktree.meta_key_ok(path) then
			meta = worktree.get_meta(path)
		end
		if type(meta) == "table" then
			thread_run_settle(cx, path)
		else
			-- No worktree to clean up: record the settled thread and dismiss its tab.
			thread_settle_plain(cx, settle_item)
		end
		return
	end
	if value == "openStart" then
		open_start_tab(cx)
		return
	end
	if value == "toggleSettled" then
		thread_panel.collapsedSettled = not thread_panel.collapsedSettled
		thread_panel.model_sig = ""
		if cx then
			thread_refresh(cx)
		end
		return
	end
	local item_prefix = "item:"
	if string.sub(value, 1, #item_prefix) == item_prefix then
		local index = tonumber(string.sub(value, #item_prefix + 1))
		local item = if index and index >= 1 and index == math.floor(index) then thread_panel.items[index] else nil
		if type(item) ~= "table" then
			return
		end
		if item.kind == "group" then
			local key = tostring(item.key or "")
			if key == "" then
				return
			end
			if thread_panel.collapsedGroups[key] == true then
				thread_panel.collapsedGroups[key] = nil
			else
				thread_panel.collapsedGroups[key] = true
			end
			persist_thread_groups()
			thread_panel.model_sig = ""
			if cx then
				thread_refresh(cx)
			end
		elseif item.kind == "thread" then
			local pane = tonumber(item.pane)
			if pane and cx and cx.layout ~= nil and type(cx.layout.focus) == "function" then
				pcall(function()
					cx.layout:focus(pane)
				end)
				if type(schedule_thread_refresh) == "function" then
					schedule_thread_refresh()
				end
			end
		end
		return
	end
	local prefix = "openSettled:"
	if string.sub(value, 1, #prefix) == prefix then
		local index = tonumber(string.sub(value, #prefix + 1))
		if index and index >= 1 and index == math.floor(index) then
			thread_open_settled(cx, index)
		end
	end
end

if type(tern.override) == "function" then
	tern.override("new_tab", function(cx: any)
		if open_start_tab(cx) then
			return true
		end
		return nil
	end)
	tern.override("close_tab", function(cx: any)
		local focused: number? = nil
		pcall(function()
			local id = cx.session:focused()
			if type(id) == "number" then
				focused = id
			end
		end)
		if focused == nil then
			return nil
		end
		local is_start = false
		local closed_tab: number? = nil
		pcall(function()
			local panes = cx.session:panes()
			if type(panes) == "table" then
				for _, pane in panes do
					if type(pane) == "table" and pane.pane == focused then
						is_start = pane_is_start(pane)
						closed_tab = tonumber(pane.tab)
						break
					end
				end
			end
		end)
		if not is_start then
			return nil
		end
		cx:command("close_tab")
		if closed_tab ~= nil then
			tern.timer(0, function(next_cx: any?)
				if next_cx and not unloaded then
					local target = find_start_pane(next_cx, closed_tab)
					if target ~= nil then
						pcall(function()
							next_cx.layout:focus(target)
						end)
					end
				end
			end)
		end
		return true
	end)
end

if panel_available() then
	local ok_collapsed, saved_collapsed = pcall(function()
		return tern.kv.get("branchPanelCollapsed")
	end)
	branch_panel.collapsed = ok_collapsed and saved_collapsed == true
	thread_panel.collapsedSettled = true
	local ok_groups, saved_groups = pcall(function()
		return tern.kv.get("threadSidebarCollapsedGroups")
	end)
	if ok_groups and type(saved_groups) == "table" then
		for key, value in saved_groups do
			if type(key) == "string" and #key <= 200 and value == true then
				thread_panel.collapsedGroups[key] = true
			end
		end
	end
	thread_panel.mounted = true
	tern.ui.mount(THREAD_MOUNT_ID, {
		ui = THREAD_UI_ENTRY,
		slot = "sidebar.panel",
		model = {
			items = {},
			itemsMore = 0,
			activeCount = 0,
			settled = {
				collapsed = thread_panel.collapsedSettled == true,
				count = 0,
				records = {},
				more = 0,
			},
		},
		event = function(ev: any, cx: any)
			thread_event(ev, cx)
		end,
		closed = function(reason: string, _err: string?, _cx: any)
			if reason == "failed" or reason == "detached" then
				thread_panel.mounted = false
			end
		end,
	})
	branch_panel.mounted = true
	tern.ui.mount(PANEL_MOUNT_ID, {
		ui = PANEL_UI_ENTRY,
		slot = "sidebar.panel",
		model = { active = false, collapsed = branch_panel.collapsed },
		event = function(ev: any, cx: any)
			panel_event(ev, cx)
		end,
		closed = function(reason: string, _err: string?, _cx: any)
			if reason == "failed" or reason == "detached" then
				branch_panel.mounted = false
			end
		end,
	})
	tern.timer(0, function(cx: any)
		if branch_panel.unloaded then
			return
		end
		if cx then
			thread_refresh(cx)
			panel_refresh(cx, { force_pr = false })
			if type(schedule_worktree_title_sync) == "function" then
				schedule_worktree_title_sync()
			end
		else
			tern.timer(100, function(cx2: any)
				if not branch_panel.unloaded and cx2 then
					thread_refresh(cx2)
					panel_refresh(cx2, { force_pr = false })
					if type(schedule_worktree_title_sync) == "function" then
						schedule_worktree_title_sync()
					end
				end
			end)
		end
	end)
	local agent_finished_refresh_pending = false
	schedule_agent_finished_refresh = function(): ()
		if agent_finished_refresh_pending or unloaded then
			return
		end
		agent_finished_refresh_pending = true
		tern.timer(0, function(live_cx: any)
			agent_finished_refresh_pending = false
			if not live_cx or unloaded then
				return
			end
			with_meta_batch(function()
				refresh_window_titles(live_cx)
				panel_refresh(live_cx, { force_pr = false })
				thread_refresh(live_cx)
				if type(schedule_worktree_title_sync) == "function" then
					schedule_worktree_title_sync()
				end
				if type(settle_scan) == "function" then
					settle_scan(live_cx, { panes_changed = true })
				end
			end)
		end)
	end
	tern.on("focus", function(_ev: any, cx: any)
		with_meta_batch(function()
			panel_refresh(cx, { force_pr = false })
			thread_refresh(cx)
			if type(schedule_worktree_title_sync) == "function" then
				schedule_worktree_title_sync()
			end
			if type(settle_scan) == "function" then
				settle_scan(cx, { panes_changed = true })
			end
		end)
	end)
	tern.on("cwd", function(_ev: any, cx: any)
		with_meta_batch(function()
			panel_refresh(cx, { force_pr = false })
			thread_refresh(cx)
			if type(schedule_worktree_title_sync) == "function" then
				schedule_worktree_title_sync()
			end
		end)
	end)
	tern.on("pane_created", function(_ev: any, cx: any)
		with_meta_batch(function()
			panel_refresh(cx, { force_pr = false })
			thread_refresh(cx)
			if type(schedule_worktree_title_sync) == "function" then
				schedule_worktree_title_sync()
			end
		end)
	end)
	tern.on("pane_closed", function(_ev: any, cx: any)
		with_meta_batch(function()
			panel_refresh(cx, { force_pr = false })
			thread_refresh(cx)
			if type(settle_scan) == "function" then
				settle_scan(cx, { panes_changed = true })
			end
		end)
	end)
	tern.on("tab_created", function(_ev: any, cx: any)
		with_meta_batch(function()
			panel_refresh(cx, { force_pr = false })
			thread_refresh(cx)
			if type(schedule_worktree_title_sync) == "function" then
				schedule_worktree_title_sync()
			end
		end)
	end)
	tern.on("tab_closed", function(_ev: any, cx: any)
		with_meta_batch(function()
			panel_refresh(cx, { force_pr = false })
			thread_refresh(cx)
		end)
	end)
	tern.on("title", function(_ev: any, cx: any)
		with_meta_batch(function()
			thread_refresh(cx)
			if type(schedule_worktree_title_sync) == "function" then
				schedule_worktree_title_sync()
			end
		end)
	end)
	tern.on("agent_state", function(_ev: any, cx: any)
		with_meta_batch(function()
			panel_refresh(cx, { force_pr = false })
			thread_refresh(cx)
		end)
	end)
	tern.on("window_start", function(cx: any)
		with_meta_batch(function()
			panel_refresh(cx, { force_pr = false })
			thread_refresh(cx)
			if type(schedule_worktree_title_sync) == "function" then
				schedule_worktree_title_sync()
			end
			if type(settle_scan) == "function" then
				settle_scan(cx, { panes_changed = true })
			end
		end)
	end)
	tern.on("unload", function(_cx: any)
		branch_panel.unloaded = true
		thread_panel.unloaded = true
		if branch_panel.poll_timer then
			branch_panel.poll_timer:cancel()
			branch_panel.poll_timer = nil
		end
		if branch_panel.notice_timer then
			branch_panel.notice_timer:cancel()
			branch_panel.notice_timer = nil
		end
	end)
end
