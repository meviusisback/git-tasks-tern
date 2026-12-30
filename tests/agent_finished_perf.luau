-- Regression test for the window-half `agent_finished` hook budget.
--
-- Run from the repository root via:
--   bash tests/run_agent_finished_perf.sh
--
-- Tern gives every window hook 50 ms of Lua time. On a large state (many
-- worktrees, aliases, tabs and settled records) the hook used to normalize the
-- whole worktreeMeta KV map dozens of times synchronously (N+1 settled lookups
-- plus repeated helper reloads) and exceed that budget. This script loads the
-- real window.luau with a fake Tern runtime, feeds it heavy state, and checks
-- that:
--   * the synchronous agent_finished hook stays far under 50 ms and does no
--     KV work (heavy refresh is coalesced into a timer),
--   * every deferred callback stays under the 50 ms window budget,
--   * metadata loading is bounded (not O(settled records × meta entries)),
--   * behavior is preserved: tab naming, title auto-naming, sidebar model and
--     merged-PR settle detection all still run.

local sources = TEST_SOURCES
if type(sources) ~= "table" or type(sources.modules) ~= "table" then
	error("run via bash tests/run_agent_finished_perf.sh (TEST_SOURCES missing)")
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

local events: { [string]: { any } } = {}
local timers: { any } = {}
local process_queue: { any } = {}
local kv: { [string]: any } = {}
local reads: { [string]: number } = {}
local exists_paths: { [string]: boolean } = {}
local named_tabs: { [number]: string } = {}
local chrome_refreshes = 0
local last_model: any = nil
local model_updates = 0
local now_ms = 1700000000
local window_cx: any = nil

tern = {
	on = function(name: string, fn: any)
		events[name] = events[name] or {}
		table.insert(events[name], fn)
	end,
	timer = function(ms: number, cb: any)
		local t: any = { ms = ms, cb = cb, cancelled = false }
		function t.cancel()
			t.cancelled = true
		end
		table.insert(timers, t)
		return t
	end,
	kv = {
		get = function(k: string)
			reads[k] = (reads[k] or 0) + 1
			return kv[k]
		end,
		set = function(k: string, v: any)
			kv[k] = v
		end,
	},
	fs = {
		exists = function(path: string)
			return exists_paths[path] == true
		end,
		list = function()
			return {}
		end,
		read = function()
			return ""
		end,
		remove = function() end,
	},
	process = {
		run = function(argv: any, _opts: any, cb: any)
			table.insert(process_queue, { argv = argv, cb = cb })
		end,
	},
	json = {
		-- JSON encoding is a native call outside Tern's Lua-time budget; keep
		-- the mock cheap so the test measures the plugin's own Lua work.
		encode = function()
			return ""
		end,
		decode = function()
			return {}
		end,
		array = function(t: any)
			return t
		end,
		null = "null",
	},
	chrome = {
		tab_title = function() end,
		refresh = function()
			chrome_refreshes += 1
		end,
	},
	command = function() end,
	bind = function() end,
	override = function() end,
	route = {
		link = function() end,
	},
	ui = {
		mount = function() end,
		update = function(_id: any, model: any)
			model_updates += 1
			last_model = model
		end,
	},
	getenv = function()
		return nil
	end,
	sha256 = function()
		return "0"
	end,
	now = function()
		return now_ms
	end,
}

local win_chunk, win_err = loadstring(sources.window, "@window.luau")
assert(win_chunk, tostring(win_err))
win_chunk()

local N_WT = 120
local N_ALIAS = 24
local N_TABS = 32
local N_SETTLED = 80

local function build_heavy_state()
	kv = {}
	timers = {}
	process_queue = {}
	reads = {}
	exists_paths = {}
	named_tabs = {}
	chrome_refreshes = 0
	last_model = nil
	model_updates = 0
	local meta: any = {}
	local alias: any = {}
	local tabs: any = {}
	local panes: any = {}
	local agents: any = {}
	local settled: any = {}
	for i = 1, N_WT do
		local path = string.format("/home/alberto/repo/demo/.worktrees/wt-%03d", i)
		exists_paths[path] = true
		local m: any = {
			repo = "acme/demo",
			repoRoot = "/home/alberto/repo/demo",
			displayName = "wt-" .. string.format("%03d", i),
			nameSource = "auto",
			provisionalBranch = false,
			createdAt = 1700000000 - i,
			agentProvider = "omp",
			agentModel = "default",
		}
		if i % 5 == 0 then
			m.prNumber = i
			m.prState = if i % 10 == 0 then "MERGED" else "OPEN"
			m.prUrl = "https://github.com/acme/demo/pull/" .. tostring(i)
			m.prBranch = "wt-" .. tostring(i)
		end
		if i > N_WT - 20 then
			m.settledAt = 1700000000 + i
			m.settledReason = "pr-merged"
		end
		if i <= N_ALIAS then
			alias[string.format("/home/alberto/repo/demo/.worktrees/old-%03d", i)] = path
		end
		meta[path] = m
	end
	for i = 1, N_TABS do
		local target_idx = (i % N_WT) + 1
		local path = string.format("/home/alberto/repo/demo/.worktrees/wt-%03d", target_idx)
		local old_alias = if (i % 3 == 0) and target_idx <= N_ALIAS
			then string.format("/home/alberto/repo/demo/.worktrees/old-%03d", target_idx)
			else nil
		local cwd = old_alias or path
		local base_title = "wt-" .. string.format("%03d", target_idx)
		local tab_id = 100 + i
		table.insert(tabs, {
			id = tab_id,
			pane = 1000 + i * 2,
			cwd = cwd,
			title = base_title,
			name = "",
			busy = (i % 4 == 0),
		})
		table.insert(panes, {
			pane = 1000 + i * 2,
			tab = tab_id,
			kind = "agent",
			cwd = cwd,
			title = base_title,
		})
		table.insert(panes, {
			pane = 1000 + i * 2 + 1,
			tab = tab_id,
			kind = "plugin",
			program = "git-tasks.tasks",
			cwd = "/home/alberto/repo/git-tasks-tern/taniwha",
			title = "Git Tasks",
		})
		table.insert(agents, {
			pane = 1000 + i * 2,
			state = if i % 5 == 0 then "working" else "idle",
			cwd = cwd,
		})
	end
	for i = 1, N_SETTLED do
		local target_idx = if i <= 20 then N_WT - 20 + i else i - 20
		local path = string.format("/home/alberto/repo/demo/.worktrees/wt-%03d", target_idx)
		settled[path] = {
			path = path,
			repo = "acme/demo",
			repoRoot = "/home/alberto/repo/demo",
			displayName = "Settled " .. tostring(i),
			branch = "wt-" .. tostring(i),
			settledAt = 1700000000 + i,
			settledReason = "pr-merged",
			worktreeDeleted = false,
			branchDeleted = false,
		}
	end
	kv.worktreeMeta = meta
	kv.worktreeAliases = alias
	kv.settledThreads = settled
	window_cx = {
		settings = {
			get = function()
				return nil
			end,
		},
		session = {
			tabs = function()
				return tabs
			end,
			panes = function()
				return panes
			end,
			focused = function()
				return 1002
			end,
			pane = function(_, id: number)
				for _, p in panes do
					if p.pane == id then
						return p
					end
				end
				return nil
			end,
			tab_of = function(_, id: number)
				for _, p in panes do
					if p.pane == id then
						return p.tab
					end
				end
				return nil
			end,
		},
		agents = {
			list = function()
				return agents
			end,
		},
		layout = {
			name_tab = function(_, tab_id: number, name: any)
				named_tabs[tab_id] = tostring(name or "")
			end,
			close = function() end,
			focus = function() end,
			new_tab = function()
				return 1
			end,
		},
		command = function() end,
		toast = function() end,
		open = function() end,
	}
end

local function sum_reads(): number
	local total = 0
	for _, n in reads do
		total += n
	end
	return total
end

local function drain_zero_timers(max_rounds: number): (number, number)
	local rounds = 0
	local worst = 0
	while rounds < max_rounds do
		local due: any = nil
		for i, t in timers do
			if not t.cancelled and t.ms == 0 then
				due = table.remove(timers, i)
				break
			end
		end
		if not due then
			break
		end
		rounds += 1
		local t0 = os.clock()
		due.cb(window_cx)
		local dt = (os.clock() - t0) * 1000
		if dt > worst then
			worst = dt
		end
	end
	return rounds, worst
end

check("window registers agent_finished handler", type(events.agent_finished) == "table" and #events.agent_finished >= 1)
local handlers = events.agent_finished or {}

-- Firing twice before the timer runs must coalesce into one deferred refresh.
build_heavy_state()
local reads_before_hook = sum_reads()
local t_hook = os.clock()
for _, h in handlers do
	h({ pane = 1002, result = "done" }, window_cx)
end
for _, h in handlers do
	h({ pane = 1002, result = "done" }, window_cx)
end
local hook_ms = (os.clock() - t_hook) * 1000
local zero_timers = 0
for _, t in timers do
	if t.ms == 0 and not t.cancelled then
		zero_timers += 1
	end
end
check("agent_finished hook under 50 ms", hook_ms < 50, string.format("hook=%.2f ms", hook_ms))
check("agent_finished hook is deferred off the KV/meta path", sum_reads() == reads_before_hook,
	string.format("kv reads during hook=%d", sum_reads() - reads_before_hook))
eq("rapid agent_finished events coalesce to one timer", zero_timers, 1)

local rounds, worst_timer_ms = drain_zero_timers(10)
check("deferred refresh ran", rounds >= 1, "rounds=" .. tostring(rounds))
check("deferred callbacks stay under 50 ms", worst_timer_ms < 50,
	string.format("worst=%.2f ms", worst_timer_ms))

-- Metadata loads are bounded: one snapshot per hook/callback, not N+1 per
-- settled record.
local meta_reads = reads.worktreeMeta or 0
local alias_reads = reads.worktreeAliases or 0
local settled_reads = reads.settledThreads or 0
check("worktreeMeta loaded a handful of times, not per settled record", meta_reads <= 4,
	"reads=" .. tostring(meta_reads))
check("worktreeAliases loaded a handful of times, not per helper", alias_reads <= 4,
	"reads=" .. tostring(alias_reads))
check("settledThreads loaded once per refresh", settled_reads <= 2,
	"reads=" .. tostring(settled_reads))

-- Behavior preserved: tab naming, auto-naming metadata, sidebar model and
-- merged-PR settle detection all ran during the deferred refresh.
check("tabs named from worktree metadata", next(named_tabs) ~= nil,
	"named=" .. tostring(named_tabs[101]))
check("chrome refreshed", chrome_refreshes >= 1, "refreshes=" .. tostring(chrome_refreshes))
check("sidebar model updated", model_updates >= 1 and type(last_model) == "table",
	"updates=" .. tostring(model_updates))
local active_model = last_model and last_model.activeCount or 0
eq("sidebar groups every active thread", active_model, N_TABS)
local settled_model = last_model and last_model.settled
check("settled archive keeps only settled/missing records",
	settled_model and settled_model.count == 20 and #settled_model.records == 20,
	string.format("count=%s records=%s", tostring(settled_model and settled_model.count),
		tostring(settled_model and #settled_model.records)))
local meta = kv.worktreeMeta or {}
local titled_path = "/home/alberto/repo/demo/.worktrees/wt-002"
local titled = meta[titled_path]
check("auto-naming persisted threadTitle", type(titled) == "table" and titled.threadTitle == "wt-002",
	"threadTitle=" .. tostring(type(titled) == "table" and titled.threadTitle))
-- Auto-settle scan ran for merged PRs: resolve_physical_paths launches a shell
-- probe containing `pwd -P`; the merged worktree wt-100 has no live panes and
-- must be probed.
local settle_probed = false
local live_probed = false
for _, proc in process_queue do
	local argv = proc.argv
	if type(argv) == "table" and type(argv[3]) == "string" and string.find(argv[3], "pwd -P", 1, true) then
		for i = 5, #argv do
			if argv[i] == "/home/alberto/repo/demo/.worktrees/wt-100" then
				settle_probed = true
			end
			if argv[i] == "/home/alberto/repo/demo/.worktrees/wt-010" then
				live_probed = true
			end
		end
	end
end
check("merged PR settle scan probes merged worktree", settle_probed)
check("merged PR settle scan probes live-pane worktree", live_probed)

print(string.format(
	"agent_finished_perf metrics: hook=%.3f ms worst_deferred=%.2f ms meta_reads=%d alias_reads=%d settled_reads=%d timers=%d",
	hook_ms, worst_timer_ms, meta_reads, alias_reads, settled_reads, rounds))
print(string.format("agent_finished_perf: %d passed, %d failed", passed, failed))
if failed > 0 then
	error("agent_finished performance regression:\n" .. table.concat(failures, "\n"))
end
