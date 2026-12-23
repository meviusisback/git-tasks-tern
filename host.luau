--!strict
-- git-tasks, host half: the `tasks` block. Lists issues and PRs across the
-- selected repositories via `gh`, shows detail with review actions, and
-- creates git worktrees that open in an agent tab through the window half.

local util = require("./lib/util")
local url = require("./lib/url")
local gh = require("./lib/gh")
local git = require("./lib/git")
local views = require("./lib/views")

type State = { [string]: any }

local POLL_MS = 90 * 1000

-- Field node ids; every field is a direct child of its region so these are
-- fixed. The window half does not see them.
local FIELD_IDS: { [string]: string } = {
	query = "main.query",
	comment = "dock.comment",
	settingsRepos = "main.repos",
	settingsRoots = "main.roots",
	settingsAgent = "main.agent",
	setupBranch = "main.branch",
	setupSkill = "main.skill",
	setupTarget = "main.target",
	pickerQuery = "main.pquery",
}

local ID_FIELDS: { [string]: string } = {}
for name, id in FIELD_IDS do
	ID_FIELDS[id] = name
end

-- One running block state per pane id; `restart` reuses the pane id.
local running: { [number]: State } = {}

local function retire(state: State)
	if running[state.pane] == state then
		running[state.pane] = nil
	end
	if state.timer then
		state.timer:cancel()
		state.timer = nil
	end
	state.retired = true
	state.listGen += 1
	state.detailGen += 1
	state.setupGen += 1
	state.pickerGen += 1
end

local function alive(state: State): boolean
	if state.retired or running[state.pane] ~= state then
		return false
	end
	for _, p in tern.pane.list() do
		if p.pane == state.pane then
			return true
		end
	end
	retire(state)
	return false
end

local function load_config(): ({ string }, { string }, any, string, string)
	local repos = util.parse_repo_array(tern.kv.get("repos"))
	local roots = util.parse_root_array(tern.kv.get("cloneRoots"))
	if not roots then
		roots = table.clone(util.DEFAULT_CLONE_ROOTS)
	end
	local filter = util.sanitize_filter(tern.kv.get("filter"))
	local look = if tern.kv.get("look") == "tui" then "tui" else "gui"
	local agentCommand = util.trim(tern.kv.get("agentCommand"))
	return repos, roots, filter, look, agentCommand
end

local function persist_repos(state: State)
	tern.kv.set("repos", tern.json.array(state.repos))
end

local function persist_roots(state: State)
	tern.kv.set("cloneRoots", tern.json.array(state.cloneRoots))
end

local function persist_look(state: State)
	tern.kv.set("look", state.look or "gui")
end

local function persist_agent(state: State)
	tern.kv.set("agentCommand", state.agentCommand or "")
end

local function persist_filter(state: State)
	tern.kv.set("filter", {
		state = state.filter.state,
		kind = state.filter.kind,
		sort = state.filter.sort,
		group = state.filter.group,
	})
end

local function persist_config(state: State)
	persist_repos(state)
	persist_roots(state)
	persist_filter(state)
	persist_look(state)
	persist_agent(state)
end

-- Host-side widget data: the count of open items from the last load.
local widget_data = { loaded = false, count = 0, repos = 0, error = nil }

local function publish_widget(state: State)
	if state.filter.kind == "worktree" then
		return
	end
	local count = 0
	local loaded = false
	for _, it in (state.items or {}) do
		if it.kind ~= "worktree" then
			loaded = true
			if it.state == "OPEN" then
				count += 1
			end
		end
	end
	widget_data.loaded = loaded and #state.repos > 0
	widget_data.count = count
	widget_data.repos = #state.repos
	widget_data.error = if state.filter.kind ~= "worktree" and state.itemsError and not loaded then tostring(state.itemsError.text or "error") else nil
	tern.chrome.refresh()
end

tern.chrome.widget("open", {
	name = "Git Tasks",
	description = "Open issues and PRs across selected repositories",
	icon = "list",
	render = function()
		if widget_data.error and not widget_data.loaded then
			return {
				text = "tasks!",
				tone = "error",
				title = widget_data.error,
				command = "plugin.git-tasks.open",
			}
		end
		if not widget_data.loaded then
			return nil
		end
		return {
			text = tostring(widget_data.count) .. " open",
			tone = if widget_data.count > 0 then "accent" else "muted",
			title = string.format("%d open across %d repositories", widget_data.count, widget_data.repos),
			command = "plugin.git-tasks.open",
		}
	end,
})

local function visible(state: State): { any }
	return views.visible(state)
end

local function sync_selection(state: State)
	local vis = visible(state)
	if #vis == 0 then
		state.selectedKey = nil
		return
	end
	for _, it in vis do
		if util.item_key(it) == state.selectedKey then
			return
		end
	end
	state.selectedKey = util.item_key(vis[1])
end

local function find_visible_item(state: State, key: string?): any
	if key == nil then
		return nil
	end
	for _, it in visible(state) do
		if util.item_key(it) == key then
			return it
		end
	end
	return nil
end

local function find_item_by_token(state: State, token: string): any
	for _, it in (state.items or {}) do
		if util.item_token(it) == token then
			return it
		end
	end
	for _, it in visible(state) do
		if util.item_token(it) == token then
			return it
		end
	end
	return nil
end

local function move_selection(state: State, delta: number): boolean
	local vis = visible(state)
	if #vis == 0 then
		return false
	end
	local index = 0
	for i, it in vis do
		if util.item_key(it) == state.selectedKey then
			index = i
			break
		end
	end
	if index == 0 then
		index = 1
	end
	local target = math.clamp(index + delta, 1, #vis)
	state.selectedKey = util.item_key(vis[target])
	return true
end

local function update_field_after_change(state: State, field: string)
	if field == "query" or field == "pickerQuery" then
		if field == "query" then
			state.selectedKey = nil
			sync_selection(state)
		else
			local vis = views.picker_visible(state)
			local kept = false
			for _, r in vis do
				if r.repo == state.pickerSelected then
					kept = true
					break
				end
			end
			if not kept then
				state.pickerSelected = if vis[1] then vis[1].repo else nil
			end
		end
	elseif field == "settingsRepos" or field == "settingsRoots" or field == "settingsAgent" then
		state.settingsSaved = false
	elseif field == "setupBranch" or field == "setupSkill" or field == "setupTarget" then
		state.setupError = nil
	end
end

local function get_field_text(state: State, field: string): string
	if field == "query" then
		return state.query
	elseif field == "comment" then
		return state.comment
	elseif field == "settingsRepos" then
		return state.settingsReposText
	elseif field == "settingsRoots" then
		return state.settingsRootsText
	elseif field == "settingsAgent" then
		return state.settingsAgentText
	elseif field == "setupBranch" then
		return state.setupBranch
	elseif field == "setupSkill" then
		return state.setupSkill
	elseif field == "setupTarget" then
		return state.setupTarget
	elseif field == "pickerQuery" then
		return state.pickerQuery
	end
	return ""
end

local function set_field_text(state: State, field: string, value: string)
	if field == "query" then
		state.query = value
	elseif field == "comment" then
		state.comment = value
	elseif field == "settingsRepos" then
		state.settingsReposText = value
	elseif field == "settingsRoots" then
		state.settingsRootsText = value
	elseif field == "settingsAgent" then
		state.settingsAgentText = value
	elseif field == "setupBranch" then
		state.setupBranch = value
	elseif field == "setupSkill" then
		state.setupSkill = value
	elseif field == "setupTarget" then
		state.setupTarget = value
	elseif field == "pickerQuery" then
		state.pickerQuery = value
	end
end

local function focus_field(state: State, cx: BlockCx, name: string?)
	state.focus = name
	local id = if name then FIELD_IDS[name] else nil
	if id then
		cx:frame({ { "focus", id } })
	else
		cx:frame({ { "focus", tern.json.null } })
	end
end

local function remove_last_char(s: string): string
	if s == "" then
		return ""
	end
	-- Find the start of the last UTF-8 sequence; a stray continuation byte
	-- must be dropped without also deleting the valid character before it.
	local start = #s
	local steps = 0
	while start > 1 and steps < 3 do
		local b = string.byte(s, start) or 0
		if b >= 0x80 and b < 0xC0 then
			start -= 1
			steps += 1
		else
			break
		end
	end
	if utf8.len(string.sub(s, start)) == 1 then
		return string.sub(s, 1, start - 1)
	end
	local cut = #s
	while cut > 0 do
		local b = string.byte(s, cut) or 0
		if b >= 0x80 and b < 0xC0 then
			cut -= 1
		else
			break
		end
	end
	return string.sub(s, 1, cut)
end

local function max_len_for(field: string): number
	if field == "comment" then
		return 60000
	elseif field == "settingsRepos" then
		return 8192
	elseif field == "settingsRoots" then
		return 4096
	elseif field == "settingsAgent" then
		return 400
	elseif field == "query" or field == "pickerQuery" then
		return 200
	elseif field == "setupBranch" then
		return 120
	elseif field == "setupSkill" then
		return 64
	elseif field == "setupTarget" then
		return 400
	end
	return 4096
end

local function body_for(state: State, item: any): string?
	if state.detail and state.detailItem == item and type(state.detail.body) == "string" then
		return state.detail.body
	end
	return nil
end

-- Starts or refreshes the list for the current filter.
local function refresh_list(state: State, silent: boolean)
	local cx = state.cx
	state.listGen += 1
	local gen = state.listGen
	if not silent then
		state.err = nil
	end
	if state.filter.kind == "worktree" then
		state.itemsLoading = true
		if not silent then
			state.itemsError = nil
		end
		git.scan_worktree_items(state.cloneRoots, function(items: { any }, warnings: { string })
			if not alive(state) or state.listGen ~= gen then
				return
			end
			state.itemsLoading = false
			state.items = items
			state.itemsWarnings = warnings
			state.itemsError = nil
			state.fetchedAt = os.time()
			sync_selection(state)
			publish_widget(state)
			cx:render()
		end)
		if cx then
			cx:render()
		end
		return
	end
	if #state.repos == 0 then
		state.items = {}
		state.itemsLoading = false
		state.itemsError = nil
		state.itemsWarnings = {}
		state.fetchedAt = os.time()
		sync_selection(state)
		publish_widget(state)
		if cx then
			cx:render()
		end
		return
	end
	state.itemsLoading = true
	if not silent then
		state.itemsError = nil
	end
	gh.list_items(state.repos, state.filter.state, function(items: { any }, warnings: { string }, fatal: any)
		if not alive(state) or state.listGen ~= gen then
			return
		end
		state.itemsLoading = false
		if fatal then
			state.itemsError = fatal
			if #(state.items or {}) == 0 then
				state.itemsWarnings = warnings
			end
		else
			state.items = items
			state.itemsError = nil
			state.itemsWarnings = warnings
			state.fetchedAt = os.time()
		end
		sync_selection(state)
		publish_widget(state)
		cx:render()
	end)
	if cx then
		cx:render()
	end
end

local function schedule_poll(state: State)
	if state.timer then
		return
	end
	state.timer = tern.timer(POLL_MS, function()
		if not alive(state) then
			return
		end
		state.timer = nil
		if state.mode == "list" and not state.itemsLoading then
			refresh_list(state, true)
		end
		schedule_poll(state)
	end)
end

-- Updates the detail item with fields returned by gh view.
local function merge_detail_into_item(item: any, detail: any)
	if not item or not detail then
		return
	end
	if detail.title and detail.title ~= "" then
		item.title = detail.title
	end
	if detail.state and detail.state ~= "" then
		item.state = detail.state
	end
	item.isDraft = detail.isDraft == true
	if detail.author and detail.author ~= "" then
		item.author = detail.author
	end
	if detail.createdAt and detail.createdAt ~= "" then
		item.createdAt = detail.createdAt
	end
	if detail.updatedAt and detail.updatedAt ~= "" then
		item.updatedAt = detail.updatedAt
	end
	if detail.url and detail.url ~= "" then
		item.url = detail.url
	end
	if type(detail.labels) == "table" then
		item.labels = detail.labels
	end
	if detail.reviewDecision and detail.reviewDecision ~= "" then
		item.reviewDecision = detail.reviewDecision
	end
	if type(detail.checks) == "table" then
		item.checks = detail.checks
		item.statusCheckRollup = detail.checks
	end
	if detail.baseRefName and detail.baseRefName ~= "" then
		item.baseRefName = detail.baseRefName
	end
	if detail.headRefName and detail.headRefName ~= "" then
		item.headRefName = detail.headRefName
	end
	item.isCrossRepository = detail.isCrossRepository == true
end

local fetch_detail: (State, any) -> ()

function fetch_detail(state: State, item: any)
	local cx = state.cx
	state.detailGen += 1
	local gen = state.detailGen
	state.detailLoading = true
	state.detailError = nil
	gh.view_item(item, function(detail: any, err: string?)
		if not alive(state) or state.detailGen ~= gen or state.detailItem ~= item then
			return
		end
		state.detailLoading = false
		if err then
			state.detailError = err
		else
			state.detail = detail
			state.detailError = nil
			merge_detail_into_item(item, detail)
		end
		cx:render()
	end)
end

local load_checkout: (State, any, string, number) -> ()

function load_checkout(state: State, item: any, path: string, gen: number)
	state.detailCheckoutLoading = true
	state.detailCheckout = nil
	state.detailCheckoutPr = nil
	git.checkout_state(path, item, function(st: any)
		if not alive(state) or state.detailGen ~= gen then
			return
		end
		local function finish(pr: any)
			if not alive(state) or state.detailGen ~= gen then
				return
			end
			state.detailCheckout = st
			state.detailCheckoutPr = pr
			state.detailCheckoutLoading = false
			state.cx:render()
		end
		if st.isGit and st.branch ~= "" then
			gh.pr_for_branch(item.repo, st.branch, function(pr: any)
				if not alive(state) or state.detailGen ~= gen then
					return
				end
				if not pr and item.kind == "pr" and item.state == "OPEN" then
					pr = { number = item.number, url = item.url, title = item.title }
				end
				finish(pr)
			end)
		else
			finish(nil)
		end
	end)
end

local check_detail_worktree: (State, any) -> ()

function check_detail_worktree(state: State, item: any)
	local cx = state.cx
	local gen = state.detailGen
	state.detailWorktree = nil
	state.detailCloneRoot = nil
	state.detailCheckout = nil
	state.detailCheckoutPr = nil
	state.detailCheckoutLoading = false
	git.check_worktree(item, state.cloneRoots, function(res: any)
		if not alive(state) or state.detailGen ~= gen or state.detailItem ~= item then
			return
		end
		state.detailWorktree = res.path or false
		state.detailCloneRoot = res.cloneRoot
		if res.path then
			load_checkout(state, item, res.path, gen)
		end
		cx:render()
	end)
end

local function open_detail(state: State, item: any)
	local cx = state.cx
	state.mode = "detail"
	state.returnMode = "detail"
	state.detailItem = item
	state.detail = nil
	state.detailError = nil
	state.detailLoading = true
	state.pendingApprove = false
	state.pendingMerge = nil
	state.comment = ""
	state.err = nil
	state.busy = false
	state.focus = nil
	state.detailWorktree = nil
	state.detailCloneRoot = nil
	state.detailCheckout = nil
	state.detailCheckoutPr = nil
	state.detailCheckoutLoading = false
	cx:frame({ { "focus", tern.json.null } })
	fetch_detail(state, item)
	check_detail_worktree(state, item)
	cx:render()
end

local function reload_detail(state: State)
	local item = state.detailItem
	if not item then
		return
	end
	fetch_detail(state, item)
	check_detail_worktree(state, item)
end

local function request_open_worktree(state: State, item: any, path: string, branch: string?, seed: string?)
	local cx = state.cx
	local pending = tern.kv.get("pendingOpen")
	if type(pending) ~= "table" then
		pending = {}
	end
	local now = os.time()
	local queued = util.pending_open_prune(pending, now)
	if #queued >= util.PENDING_OPEN_MAX then
		table.sort(queued, function(a: { key: string, at: number }, b: { key: string, at: number }): boolean
			return a.at < b.at
		end)
		for i = 1, #queued - util.PENDING_OPEN_MAX + 1 do
			pending[queued[i].key] = nil
		end
	end
	pending[path] = {
		prompt = seed or "",
		repo = item and item.repo or "",
		number = item and item.number or 0,
		branch = branch or "",
		at = now,
	}
	tern.kv.set("pendingOpen", pending)
	cx:open("tern-git-tasks://open?path=" .. url.encode(path))
	cx:toast("success", "Opening worktree", path)
end

-- Opens an existing worktree agent tab. The default is idle (no prompt sent);
-- pass mode "review" to start a read-only PR review in that worktree.
local function open_existing_worktree(state: State, item: any, path: string, branch: string?, mode: string?)
	local b = branch or item.headRefName or util.derive_branch_name(item)
	if item.kind == "pr" and mode == "review" then
		local seed = util.format_pr_review_message(item, "", body_for(state, item), b)
		request_open_worktree(state, item, path, b, seed)
		return
	end
	request_open_worktree(state, item, path, b, nil)
end

local function setup_base_choices(item: any): { { value: string, label: string } }
	local choices = {
		{ value = "", label = "Default branch" },
		{ value = "origin/main", label = "origin/main" },
	}
	if item.kind == "pr" and item.headRefName and item.headRefName ~= "" and not item.isCrossRepository then
		table.insert(choices, {
			value = "origin/" .. item.headRefName,
			label = "PR branch (" .. item.headRefName .. ")",
		})
	end
	return choices
end

local function open_setup(state: State, item: any, review: boolean?)
	local cx = state.cx
	state.returnMode = if state.mode == "detail" then "detail" else "list"
	state.mode = "setup"
	state.setupItem = item
	state.setupReview = review == true and item.kind == "pr"
	state.setupBranch = util.derive_branch_name(item)
	state.setupBase = ""
	state.setupBaseChoices = setup_base_choices(item)
	state.setupSkill = ""
	state.setupTarget = if state.cloneRoots[1] then state.cloneRoots[1] else "~/repo"
	state.setupExisting = nil
	state.setupExistingBranch = nil
	state.setupCloneRoot = nil
	state.setupScanning = true
	state.setupBusy = false
	state.setupError = nil
	state.focus = nil
	state.setupGen += 1
	local gen = state.setupGen
	cx:frame({ { "focus", tern.json.null } })
	cx:render()
	git.check_worktree(item, state.cloneRoots, function(res: any)
		if not alive(state) or state.setupGen ~= gen or state.setupItem ~= item then
			return
		end
		state.setupScanning = false
		state.setupCloneRoot = res.cloneRoot
		state.setupExisting = res.path
		if res.path then
			for _, e in (res.entries or {}) do
				if e.path == res.path then
					state.setupExistingBranch = e.branch
					break
				end
			end
		end
		cx:render()
	end)
end

local function setup_seed(state: State, item: any, cleanSkill: string, branch: string): string
	if state.setupReview then
		return util.format_pr_review_message(item, cleanSkill, body_for(state, item), branch)
	end
	return util.format_seed_message(item, cleanSkill, body_for(state, item), branch)
end

local function finish_setup_open(state: State, item: any, path: string, cloneRoot: string?)
	local cx = state.cx
	if state.returnMode == "detail" and state.detailItem == item then
		state.mode = "detail"
		state.detailWorktree = path
		if cloneRoot then
			state.detailCloneRoot = cloneRoot
		end
		load_checkout(state, item, path, state.detailGen)
	else
		state.mode = "list"
		refresh_list(state, true)
	end
	state.setupItem = nil
	state.setupBusy = false
	state.focus = nil
	cx:frame({ { "focus", tern.json.null } })
	cx:render()
end

local function setup_back(state: State)
	local cx = state.cx
	state.setupGen += 1
	state.mode = state.returnMode or "list"
	state.setupItem = nil
	state.setupBusy = false
	state.setupError = nil
	state.setupReview = false
	state.focus = nil
	cx:frame({ { "focus", tern.json.null } })
	cx:render()
end

local setup_primary: (State) -> ()

local function setup_create(state: State)
	local cx = state.cx
	local item = state.setupItem
	if not item or state.setupBusy then
		return
	end
	local cleanSkill, skillErr = util.assert_skill_usable(state.setupSkill)
	if skillErr then
		state.setupError = skillErr
		cx:render()
		return
	end
	if not util.branch_ok(state.setupBranch) then
		state.setupError = "Invalid branch name (letters, numbers, . _ / -, no leading - or ..)."
		cx:render()
		return
	end
	if not util.base_ref_ok(state.setupBase) then
		state.setupError = "Invalid base ref."
		cx:render()
		return
	end
	local cloneRoot = state.setupCloneRoot
	if not cloneRoot then
		state.setupError = "No local clone found."
		cx:render()
		return
	end
	state.setupBusy = true
	state.setupError = nil
	cx:render()
	git.create_worktree(cloneRoot, state.setupBranch, state.setupBase, function(path: string?, usedBranch: string?, err: string?)
		if not alive(state) or state.mode ~= "setup" then
			return
		end
		if err or not path then
			state.setupBusy = false
			state.setupError = err or "could not create worktree"
			cx:toast("error", state.setupError)
			cx:render()
			return
		end
		local seed = setup_seed(state, item, cleanSkill, usedBranch)
		request_open_worktree(state, item, path, usedBranch, seed)
		finish_setup_open(state, item, path, cloneRoot)
	end)
end

local function setup_clone(state: State)
	local cx = state.cx
	local item = state.setupItem
	if not item or state.setupBusy then
		return
	end
	local cleanSkill, skillErr = util.assert_skill_usable(state.setupSkill)
	if skillErr then
		state.setupError = skillErr
		cx:render()
		return
	end
	if not util.branch_ok(state.setupBranch) then
		state.setupError = "Invalid branch name (letters, numbers, . _ / -, no leading - or ..)."
		cx:render()
		return
	end
	if not util.base_ref_ok(state.setupBase) then
		state.setupError = "Invalid base ref."
		cx:render()
		return
	end
	local target = util.trim(state.setupTarget)
	if target == "" then
		target = if state.cloneRoots[1] then state.cloneRoots[1] else "~/repo"
	end
	if not util.root_ok(target) then
		state.setupError = "Invalid target folder."
		cx:render()
		return
	end
	state.setupBusy = true
	state.setupError = nil
	cx:render()
	local home = tern.getenv("HOME") or ""
	local expanded = util.expand_root(target, home)
	local is_existing_clone = false
	local check_ok, check_err = pcall(function()
		is_existing_clone = tern.fs.exists(expanded .. "/.git")
	end)
	if not check_ok then
		state.setupBusy = false
		state.setupError = "Could not inspect clone folder: " .. tostring(check_err)
		cx:toast("error", state.setupError)
		cx:render()
		return
	end
	local destRoot = if is_existing_clone then expanded else util.clone_target_path(target, item.repo, home)
	local function after_clone(cloneRoot: string)
		git.create_worktree(cloneRoot, state.setupBranch, state.setupBase, function(path: string?, usedBranch: string?, err: string?)
			if not alive(state) or state.mode ~= "setup" then
				return
			end
			if err or not path then
				state.setupBusy = false
				state.setupError = err or "could not create worktree"
				cx:toast("error", state.setupError)
				cx:render()
				return
			end
			local seed = setup_seed(state, item, cleanSkill, usedBranch)
			request_open_worktree(state, item, path, usedBranch, seed)
			finish_setup_open(state, item, path, cloneRoot)
		end)
	end
	if is_existing_clone then
		after_clone(expanded)
		return
	end
	local parent = util.dirname(destRoot)
	local existed_before = false
	local exists_ok, exists_err = pcall(function()
		existed_before = tern.fs.exists(destRoot)
	end)
	if not exists_ok then
		state.setupBusy = false
		state.setupError = "Could not inspect clone target: " .. tostring(exists_err)
		cx:toast("error", state.setupError)
		cx:render()
		return
	end
	local mkdir_ok, mkdir_err = pcall(tern.fs.mkdir, parent)
	if not mkdir_ok then
		state.setupBusy = false
		state.setupError = "Could not create clone folder: " .. tostring(mkdir_err)
		cx:toast("error", state.setupError)
		cx:render()
		return
	end
	gh.clone_repo(item.repo, destRoot, function(err: string?)
		if err then
			-- A killed clone leaves a half-written .git that the next attempt
			-- would mistake for a usable clone. Always clean it up, even if this
			-- block was retired while the clone was running, and surface a
			-- cleanup failure rather than swallowing it.
			local cleanup_err: string? = nil
			if not existed_before then
				local remove_ok, remove_err = pcall(tern.fs.remove, destRoot)
				if not remove_ok then
					cleanup_err = tostring(remove_err)
				end
			end
			if not alive(state) or state.mode ~= "setup" then
				return
			end
			state.setupBusy = false
			local message = "Clone failed: " .. tostring(err)
			if cleanup_err and cleanup_err ~= "" then
				message ..= " (cleanup failed: " .. util.safe_text(cleanup_err) .. ")"
			end
			state.setupError = message
			cx:toast("error", state.setupError)
			cx:render()
			return
		end
		if not alive(state) or state.mode ~= "setup" then
			return
		end
		after_clone(destRoot)
	end)
end

local function setup_open_existing(state: State)
	local cx = state.cx
	local item = state.setupItem
	local path = state.setupExisting
	if not item or not path or state.setupBusy then
		return
	end
	local cleanSkill, skillErr = util.assert_skill_usable(state.setupSkill)
	if skillErr then
		state.setupError = skillErr
		cx:render()
		return
	end
	local branch = state.setupExistingBranch or item.headRefName or util.derive_branch_name(item)
	local seed = setup_seed(state, item, cleanSkill, branch)
	request_open_worktree(state, item, path, branch, seed)
	finish_setup_open(state, item, path, state.setupCloneRoot)
end

local function launch_pr_review(state: State, item: any)
	if not item or item.kind ~= "pr" then
		return
	end
	if state.mode == "detail" and type(state.detailWorktree) == "string" then
		local branch = if type(state.detailCheckout) == "table" and state.detailCheckout.branch ~= "" then state.detailCheckout.branch else (if item.headRefName and item.headRefName ~= "" then item.headRefName else util.derive_branch_name(item))
		open_existing_worktree(state, item, state.detailWorktree, branch, "review")
	else
		open_setup(state, item, true)
	end
end

function setup_primary(state: State)
	if state.setupExisting then
		setup_open_existing(state)
	elseif state.setupCloneRoot then
		setup_create(state)
	else
		setup_clone(state)
	end
end

local function open_settings(state: State)
	local cx = state.cx
	state.mode = "settings"
	state.returnMode = "list"
	state.settingsReposText = table.concat(state.repos, "\n")
	state.settingsRootsText = table.concat(state.cloneRoots, "\n")
	-- Read live: another VM (or a hand edit) may have changed it since init.
	state.agentCommand = util.trim(tern.kv.get("agentCommand"))
	state.settingsAgentText = state.agentCommand
	state.settingsSaved = false
	state.err = nil
	state.focus = nil
	cx:frame({ { "focus", tern.json.null } })
	cx:render()
end

local function save_settings(state: State)
	local cx = state.cx
	local repos = util.parse_repo_list(state.settingsReposText)
	local roots = util.parse_clone_roots(state.settingsRootsText)
	local agentCommand = util.trim(state.settingsAgentText)
	state.repos = repos
	state.cloneRoots = roots
	state.agentCommand = agentCommand
	persist_config(state)
	state.settingsReposText = table.concat(repos, "\n")
	state.settingsRootsText = table.concat(roots, "\n")
	state.settingsAgentText = agentCommand
	state.settingsSaved = true
	state.err = nil
	state.selectedKey = nil
	state.repoFilter = {}
	cx:toast("success", "Settings saved")
	refresh_list(state, true)
end

local function open_picker(state: State)
	local cx = state.cx
	state.pickerReturn = if state.mode == "settings" then "settings" else "list"
	state.mode = "picker"
	state.pickerQuery = ""
	state.pickerError = nil
	state.pickerRepos = nil
	state.pickerLoading = true
	state.pickerSelected = nil
	state.focus = nil
	state.pickerGen += 1
	local gen = state.pickerGen
	cx:frame({ { "focus", tern.json.null } })
	cx:render()
	gh.list_user_repos(100, function(repos: any, err: string?)
		if not alive(state) or state.pickerGen ~= gen or state.mode ~= "picker" then
			return
		end
		state.pickerLoading = false
		if err then
			state.pickerError = err
		else
			state.pickerRepos = repos
			if repos[1] then
				state.pickerSelected = repos[1].repo
			end
		end
		cx:render()
	end)
end

local function picker_back(state: State)
	local cx = state.cx
	state.pickerGen += 1
	state.pickerLoading = false
	state.mode = state.pickerReturn or "list"
	state.focus = nil
	if state.mode == "settings" then
		state.settingsReposText = table.concat(state.repos, "\n")
	else
		state.selectedKey = nil
		refresh_list(state, true)
	end
	cx:frame({ { "focus", tern.json.null } })
	cx:render()
end

local function toggle_repo(state: State, repo: string)
	local cx = state.cx
	local removed = false
	for i, r in state.repos do
		if r == repo then
			table.remove(state.repos, i)
			removed = true
			break
		end
	end
	if not removed then
		if #state.repos >= util.MAX_SELECTED_REPOS then
			cx:toast("info", "Keeping the first 50 repositories.")
			return
		end
		table.insert(state.repos, repo)
	end
	persist_repos(state)
	state.settingsReposText = table.concat(state.repos, "\n")
end

local function submit_comment(state: State)
	local cx = state.cx
	local item = state.detailItem
	if not item or state.busy then
		return
	end
	local body = util.trim(state.comment)
	if body == "" then
		return
	end
	state.busy = true
	state.err = nil
	cx:render()
	gh.comment(item, body, function(err: string?)
		if not alive(state) then
			return
		end
		state.busy = false
		if err then
			state.err = err
			cx:toast("error", err)
		else
			state.comment = ""
			state.err = nil
			state.focus = nil
			cx:frame({ { "focus", tern.json.null } })
			cx:toast("success", "Comment posted")
			fetch_detail(state, item)
			refresh_list(state, true)
		end
		cx:render()
	end)
end

local function copy_checkout_command(state: State)
	local cx = state.cx
	local item = state.detailItem
	if not item then
		return
	end
	local cmd = util.format_checkout_cmd(item)
	if cmd == "" then
		cx:toast("error", "No checkout command for this item.")
		return
	end
	cx:copy(cmd)
	cx:toast("info", "Copied checkout command", cmd)
end

local function action_field_next(state: State, dir: number): string?
	local order: { string }
	if state.mode == "settings" then
		order = { "settingsRepos", "settingsRoots", "settingsAgent" }
	elseif state.mode == "setup" then
		order = { "setupBranch", "setupSkill" }
		if not state.setupCloneRoot then
			table.insert(order, "setupTarget")
		end
	elseif state.mode == "detail" then
		order = { "comment" }
	elseif state.mode == "picker" then
		order = { "pickerQuery" }
	else
		order = { "query" }
	end
	local current = state.focus
	local idx = 0
	for i, name in order do
		if name == current then
			idx = i
			break
		end
	end
	if idx == 0 then
		idx = if dir > 0 then 0 else 1
	end
	local next_idx = ((idx - 1 + dir) % #order) + 1
	return order[next_idx]
end

local function handle_focus_key(state: State, key: Key, cx: BlockCx): boolean
	local field = state.focus
	if not field then
		return false
	end
	if key.name == "escape" then
		focus_field(state, cx, nil)
		return true
	end
	if key.name == "tab" then
		local next_field = action_field_next(state, if key.shift then -1 else 1)
		if next_field then
			focus_field(state, cx, next_field)
		end
		return true
	end
	if key.ctrl or key.meta then
		if key.name == "enter" and field == "comment" then
			submit_comment(state)
			return true
		elseif key.name == "s" and (field == "settingsRepos" or field == "settingsRoots" or field == "settingsAgent") then
			save_settings(state)
			return true
		end
		return false
	end
	local multiline = field == "comment" or field == "settingsRepos" or field == "settingsRoots"
	if key.name == "enter" then
		if multiline then
			local cur = get_field_text(state, field)
			if #cur < max_len_for(field) then
				set_field_text(state, field, cur .. "\n")
				update_field_after_change(state, field)
			end
		elseif field == "pickerQuery" then
			focus_field(state, cx, nil)
			if state.pickerSelected then
				toggle_repo(state, state.pickerSelected)
			end
		elseif state.mode == "setup" then
			focus_field(state, cx, nil)
			setup_primary(state)
		else
			focus_field(state, cx, nil)
		end
		return true
	end
	if key.name == "backspace" then
		set_field_text(state, field, remove_last_char(get_field_text(state, field)))
		update_field_after_change(state, field)
		return true
	end
	local typed = key.text
	if (key.name == "space" or key.name == "paste") and (typed == nil or typed == "") then
		typed = " "
	end
	if typed and typed ~= "" and not key.alt then
		if not multiline then
			typed = string.gsub(typed, "[\r\n]+", " ")
		end
		local cur = get_field_text(state, field)
		local joined = cur .. typed
		local limit = max_len_for(field)
		if #joined > limit then
			joined = string.sub(joined, 1, limit)
		end
		set_field_text(state, field, joined)
		update_field_after_change(state, field)
		return true
	end
	return false
end

local function cycle(list: { string }, current: string): string
	for i, v in list do
		if v == current then
			return list[(i % #list) + 1]
		end
	end
	return list[1]
end

local function handle_list_key(state: State, key: Key, cx: BlockCx): boolean
	local k = key.name
	if #state.repos == 0 then
		if k == "," then
			open_settings(state)
			return true
		end
		return false
	end
	if k == "up" or k == "k" then
		return move_selection(state, -1)
	elseif k == "down" or k == "j" then
		return move_selection(state, 1)
	elseif k == "home" then
		return move_selection(state, -100000)
	elseif k == "end" then
		return move_selection(state, 100000)
	elseif k == "page_up" then
		return move_selection(state, -10)
	elseif k == "page_down" then
		return move_selection(state, 10)
	elseif k == "enter" then
		local item = find_visible_item(state, state.selectedKey)
		if not item then
			return false
		end
		if item.kind == "worktree" then
			open_existing_worktree(state, item, item.path, item.branch)
		else
			open_detail(state, item)
		end
		return true
	elseif k == "r" then
		refresh_list(state, false)
		return true
	elseif k == "/" then
		focus_field(state, cx, "query")
		return true
	elseif k == "f" then
		local list = { "open", "all", "closed", "changes" }
		state.filter.state = cycle(list, state.filter.state)
		persist_filter(state)
		state.selectedKey = nil
		refresh_list(state, false)
		return true
	elseif k == "t" then
		local list = { "all", "pr", "issue", "worktree" }
		local previous = state.filter.kind
		state.filter.kind = cycle(list, previous)
		persist_filter(state)
		state.selectedKey = nil
		if state.filter.kind == "worktree" or previous == "worktree" then
			refresh_list(state, false)
		else
			sync_selection(state)
		end
		return true
	elseif k == "o" then
		local list = { "updated", "created", "repo" }
		state.filter.sort = cycle(list, state.filter.sort)
		persist_filter(state)
		sync_selection(state)
		return true
	elseif k == "g" then
		state.filter.group = not state.filter.group
		persist_filter(state)
		return true
	elseif k == "," then
		open_settings(state)
		return true
	elseif k == "w" then
		local item = find_visible_item(state, state.selectedKey)
		if item and item.kind ~= "worktree" then
			open_setup(state, item)
			return true
		end
		return false
	elseif k == "escape" then
		if state.query ~= "" then
			state.query = ""
			state.selectedKey = nil
			sync_selection(state)
			return true
		end
	end
	return false
end

local function handle_detail_key(state: State, key: Key, cx: BlockCx): boolean
	local k = key.name
	if k == "escape" then
		state.mode = "list"
		state.detailItem = nil
		state.focus = nil
		state.busy = false
		state.err = nil
		cx:frame({ { "focus", tern.json.null } })
		return true
	elseif k == "c" then
		focus_field(state, cx, "comment")
		return true
	elseif k == "w" then
		if state.detailItem then
			open_setup(state, state.detailItem)
			return true
		end
	elseif k == "p" and state.detailItem and state.detailItem.kind == "pr" then
		launch_pr_review(state, state.detailItem)
		return true
	elseif k == "r" then
		if state.detailItem then
			reload_detail(state)
			return true
		end
	end
	return false
end

local function handle_settings_key(state: State, key: Key, cx: BlockCx): boolean
	local k = key.name
	if (key.ctrl or key.meta) and k == "s" then
		save_settings(state)
		return true
	end
	if k == "escape" then
		state.mode = "list"
		state.focus = nil
		state.selectedKey = nil
		refresh_list(state, true)
		return true
	elseif k == "tab" or k == "e" then
		focus_field(state, cx, "settingsRepos")
		return true
	elseif k == "r" then
		focus_field(state, cx, "settingsRoots")
		return true
	elseif k == "a" then
		focus_field(state, cx, "settingsAgent")
		return true
	elseif k == "p" then
		open_picker(state)
		return true
	end
	return false
end

local function picker_move(state: State, delta: number): boolean
	local vis = views.picker_visible(state)
	if #vis == 0 then
		return false
	end
	local idx = 0
	for i, r in vis do
		if r.repo == state.pickerSelected then
			idx = i
			break
		end
	end
	if idx == 0 then
		idx = 1
	end
	local target = math.clamp(idx + delta, 1, #vis)
	state.pickerSelected = vis[target].repo
	return true
end

local function handle_picker_key(state: State, key: Key, cx: BlockCx): boolean
	local k = key.name
	if k == "escape" then
		picker_back(state)
		return true
	elseif k == "up" or k == "k" then
		return picker_move(state, -1)
	elseif k == "down" or k == "j" then
		return picker_move(state, 1)
	elseif k == "home" then
		return picker_move(state, -100000)
	elseif k == "end" then
		return picker_move(state, 100000)
	elseif k == "enter" then
		if state.pickerSelected then
			toggle_repo(state, state.pickerSelected)
			return true
		end
		return false
	elseif k == "/" then
		focus_field(state, cx, "pickerQuery")
		return true
	elseif k == "r" then
		open_picker(state)
		return true
	end
	return false
end

local function handle_setup_key(state: State, key: Key, cx: BlockCx): boolean
	local k = key.name
	if k == "escape" then
		setup_back(state)
		return true
	elseif k == "tab" then
		focus_field(state, cx, "setupBranch")
		return true
	elseif k == "enter" then
		setup_primary(state)
		return true
	end
	return false
end

local function handle_action(state: State, ev: UiEvent, cx: BlockCx)
	local act = ev.act
	local value = ev.value
	if act == nil then
		return
	end
	local item = state.detailItem

	if act == "refresh" then
		refresh_list(state, false)
	elseif act == "openSettings" then
		open_settings(state)
	elseif act == "openPicker" then
		open_picker(state)
	elseif string.sub(act, 1, 5) == "open:" then
		local it = find_item_by_token(state, string.sub(act, 6))
		if it then
			state.selectedKey = util.item_key(it)
			if it.kind == "worktree" then
				open_existing_worktree(state, it, it.path, it.branch)
			else
				open_detail(state, it)
			end
		end
	elseif act == "detail.back" then
		state.mode = "list"
		state.detailItem = nil
		state.focus = nil
		state.busy = false
		state.err = nil
		cx:frame({ { "focus", tern.json.null } })
	elseif act == "detail.reload" then
		reload_detail(state)
	elseif act == "detail.copyCheckout" then
		copy_checkout_command(state)
	elseif act == "detail.openGitHub" then
		if not item then
			return
		end
		local target = util.external_url(item.url)
		if target then
			cx:open(target)
		else
			cx:toast("error", "Refusing to open a non-GitHub URL.")
		end
	elseif act == "detail.requestApprove" then
		state.pendingApprove = true
	elseif act == "detail.cancelApprove" then
		state.pendingApprove = false
	elseif act == "detail.approve" then
		if not item or state.busy or not state.pendingApprove then
			return
		end
		state.busy = true
		state.err = nil
		gh.approve_pr(item, function(err: string?)
			if not alive(state) then
				return
			end
			state.busy = false
			if err then
				state.err = err
				cx:toast("error", err)
			else
				state.pendingApprove = false
				state.err = nil
				cx:toast("success", "Approved " .. util.item_ref(item))
				fetch_detail(state, item)
				refresh_list(state, true)
			end
			cx:render()
		end)
	elseif act == "detail.closeItem" or act == "detail.reopenItem" then
		if not item or state.busy then
			return
		end
		local reopen = act == "detail.reopenItem" or item.state ~= "OPEN"
		state.busy = true
		state.err = nil
		gh.close_item(item, reopen, function(err: string?)
			if not alive(state) then
				return
			end
			state.busy = false
			if err then
				state.err = err
				cx:toast("error", err)
			else
				state.err = nil
				cx:toast("success", (if reopen then "Reopened " else "Closed ") .. util.item_ref(item))
				fetch_detail(state, item)
				refresh_list(state, true)
			end
			cx:render()
		end)
	elseif act == "detail.merge" and type(value) == "string" then
		if value == "merge" or value == "squash" or value == "rebase" then
			state.pendingMerge = value
		end
	elseif act == "detail.cancelMerge" then
		state.pendingMerge = nil
	elseif act == "detail.confirmMerge" then
		if not item or state.busy or not state.pendingMerge then
			return
		end
		local method = state.pendingMerge
		state.busy = true
		state.err = nil
		gh.merge_pr(item, method, function(err: string?)
			if not alive(state) then
				return
			end
			state.busy = false
			if err then
				state.err = err
				cx:toast("error", err)
			else
				state.pendingMerge = nil
				state.err = nil
				cx:toast("success", "Merged " .. util.item_ref(item) .. " (" .. method .. ")")
				fetch_detail(state, item)
				refresh_list(state, true)
			end
			cx:render()
		end)
	elseif act == "detail.comment" then
		submit_comment(state)
	elseif act == "detail.setupWorktree" then
		if item then
			open_setup(state, item)
		end
	elseif act == "detail.openWorktree" then
		if item and type(state.detailWorktree) == "string" then
			local branch = if type(state.detailCheckout) == "table" and state.detailCheckout.branch ~= "" then state.detailCheckout.branch else (if item.headRefName and item.headRefName ~= "" then item.headRefName else util.derive_branch_name(item))
			open_existing_worktree(state, item, state.detailWorktree, branch)
		end
	elseif act == "detail.reviewWorktree" then
		launch_pr_review(state, item)
	elseif act == "detail.openCheckoutFiles" then
		if type(state.detailWorktree) == "string" then
			cx:open(state.detailWorktree)
		end
	elseif act == "detail.openPrUrl" then
		local pr = state.detailCheckoutPr
		local target = util.external_url(pr and pr.url)
		if target then
			cx:open(target)
		else
			cx:toast("error", "No GitHub PR URL to open.")
		end
	elseif act == "detail.checkoutAction" then
		if not item or state.busy or type(state.detailWorktree) ~= "string" or type(state.detailCheckout) ~= "table" then
			return
		end
		local st = state.detailCheckout
		local action = git.flow_for_state(st, { pr = state.detailCheckoutPr, canPr = util.repo_ok(item.repo) })
		if action.kind == "unavailable" then
			return
		end
		if action.kind == "view-pr" then
			local u = action.url or (state.detailCheckoutPr and state.detailCheckoutPr.url) or ""
			local target = util.external_url(u)
			if target then
				cx:open(target)
			else
				cx:toast("error", "No GitHub PR URL to open.")
			end
			return
		end
		state.busy = true
		state.err = nil
		local path = state.detailWorktree
		local gen = state.detailGen
		git.run_flow(item, path, st.branch, st, action, function(pr_url: string?, err: string?)
			if not alive(state) then
				return
			end
			state.busy = false
			if err then
				state.err = err
				cx:toast("error", err)
			else
				state.err = nil
				cx:toast("success", if pr_url then "PR created: " .. pr_url else "Checkout updated.")
				load_checkout(state, item, path, gen)
				refresh_list(state, true)
			end
			cx:render()
		end)
	elseif act == "settings.back" then
		state.mode = "list"
		state.focus = nil
		state.selectedKey = nil
		state.err = nil
		refresh_list(state, true)
	elseif act == "settings.save" then
		save_settings(state)
	elseif act == "settings.resetRoots" then
		state.settingsRootsText = table.concat(util.DEFAULT_CLONE_ROOTS, "\n")
		state.settingsSaved = false
	elseif act == "settings.clearRepos" then
		state.settingsReposText = ""
		state.settingsSaved = false
	elseif act == "settings.pickRepos" then
		open_picker(state)
	elseif act == "picker.back" then
		picker_back(state)
	elseif act == "picker.refresh" then
		state.pickerGen += 1
		local gen = state.pickerGen
		state.pickerLoading = true
		state.pickerError = nil
		cx:render()
		gh.list_user_repos(100, function(repos: any, err: string?)
			if not alive(state) or state.pickerGen ~= gen or state.mode ~= "picker" then
				return
			end
			state.pickerLoading = false
			if err then
				state.pickerError = err
			else
				state.pickerRepos = repos
				if not state.pickerSelected and repos[1] then
					state.pickerSelected = repos[1].repo
				end
			end
			cx:render()
		end)
	elseif act == "setup.back" then
		setup_back(state)
	elseif act == "setup.setBase" and type(value) == "string" then
		state.setupBase = value
		state.setupError = nil
	elseif act == "setup.fresh" then
		state.setupExisting = nil
		state.setupExistingBranch = nil
		state.setupError = nil
	elseif act == "setup.openExisting" then
		setup_open_existing(state)
	elseif act == "setup.create" then
		setup_create(state)
	elseif act == "setup.clone" then
		setup_clone(state)
	end
end

local function ends_with(id: string?, suffix: string): boolean
	return type(id) == "string" and #id >= #suffix and string.sub(id, -#suffix) == suffix
end

local function handle_event(state: State, ev: UiEvent, cx: BlockCx)
	if ev.ev == "change" and ends_with(ev.id, "repo") then
		local picked = if type(ev.value) == "string" then ev.value else ""
		if picked == "" then
			state.repoFilter = {}
		else
			state.repoFilter = { [picked] = true }
		end
		sync_selection(state)
		cx:render()
		return
	end
	if ev.ev == "change" and ends_with(ev.id, "sort") then
		if ev.value == "updated" or ev.value == "created" or ev.value == "repo" then
			state.filter.sort = ev.value
			persist_filter(state)
			sync_selection(state)
			cx:render()
		end
		return
	end
	if ev.ev == "change" and ends_with(ev.id, "stateFilter") then
		if type(ev.value) == "string" then
			state.filter.state = util.parse_filter_state(ev.value)
			persist_filter(state)
			state.selectedKey = nil
			refresh_list(state, false)
		end
		return
	end
	if ev.ev == "change" and ends_with(ev.id, "kindFilter") then
		local previous = state.filter.kind
		if ev.value == "all" or ev.value == "pr" or ev.value == "issue" or ev.value == "worktree" then
			state.filter.kind = ev.value
			persist_filter(state)
			state.selectedKey = nil
			if ev.value == "worktree" or previous == "worktree" then
				refresh_list(state, false)
			else
				sync_selection(state)
				cx:render()
			end
		end
		return
	end
	if ev.ev == "change" and ends_with(ev.id, "look") then
		if ev.value == "gui" or ev.value == "tui" then
			state.look = ev.value
			persist_look(state)
			cx:render()
		end
		return
	end
	if ev.ev == "change" and ends_with(ev.id, "group") then
		if type(ev.value) == "boolean" then
			state.filter.group = ev.value
			persist_filter(state)
			cx:render()
		end
		return
	end
	if ev.ev == "focus" and ev.id then
		local name = ID_FIELDS[ev.id]
		if name then
			state.focus = name
			cx:frame({ { "focus", ev.id } })
		end
		return
	end
	if (ev.ev == "action" or ev.ev == "select" or ev.ev == "activate") and state.focus then
		state.focus = nil
		cx:frame({ { "focus", tern.json.null } })
	end
	if (ev.ev == "select" or ev.ev == "activate") and ev.item then
		if state.mode == "list" and ev.id == "main.items" then
			local prefix = "main.items.i"
			if string.sub(ev.item, 1, #prefix) == prefix then
				local token = string.sub(ev.item, #prefix + 1)
				local it = find_item_by_token(state, token)
				if it then
					state.selectedKey = util.item_key(it)
					if ev.ev == "activate" then
						if it.kind == "worktree" then
							open_existing_worktree(state, it, it.path, it.branch)
						else
							open_detail(state, it)
						end
					end
				end
			end
		elseif state.mode == "picker" and ev.id == "main.items" then
			local prefix = "main.items.r"
			if string.sub(ev.item, 1, #prefix) == prefix then
				local token = string.sub(ev.item, #prefix + 1)
				for _, r in (state.pickerRepos or {}) do
					if util.repo_token(r.repo) == token then
						state.pickerSelected = r.repo
						toggle_repo(state, r.repo)
						break
					end
				end
			end
		end
		return
	end
	if ev.ev == "action" then
		handle_action(state, ev, cx)
	end
end

local function block_key(state: State, key: Key, cx: BlockCx): boolean?
	if state.focus then
		return handle_focus_key(state, key, cx)
	end
	if state.mode == "detail" then
		return handle_detail_key(state, key, cx)
	elseif state.mode == "settings" then
		return handle_settings_key(state, key, cx)
	elseif state.mode == "picker" then
		return handle_picker_key(state, key, cx)
	elseif state.mode == "setup" then
		return handle_setup_key(state, key, cx)
	end
	return handle_list_key(state, key, cx)
end

local def: BlockDef<State> = {
	init = function(cx: BlockCx, _args: { string }, saved: any): State
		local previous = running[cx.pane]
		if previous then
			retire(previous)
		end
		local repos, roots, filter, look, agentCommand = load_config()
		local state: State = {
			cx = cx,
			pane = cx.pane,
			retired = false,
			mode = "list",
			returnMode = "list",
			repos = repos,
			cloneRoots = roots,
			filter = filter,
			look = look,
			agentCommand = agentCommand,
			repoFilter = {},
			items = {},
			itemsLoading = false,
			itemsError = nil,
			itemsWarnings = {},
			listGen = 0,
			fetchedAt = nil,
			selectedKey = if type(saved) == "table" and type(saved.selectedKey) == "string" and saved.selectedKey ~= "" then saved.selectedKey else nil,
			query = "",
			focus = nil,
			detailItem = nil,
			detail = nil,
			detailLoading = false,
			detailError = nil,
			detailGen = 0,
			detailWorktree = nil,
			detailCloneRoot = nil,
			detailCheckout = nil,
			detailCheckoutPr = nil,
			detailCheckoutLoading = false,
			pendingApprove = false,
			pendingMerge = nil,
			comment = "",
			busy = false,
			err = nil,
			settingsReposText = "",
			settingsRootsText = "",
			settingsAgentText = "",
			settingsSaved = false,
			pickerRepos = nil,
			pickerLoading = false,
			pickerError = nil,
			pickerQuery = "",
			pickerSelected = nil,
			pickerReturn = "list",
			pickerGen = 0,
			setupItem = nil,
			setupReview = false,
			setupBranch = "",
			setupBase = "",
			setupBaseChoices = {},
			setupSkill = "",
			setupTarget = "",
			setupExisting = nil,
			setupExistingBranch = nil,
			setupCloneRoot = nil,
			setupScanning = false,
			setupBusy = false,
			setupError = nil,
			setupGen = 0,
			timer = nil,
		}
		running[cx.pane] = state
		cx:render()
		refresh_list(state, false)
		schedule_poll(state)
		return state
	end,

	title = function(state: State): string?
		if state.mode == "detail" and state.detailItem then
			return "Git Tasks · " .. util.item_ref(state.detailItem)
		elseif state.mode == "setup" and state.setupItem then
			return "Git Tasks · worktree " .. util.item_ref(state.setupItem)
		elseif state.mode == "settings" then
			return "Git Tasks · settings"
		elseif state.mode == "picker" then
			return "Git Tasks · repositories"
		end
		if state.itemsLoading and #(state.items or {}) == 0 then
			return "Git Tasks"
		end
		local n = #visible(state)
		if #state.repos == 0 then
			return "Git Tasks"
		end
		return "Git Tasks (" .. tostring(n) .. ")"
	end,

	view = function(state: State, cx: BlockCx): BlockView
		return views.render(state, cx)
	end,

	key = function(state: State, key: Key, cx: BlockCx): boolean?
		return block_key(state, key, cx)
	end,

	event = function(state: State, ev: UiEvent, cx: BlockCx)
		handle_event(state, ev, cx)
	end,

	save = function(state: State): any
		if state.selectedKey then
			return { selectedKey = state.selectedKey }
		end
		return {}
	end,

	unmount = function(state: State, _cx: BlockCx)
		retire(state)
	end,
}

-- Keep the configured agent wrapper when Tern reopens a chat after a daemon
-- restart or Reopen closed tab. Tern knows `omp`, not the wrapper around it.
tern.on("reopen", function(ev: any): string?
	local command = util.trim(tern.kv.get("agentCommand"))
	if command == "" or ev.agent ~= "omp" or ev.command == command then
		return nil
	end
	if ev.command == "omp" then
		return command
	end
	return nil
end)

tern.block.define("tasks", def)
