--!strict
-- git-tasks, window half: opens or focuses the Tasks block, and claims the
-- plugin's `tern-git-tasks://open?path=...` links to start an agent (or a
-- shell fallback) in a new worktree tab.

local url = require("./lib/url")
local util = require("./lib/util")

local KIND = "git-tasks.tasks"
local PREFIX = "tern-git-tasks://"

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
	local path = params.path or ""
	if path == "" then
		cx:toast("error", "Git Tasks link has no worktree path")
		return { handled = true }
	end
	if #path > 4096 or string.find(path, "[%z\1-\31\127]") then
		cx:toast("error", "Git Tasks link has an invalid worktree path")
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
			cx:toast("success", if command then "Opened worktree agent" else "Opened worktree", path)
			return true
		end
		-- Fall back to a plain shell tab when no agent command is configured.
		local shell_ok, shell = pcall(function()
			return cx.layout:new_tab({ cwd = path })
		end)
		if shell_ok and shell then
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
		cx:toast("success", "Opened worktree agent", path)
		consume()
	else
		local tab, tab_err = cx.layout:new_tab({ cwd = path })
		if tab then
			cx:toast("success", "Opened worktree", path)
			consume()
		else
			cx:toast("error", "Could not open worktree", tostring(tab_err or res))
		end
	end
	return { handled = true }
end)
