--!strict
-- git-tasks, window half: opens or focuses the Tasks block, and claims the
-- plugin's `tern-git-tasks://open?path=...` links to start an agent (or a
-- shell fallback) in a new worktree tab.

local url = require("./lib/url")
local util = require("./lib/util")
local worktree = require("./lib/worktree")

local KIND = "git-tasks.tasks"
local PREFIX = "tern-git-tasks://"

local meta_cache: { [string]: any } = {}
local auto_tab_names: { [number]: string } = {}
local last_meta_sig = ""
local meta_loaded = false
local meta_timer: any = nil
local unloaded = false

local function load_meta_cache(): boolean
	local ok, raw = pcall(function()
		return tern.kv.get("worktreeMeta")
	end)
	if not ok or type(raw) ~= "table" then
		raw = {}
	end
	local cache: { [string]: any } = {}
	local parts: { string } = {}
	for k, v in raw do
		if type(k) == "string" and type(v) == "table" then
			local key = worktree.canonical_path(k)
			if worktree.meta_key_ok(k) and key == k then
				local norm = worktree.normalize_meta(v)
				if norm and norm.displayName ~= "" then
					cache[key] = norm
					table.insert(parts, key .. "=" .. norm.displayName .. ":" .. tostring(norm.prNumber or ":nil") .. ":" .. tostring(norm.prState or ":nil"))
				end
			end
		end
	end
	table.sort(parts)
	local sig = table.concat(parts, "|")
	local changed = not meta_loaded or sig ~= last_meta_sig
	meta_cache = cache
	last_meta_sig = sig
	meta_loaded = true
	return changed
end

local function lookup_worktree(cwd: any): (string?, any?)
	local raw = tostring(cwd or "")
	if raw == "" or raw == "/" then
		return nil, nil
	end
	local current = worktree.canonical_path(raw)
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

local function sync_open_tabs(cx: WindowCx)
	local ok, tabs = pcall(function()
		return cx.session:tabs()
	end)
	if ok and type(tabs) == "table" then
		for _, tab in tabs do
			local _, meta = lookup_worktree(tab.cwd)
			if meta then
				local name = worktree.safe_text(meta.displayName, 80)
				if name ~= "" then
					local tab_name = if type(tab.name) == "string" then tab.name else ""
					local auto = auto_tab_names[tab.id]
					if tab_name == "" or tab_name == auto or tab_name == name then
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
	end
	pcall(tern.chrome.refresh)
end

local function refresh_window_titles(cx: WindowCx?)
	load_meta_cache()
	if cx then
		sync_open_tabs(cx)
	else
		pcall(tern.chrome.refresh)
	end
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
		if load_meta_cache() and cx then
			sync_open_tabs(cx)
		end
		schedule_meta_poll()
	end)
end

load_meta_cache()

tern.chrome.tab_title(function(tab: TabInfo): string?
	local _, meta = lookup_worktree(tab.cwd)
	if not meta then
		return nil
	end
	local name = worktree.safe_text(meta.displayName, 80)
	if name == "" then
		return nil
	end
	local tab_name = if type(tab.name) == "string" then tab.name else ""
	local auto = auto_tab_names[tab.id]
	if tab_name ~= "" and auto ~= tab_name and tab_name ~= name then
		return nil
	end
	return name
end)

tern.on("window_start", function(cx: WindowCx)
	refresh_window_titles(cx)
	schedule_meta_poll()
end)

tern.on("agent_finished", function(_ev: any, cx: WindowCx)
	refresh_window_titles(cx)
end)

tern.on("tab_created", function(_ev: any, cx: WindowCx)
	refresh_window_titles(cx)
end)

tern.on("cwd", function(_ev: any, cx: WindowCx)
	if load_meta_cache() then
		sync_open_tabs(cx)
	end
end)

tern.on("tab_closed", function(ev: any)
	auto_tab_names[ev.tab] = nil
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
	if type(raw) ~= "string" then
		return nil
	end
	local command = string.match(raw, "^%s*(.-)%s*$") or ""
	if string.find(command, "[%z\1-\31\127]") then
		return nil
	end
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

local function open_tasks(cx: WindowCx)
	-- One Tasks block per window is enough: each open block polls GitHub.
	for _, pane in cx.session:panes() do
		if pane.kind == "plugin" and string.sub(pane.title, 1, #"Git Tasks") == "Git Tasks" then
			cx.layout:focus(pane.pane)
			return
		end
	end
	if cx:new_block(KIND, nil, "beside") == nil then
		cx:toast("error", "Git Tasks is not loaded on this host", "Install the plugin where your panes run.")
	end
end

tern.command({
	id = "open",
	title = "Open Git Tasks",
	icon = "list",
	run = open_tasks,
})

tern.bind("alt+shift+cmd+g", "plugin.git-tasks.open")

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
	local prompt = if type(payload.prompt) == "string" then payload.prompt else ""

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
		local command = configured_agent_command(cx)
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

	local command = configured_agent_command(cx)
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
