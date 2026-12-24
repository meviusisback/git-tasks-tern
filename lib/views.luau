-- Render functions for the `tasks` block. Pure: no processes or state edits.

local util = require("./util")
local git = require("./git")
local worktree = require("./worktree")
local difflib = require("./diff")

local ui = tern.ui
local views = {}

local STATE_OPTIONS = {
	{ value = "open", label = "Open" },
	{ value = "all", label = "All" },
	{ value = "closed", label = "Closed" },
	{ value = "changes", label = "Changes" },
}

local KIND_OPTIONS = {
	{ value = "all", label = "All" },
	{ value = "pr", label = "PRs" },
	{ value = "issue", label = "Issues" },
	{ value = "worktree", label = "Worktrees" },
}

local SORT_OPTIONS = {
	{ value = "updated", label = "Updated" },
	{ value = "created", label = "Newest" },
	{ value = "repo", label = "Repository" },
}

local function button(label: string, act: string, props: { [string]: any }?): Node
	local p: { [string]: any } = {}
	if props then
		for k, v in props do
			p[k] = v
		end
	end
	p.actions = { click = act }
	if p.basis == nil then
		p.basis = "content"
	end
	if p.shrink == nil then
		p.shrink = 0
	end
	local node = ui.button(label, p)
	return node
end

local function with_key(node: Node, key: string): Node
	local p: { [string]: any } = node.p or {}
	p.key = key
	node.p = p
	return node
end

local function worktree_name(item: any): string
	local name = item and (item.displayName or (item.meta and item.meta.displayName))
	if type(name) == "string" and name ~= "" then
		return worktree.safe_text(name, 80)
	end
	local fallback = item and (item.branch or item.title)
	if type(fallback) == "string" and fallback ~= "" then
		return worktree.safe_text(fallback, 80)
	end
	return "worktree"
end

local function worktree_prompt(item: any): any
	local meta = if type(item) == "table" then item.meta else nil
	if type(meta) ~= "table" and type(item) == "table" and item.prNumber then
		meta = {
			prNumber = item.prNumber,
			prState = item.prState,
			cleanupDismissedKey = item.cleanupDismissedKey,
		}
	end
	return worktree.cleanup_prompt(meta)
end

local function worktree_pr_badge(item: any): (string?, string?)
	local meta = if type(item) == "table" then item.meta else nil
	local n = tonumber((meta and meta.prNumber) or (item and item.prNumber))
	local st = string.upper(tostring((meta and meta.prState) or (item and item.prState) or ""))
	if not n or st == "" then
		return nil, nil
	end
	local tone = if st == "OPEN" then "accent" elseif st == "MERGED" then "success" else "muted"
	return "PR #" .. tostring(n) .. " " .. string.lower(st), tone
end

local function repo_filter_list(state: any): { string }?
	local out: { string } = {}
	if type(state.repoFilter) == "table" then
		for _, r in state.repos do
			if state.repoFilter[r] then
				table.insert(out, r)
			end
		end
	end
	if #out == 0 then
		return nil
	end
	return out
end

function views.visible(state: any): { any }
	local filtered = util.filter_items(state.items or {}, {
		state = state.filter.state,
		kind = state.filter.kind,
		repos = repo_filter_list(state),
		query = state.query,
	})
	return util.sort_items(filtered, state.filter.sort)
end

local function state_spans(item: any): { any }
	local spans: { any } = {}
	local tone = if item.isDraft then "muted" elseif item.state == "OPEN" then "accent" elseif item.state == "MERGED" then "info" else "muted"
	table.insert(spans, ui.span(util.state_text(item), tone))
	local rd = string.upper(tostring(item.reviewDecision or ""))
	if rd == "CHANGES_REQUESTED" then
		table.insert(spans, "  ")
		table.insert(spans, ui.span("changes", "error"))
	elseif rd == "APPROVED" then
		table.insert(spans, "  ")
		table.insert(spans, ui.span("approved", "success"))
	elseif rd == "REVIEW_REQUIRED" then
		table.insert(spans, "  ")
		table.insert(spans, ui.span("review", "muted"))
	end
	local age = util.fmt_age(item.updatedAt)
	if age ~= "" then
		table.insert(spans, "  ")
		table.insert(spans, ui.span(age, "muted"))
	end
	return spans
end

local function row_node(item: any, grouped: bool?): Node
	local label: { any } = {}
	if item.kind == "worktree" then
		table.insert(label, ui.span("worktree  ", "muted"))
		table.insert(label, ui.span(worktree_name(item), "strong"))
	else
		local cs = util.check_summary(item)
		if cs.tone ~= "none" then
			local ct = if cs.tone == "ok" then "success" elseif cs.tone == "fail" then "error" else "warning"
			table.insert(label, ui.span("● ", ct))
		end
		if item.isDraft then
			table.insert(label, ui.span("draft ", "muted"))
		end
		local safe_title = worktree.safe_text(item.title, 300)
		table.insert(label, ui.span(if safe_title ~= "" then safe_title else "(untitled)", "strong"))
	end

	local detail: { any } = {}
	if item.kind == "worktree" then
		local branch = worktree.safe_text(item.branch, 200)
		local path = worktree.safe_text(item.path, 500)
		local text = if branch ~= "" and branch ~= worktree_name(item) then branch .. "  " .. path else path
		table.insert(detail, ui.span(text, "muted"))
	else
		local ref = if grouped then "#" .. tostring(item.number or 0) else worktree.safe_text(util.item_ref(item), 300)
		local author = worktree.safe_text(item.author, 100)
		table.insert(detail, ui.span(ref .. "  @" .. (if author ~= "" then author else "?"), "muted"))
		local labels = worktree.safe_text(util.labels_text(item.labels), 300)
		if labels ~= "" then
			table.insert(detail, ui.span("  " .. labels, "muted"))
		end
	end

	local value: { any }
	if item.kind == "worktree" then
		local prompt = worktree_prompt(item)
		if prompt then
			value = { ui.span(prompt.label, if prompt.highlight then "warning strong" else "info strong") }
		else
			local badge, tone = worktree_pr_badge(item)
			if badge then
				value = { ui.span(badge, tone) }
			else
				value = { ui.span("open", "muted") }
			end
		end
	else
		value = state_spans(item)
	end

	local icon = if item.kind == "pr" then "merge" elseif item.kind == "worktree" then "branch" else "inbox"
	local tone = if item.kind == "pr" then "accent" elseif item.kind == "worktree" then "info" else nil
	return ui.node("item", {
		key = "i" .. util.item_token(item),
		label = label,
		detail = detail,
		value = value,
		icon = icon,
		tone = tone,
	})
end

local function filter_select(key: string, label: string, value: string, options: { { value: string, label: string } }): Node
	return with_key(ui.node("select", {
		variant = "field",
		size = "sm",
		label = label,
		value = value,
		options = options,
		basis = "content",
		shrink = 0,
	}), key)
end

local function list_problem_view(problem: any, state: any): Node
	local heads = {
		missing = "GitHub CLI not found",
		auth = "GitHub CLI not signed in",
		rate_limit = "GitHub API rate limit reached",
		failed = "Could not load tasks",
	}
	local help = {
		missing = "Install the GitHub CLI (gh) on this machine and sign in, then press r.",
		auth = "Run `gh auth login` in a shell on this machine, then press r.",
		rate_limit = "Auto-refresh waits for the limit to reset; press r to try now.",
		failed = "Press r to try again.",
	}
	local kind = tostring(problem.kind or "failed")
	local children: { Node } = {
		ui.md(tostring(problem.text or "Could not load tasks.") .. " " .. (help[kind] or ""), { run = false }),
	}
	if problem.detail and problem.detail ~= "" then
		table.insert(children, ui.code(tostring(problem.detail)))
	end
	local buttons: { Node } = {
		button("Retry", "refresh", { variant = "primary", size = "sm", icon = "repeat" }),
		button("Repositories", "openSettings", { size = "sm", icon = "folder" }),
	}
	table.insert(children, ui.row(buttons))
	return ui.card({ ui.span(heads[kind] or "Git Tasks", "strong") }, children, { tone = "error" })
end

local function list_dock(state: any): Node
	local visible = views.visible(state)
	local total_open = 0
	for _, it in (state.items or {}) do
		if it.kind ~= "worktree" and it.state == "OPEN" then
			total_open += 1
		end
	end
	local status: { any } = { ui.span(#visible .. " shown", "strong") }
	if state.filter.kind ~= "worktree" then
		table.insert(status, "  ")
		table.insert(status, ui.span(tostring(total_open) .. " open", "muted"))
	end
	table.insert(status, "  ")
	table.insert(status, ui.span(#state.repos .. " repos", "muted"))
	if state.fetchedAt then
		table.insert(status, "  ")
		table.insert(status, ui.span("updated " .. os.date("%H:%M", state.fetchedAt), "muted"))
	end
	local lines: { Node } = { ui.text(status) }
	if state.itemsError and #(state.items or {}) > 0 then
		table.insert(lines, ui.text({
			ui.span(tostring(state.itemsError.text or "Refresh failed"), "warning"),
			ui.span("  showing the last list", "muted"),
		}))
	end
	local warnings = state.itemsWarnings or {}
	if #warnings > 0 then
		local first = worktree.safe_text(warnings[1], 300)
		if #first > 150 then
			first = string.sub(first, 1, 147) .. "…"
		end
		local more = if #warnings > 1 then "  (+" .. tostring(#warnings - 1) .. " more)" else ""
		table.insert(lines, ui.text({ ui.span("! " .. first .. more, "warning") }))
	end
	table.insert(lines, ui.text({
		ui.span("↑↓ move  ⏎ open  / search  r refresh  n new worktree  f state  t kind  w worktree  , settings", "dim"),
	}))
	return ui.col({ ui.lines(lines) })
end

-- Cuts `s` to at most `max` characters (UTF-8 aware), ending in an ellipsis.
local function fit_text(s: string, max: number): string
	if max <= 1 then
		return "…"
	end
	local len = utf8.len(s)
	if not len then
		if #s <= max then
			return s
		end
		return string.sub(s, 1, max - 1) .. "…"
	end
	if len <= max then
		return s
	end
	local cut = utf8.offset(s, max)
	if not cut then
		return s
	end
	return string.sub(s, 1, cut - 1) .. "…"
end

local function shrink_text(spans: { any }): Node
	local n = ui.text(spans)
	local p: { [string]: any } = n.p or {}
	p.shrink = 1
	p.min = 0
	n.p = p
	return n
end

-- Chat-style GUI rendering of one item: a card with badges, author avatar,
-- and a stable motionKey so the feed glides when filters change.
local function gui_card(item: any, selected: boolean, cols: number): Node
	local token = util.item_token(item)
	local is_pr = item.kind == "pr"
	local is_wt = item.kind == "worktree"
	local full_title = if is_wt then worktree_name(item) else (if worktree.safe_text(item.title, 300) ~= "" then worktree.safe_text(item.title, 300) else "(untitled)")
	-- The card head is one unwrapped line: fit it to the pane so the text
	-- ends in an ellipsis instead of being clipped by the card edge.
	local title = fit_text(full_title, math.max(12, cols - 8))

	-- Chips are packed greedily into as few rows as the pane allows, so a
	-- wide card reads as one line and pills only move down when space runs out.
	local entries: { { node: Node, width: number } } = {}
	local function chip(node: Node, width: number)
		table.insert(entries, { node = node, width = width })
	end
	local function chip_badge(label: string, tone: string?)
		-- Pill padding and border cost roughly three cells.
		chip(ui.badge(label, tone), (utf8.len(label) or #label) + 3)
	end
	if is_wt then
		chip_badge("worktree", "info")
		local branch = worktree.safe_text(item.branch, 200)
		if branch ~= "" and branch ~= worktree_name(item) then
			chip_badge(branch, "neutral")
		end
		local pr_badge, pr_tone = worktree_pr_badge(item)
		if pr_badge then
			chip_badge(pr_badge, pr_tone)
		else
			chip_badge("open", "success")
		end
	else
		local ref = util.item_ref(item)
		if cols < 46 then
			local slash = string.find(ref, "/", 1, true)
			if slash then
				ref = string.sub(ref, slash + 1)
			end
		end
		chip_badge(ref)
		local st = util.state_text(item)
		local st_tone = if item.isDraft then "muted" elseif st == "open" then "accent" elseif st == "merged" then "info" else "muted"
		chip_badge(st, st_tone)
		local rl = util.review_label(item.reviewDecision)
		if rl ~= "" then
			local rl_tone = if rl == "approved" then "success" elseif rl == "changes requested" then "error" else "warning"
			chip_badge(rl, rl_tone)
		end
		local cs = util.check_summary(item)
		if cs.tone ~= "none" then
			local ct = if cs.tone == "ok" then "success" elseif cs.tone == "fail" then "error" else "pending"
			chip_badge(cs.label, ct)
		end
	end
	local author = tostring(item.author or "")
	local age = util.fmt_age(item.updatedAt)
	if author ~= "" then
		local who = "@" .. author
		if age ~= "" then
			who = who .. " · " .. age
		end
		chip(ui.node("row", { key = "who", gap = "xs", align = "center" }, {
			ui.node("avatar", { text = author, seed = author, size = "xs", title = "@" .. author }),
			shrink_text({ ui.span(who, "muted") }),
		}), 3 + 1 + (utf8.len(who) or #who))
	elseif age ~= "" then
		chip(shrink_text({ ui.span(age, "muted") }), utf8.len(age) or #age)
	end
	if is_wt then
		local p = worktree.safe_text(item.path, 500)
		if p ~= "" then
			chip(shrink_text({ ui.span(p, "muted") }), utf8.len(p) or #p)
		end
	end
	if type(item.labels) == "table" and #item.labels > 0 then
		for i, lab in item.labels do
			if i > 3 then
				break
			end
			local safe_lab = worktree.safe_text(if type(lab) == "table" then (lab.name or "") else lab, 100)
			if safe_lab ~= "" then
				chip_badge(safe_lab, "neutral")
			end
		end
		if #item.labels > 3 then
			local more = "+" .. tostring(#item.labels - 3)
			chip(ui.text({ ui.span(more, "muted") }), #more)
		end
	end

	local children: { Node } = {}
	local budget = math.max(12, cols - 8)
	local current: { Node } = {}
	local used = 0
	local function flush()
		if #current == 0 then
			return
		end
		table.insert(children, ui.node("row", { key = "chips" .. tostring(#children), gap = "xs", align = "center" }, current))
		current = {}
		used = 0
	end
	for _, e in entries do
		local need = e.width + (if #current > 0 then 1 else 0)
		if #current > 0 and used + need > budget then
			flush()
			need = e.width
		end
		table.insert(current, e.node)
		used += need
	end
	flush()
	if is_wt then
		local wt_actions: { Node } = {
			button("View diff", "wt.diff:" .. token, { size = "sm", icon = "diff", keys = { "d" } }),
		}
		table.insert(children, with_key(ui.node("row", { gap = "xs", align = "center" }, wt_actions), "wtdiff"))
		local prompt = worktree_prompt(item)
		if prompt then
			local row_children: { Node } = {
				ui.text({ ui.span(prompt.message, if prompt.highlight then "warning strong" else "info strong") }),
				button("Clean up worktree", "wt.cleanup:" .. token, { size = "sm", variant = if prompt.highlight then "primary" else "default" }),
				button("Keep", "wt.keep:" .. token, { size = "sm" }),
			}
			table.insert(children, with_key(ui.node("row", { gap = "xs", align = "center" }, row_children), "wtprompt"))
		end
	end

	local card = with_key(ui.card({ ui.span(title, "strong") }, children, {
		icon = if is_pr then "merge" elseif is_wt then "branch" else "inbox",
		title = full_title,
		tone = if selected then "accent" else nil,
		motionKey = token,
		grow = 1,
		actions = { click = "open:" .. token },
	}), "i" .. token)
	return ui.node("row", { key = "wrap" .. token, grow = 1 }, { card })
end

local function gui_header(state: any, actions: { Node }?): Node
	local open = 0
	for _, it in (state.items or {}) do
		if it.kind ~= "worktree" and it.state == "OPEN" then
			open += 1
		end
	end
	local children: { Node } = {
		ui.node("avatar", { variant = "square", icon = "list", seed = "git-tasks", size = "lg", title = "Git Tasks" }),
		ui.text({ ui.span("Git Tasks", "strong"), ui.span("  " .. tostring(#state.repos) .. if #state.repos == 1 then " repo" else " repos", "muted") }),
		ui.badge(tostring(open) .. " open", if open > 0 then "accent" else "muted"),
		-- An empty growing row pushes the primary actions to the right.
		ui.node("row", { grow = 1 }),
	}
	if actions and #actions > 0 then
		table.insert(children, ui.node("row", {
			key = "headerActions",
			gap = "xs",
			align = "center",
			wrap = true,
			justify = "end",
			basis = "content",
			shrink = 0,
		}, actions))
	end
	return ui.node("row", { key = "guihead", gap = "sm", align = "center", wrap = true }, children)
end

local function gui_feed(state: any, cols: number): Node
	local visible = views.visible(state)
	local cards: { Node } = {}
	if #visible == 0 then
		local msg = if state.filter.kind == "worktree"
			then "No local worktrees found under your clone folders."
			else "Nothing matches. Adjust the filters or add repositories."
		table.insert(cards, with_key(ui.text({ ui.span(msg, "muted") }), "empty"))
	else
		for _, it in visible do
			table.insert(cards, gui_card(it, util.item_key(it) == state.selectedKey, cols))
		end
	end
	return ui.node("col", {
		key = "feed",
		transition = "layout",
		transitionMs = 280,
		gap = "sm",
		align = "stretch",
	}, cards)
end

local function worktree_action_bar(item: any): Node?
	if not item or item.kind ~= "worktree" then
		return nil
	end
	local token = util.item_token(item)
	local meta = if type(item.meta) == "table" then item.meta else {}
	local prompt = worktree_prompt(item)
	local children: { Node } = {}
	if prompt then
		table.insert(children, ui.text({ ui.span(prompt.message, if prompt.highlight then "warning strong" else "info strong") }))
		table.insert(children, ui.row({
			button("Clean up worktree", "wt.cleanup:" .. token, { size = "sm", variant = if prompt.highlight then "primary" else "default" }),
			button("Keep", "wt.keep:" .. token, { size = "sm" }),
		}))
	end
	local actions: { Node } = {
		button("View diff", "wt.diff:" .. token, { size = "sm", icon = "diff", keys = { "d" } }),
		button("Rename", "wt.rename:" .. token, { size = "sm" }),
	}
	if meta.nameSource == "manual" or item.nameSource == "manual" then
		table.insert(actions, button("Reset to auto", "wt.resetName:" .. token, { size = "sm" }))
	end
	if not prompt then
		table.insert(actions, button("Clean up worktree", "wt.cleanup:" .. token, { size = "sm" }))
	end
	table.insert(children, ui.row(actions))
	local head: { any } = {
		ui.span("Selected worktree: ", "muted"),
		ui.span(worktree_name(item), "strong"),
	}
	local branch = worktree.safe_text(item.branch, 200)
	if branch ~= "" and branch ~= worktree_name(item) then
		table.insert(head, ui.span("  " .. branch, "muted"))
	end
	return with_key(ui.card(head, children, {
		icon = "branch",
		tone = if prompt and prompt.highlight then "warning" else nil,
	}), "wtactions")
end

function views.list(state: any, cx: BlockCx): BlockView
	if #state.repos == 0 then
		local children: { Node } = {
			ui.md("Pick the repositories to follow. Git Tasks reads issues and pull requests through the GitHub CLI (`gh`), like a local Orca-style Tasks view."),
			ui.node("row", { gap = "sm", align = "center", wrap = true }, {
				button("Choose repositories", "openSettings", { variant = "primary", size = "sm", icon = "folder" }),
				button("Pick from GitHub", "openPicker", { size = "sm", icon = "search" }),
				button("New worktree", "newWorktree", { size = "sm", icon = "branch", keys = { "n" } }),
			}),
		}
		return {
			main = ui.col({
				ui.card({ ui.span("No repositories selected", "strong") }, children, { icon = "list" }),
			}),
			dock = ui.col({
				ui.text({ ui.span("Choose or pick repositories to start following issues and PRs.", "dim") }),
			}),
		}
	end

	local main_children: { Node } = {}

	-- Search field is the first direct child so its node id is `main.query`.
	table.insert(main_children, ui.node("input", {
		key = "query",
		text = state.query,
		placeholder = "Search issues and PRs…",
		icon = "search",
	}))

	-- Filters live in this row; primary actions sit in the GUI header (or a
	-- separate wrapping row in TUI) so they never crush the selects.
	local primary_actions: { Node } = {}
	table.insert(primary_actions, button("New worktree", "newWorktree", {
		size = "sm",
		icon = "branch",
		variant = if state.filter.kind == "worktree" then "primary" else "default",
		keys = { "n" },
		title = "Create a new git worktree",
		basis = "content",
		shrink = 0,
	}))
	table.insert(primary_actions, button("", "refresh", { size = "sm", icon = "repeat", variant = "quiet", title = "Refresh", keys = { "r" }, basis = "content", shrink = 0 }))
	table.insert(primary_actions, button("", "openSettings", { size = "sm", icon = "sliders", variant = "quiet", title = "Settings", basis = "content", shrink = 0 }))
	local controls: { Node } = {
		filter_select("stateFilter", "Queue", state.filter.state, STATE_OPTIONS),
		filter_select("kindFilter", "Type", state.filter.kind, KIND_OPTIONS),
	}
	if #state.repos > 1 then
		local current_repo = ""
		if type(state.repoFilter) == "table" then
			for _, repo in state.repos do
				if state.repoFilter[repo] then
					current_repo = repo
					break
				end
			end
		end
		local repo_options: { any } = {
			{ value = "", label = "All repos", detail = tostring(#state.repos) .. " repos" },
		}
		for _, repo in state.repos do
			local safe_repo = worktree.safe_text(repo, 200)
			table.insert(repo_options, { value = safe_repo, label = safe_repo })
		end
		table.insert(controls, with_key(ui.node("select", {
			variant = "field",
			size = "sm",
			label = "Repo",
			value = current_repo,
			options = repo_options,
			placeholder = "All repos",
			basis = "content",
			shrink = 0,
		}), "repo"))
	end
	table.insert(controls, with_key(ui.node("select", {
		variant = "field",
		size = "sm",
		label = "Sort",
		value = state.filter.sort,
		options = SORT_OPTIONS,
		basis = "content",
		shrink = 0,
	}), "sort"))
	table.insert(controls, ui.node("switch", {
		key = "group",
		variant = "compact",
		label = "Group",
		title = "Group by repository",
		on = state.filter.group,
		basis = "content",
		shrink = 0,
	}))
	table.insert(main_children, with_key(ui.node("row", {
		key = "controls",
		gap = "sm",
		align = "center",
		wrap = true,
	}, controls), "controls"))
	if state.look == "tui" then
		table.insert(main_children, with_key(ui.node("row", {
			key = "listActions",
			gap = "xs",
			align = "center",
			wrap = true,
		}, primary_actions), "listActions"))
	end

	local visible_now = views.visible(state)
	for _, it in visible_now do
		if it.kind == "worktree" and util.item_key(it) == state.selectedKey then
			local bar = worktree_action_bar(it)
			if bar then
				table.insert(main_children, bar)
			end
			break
		end
	end

	if state.look == "gui" then
		table.insert(main_children, 1, gui_header(state, primary_actions))
		if state.itemsError and #(state.items or {}) == 0 then
			table.insert(main_children, with_key(list_problem_view(state.itemsError, state), "problem"))
		else
			table.insert(main_children, gui_feed(state, cx.cols))
		end
		return {
			main = ui.col(main_children),
			dock = list_dock(state),
		}
	end

	if #state.repos > 0 then
		local visible = views.visible(state)
		if state.itemsError and #(state.items or {}) == 0 then
			table.insert(main_children, with_key(list_problem_view(state.itemsError, state), "problem"))
		elseif state.itemsError and state.filter.kind ~= "worktree" and #(state.items or {}) == 0 then
			table.insert(main_children, with_key(list_problem_view(state.itemsError, state), "problem"))
		else
			local rows: { Node } = {}
			if #visible == 0 then
				if state.filter.kind == "worktree" then
					table.insert(rows, with_key(ui.text({
						ui.span("No local worktrees found under your clone folders.", "muted"),
					}), "emptywt"))
				else
					table.insert(rows, with_key(ui.text({
						ui.span("Nothing matches. Adjust the filters or add repositories.", "muted"),
					}), "empty"))
				end
			elseif state.filter.group then
				local order: { string } = {}
				local buckets: { [string]: { any } } = {}
				for _, it in visible do
					if not buckets[it.repo] then
						buckets[it.repo] = {}
						table.insert(order, it.repo)
					end
					table.insert(buckets[it.repo], it)
				end
				for _, repo in order do
					table.insert(rows, ui.node("item", {
						key = "g" .. util.repo_token(repo),
						role = "group-head",
						label = { ui.span(repo, "strong") },
						value = { ui.span(tostring(#buckets[repo]) .. (if #buckets[repo] == 1 then " item" else " items"), "muted") },
						disabled = true,
					}))
					for _, it in buckets[repo] do
						table.insert(rows, row_node(it, true))
					end
				end
			else
				for _, it in visible do
					table.insert(rows, row_node(it, false))
				end
			end

			local selected_item: any = nil
			for _, it in (state.items or {}) do
				if util.item_key(it) == state.selectedKey then
					selected_item = it
					break
				end
			end
			local selected_id: string? = nil
			if selected_item then
				for _, it in visible do
					if util.item_key(it) == util.item_key(selected_item) then
						selected_id = "main.items.i" .. util.item_token(selected_item)
						break
					end
				end
			end

			local lines = math.max(4, math.floor((cx.rows - 6) * 0.72))
			local list_node = ui.node("list", {
				key = "items",
				selected = selected_id,
				filter = state.query,
				empty = { ui.span("Nothing matches. Adjust the filters or add repositories.", "muted") },
				max = { lines = lines },
			}, rows)
			table.insert(main_children, list_node)
		end
	end

	return {
		main = ui.col(main_children),
		dock = list_dock(state),
	}
end

local function detail_labels(detail: any, item: any): { string }
	if type(detail) == "table" and type(detail.labels) == "table" then
		return detail.labels
	end
	if type(item) == "table" and type(item.labels) == "table" then
		return item.labels
	end
	return {}
end

local function string_list(list: any, empty_text: string): string
	if type(list) ~= "table" or #list == 0 then
		return empty_text
	end
	local parts: { string } = {}
	for _, v in list do
		local t = worktree.safe_text(v, 120)
		if t ~= "" then
			table.insert(parts, t)
		end
	end
	return if #parts > 0 then table.concat(parts, ", ") else empty_text
end

local function detail_header(state: any, item: any): Node
	local detail = state.detail
	local raw_title = if type(detail) == "table" and type(detail.title) == "string" and detail.title ~= "" then detail.title else item.title
	local title = worktree.safe_text(raw_title, 300)
	local is_draft = item.isDraft or (type(detail) == "table" and detail.isDraft)
	local raw_state = if type(detail) == "table" and type(detail.state) == "string" and detail.state ~= "" then detail.state else item.state
	local state_label = if is_draft then "draft" else string.lower(worktree.safe_text(raw_state, 20))
	local state_tone = if is_draft then "muted" elseif string.upper(state_label) == "OPEN" then "accent" elseif string.upper(state_label) == "MERGED" then "info" else "muted"
	local kind_label = if item.kind == "pr" then "Pull request" else "Issue"
	local ref = worktree.safe_text(util.item_ref(item), 300)

	local head_spans: { any } = {
		ui.span(kind_label, "muted"),
		" ",
		ui.span(ref, "accent strong"),
		"  ",
		ui.span(state_label, state_tone),
	}
	if item.kind == "pr" then
		local rl = util.review_label((if type(detail) == "table" then detail.reviewDecision else nil) or item.reviewDecision)
		if rl ~= "" then
			table.insert(head_spans, "  ")
			table.insert(head_spans, ui.span(rl, "muted"))
		end
	end

	local buttons: { Node } = {}
	table.insert(buttons, button("Back", "detail.back", { size = "sm", icon = "arrow-left" }))
	local open_pr = item.kind == "pr" and item.state == "OPEN"
	local has_worktree = type(state.detailWorktree) == "string"
	if state.detailWorktree == nil then
		table.insert(buttons, ui.button("Checking worktree…", { size = "sm", icon = "branch", disabled = true }))
	elseif has_worktree then
		table.insert(buttons, button("Go to worktree", "detail.openWorktree", { size = "sm", icon = "branch", variant = if open_pr then "default" else "primary" }))
		table.insert(buttons, button("View diff", "detail.diff", { size = "sm", icon = "diff", keys = { "d" } }))
	else
		table.insert(buttons, button("Start worktree", "detail.setupWorktree", { size = "sm", icon = "branch", variant = "primary" }))
	end
	if open_pr then
		table.insert(buttons, button("PR review", "detail.reviewWorktree", { size = "sm", icon = "message", variant = if has_worktree then "primary" else "default" }))
	end
	if item.state == "OPEN" then
		table.insert(buttons, button("Close", "detail.closeItem", { size = "sm", variant = "danger", disabled = state.busy }))
	else
		table.insert(buttons, button("Reopen", "detail.reopenItem", { size = "sm", disabled = state.busy }))
	end
	if item.kind == "pr" and item.state == "OPEN" then
		if state.pendingApprove then
			table.insert(buttons, button("Confirm approve", "detail.approve", { size = "sm", variant = "primary", disabled = state.busy }))
			table.insert(buttons, button("Cancel", "detail.cancelApprove", { size = "sm" }))
		else
			table.insert(buttons, button("Approve", "detail.requestApprove", { size = "sm", disabled = state.busy }))
		end
	end
	table.insert(buttons, button("Copy checkout command", "detail.copyCheckout", { size = "sm", icon = "copy" }))
	table.insert(buttons, button("Open on GitHub", "detail.openGitHub", { size = "sm", icon = "open" }))
	table.insert(buttons, button("Reload", "detail.reload", { size = "sm", icon = "repeat", disabled = state.detailLoading }))

	local action_rows: { Node } = {}
	local row_one: { Node } = {}
	local row_two: { Node } = {}
	for i, btn in buttons do
		if i <= 4 then
			table.insert(row_one, btn)
		else
			table.insert(row_two, btn)
		end
	end
	table.insert(action_rows, ui.node("row", { gap = "sm", align = "center", wrap = true }, row_one))
	if #row_two > 0 then
		table.insert(action_rows, ui.node("row", { gap = "sm", align = "center", wrap = true }, row_two))
	end
	local children: { Node } = {
		with_key(ui.text({ ui.span(if title ~= "" then title else "(untitled)", "strong") }), "title"),
	}
	for _, n in action_rows do
		table.insert(children, n)
	end
	if state.busy then
		table.insert(children, ui.text({ ui.span("Working…", "muted") }))
	end
	if state.err and state.err ~= "" then
		table.insert(children, with_key(ui.text({ ui.span(worktree.safe_text(state.err, 500), "error") }), "err"))
	end
	return ui.card(head_spans, children, { icon = if item.kind == "pr" then "merge" else "inbox" })
end

local function detail_info(state: any, item: any): Node
	local detail = if type(state.detail) == "table" then state.detail else {}
	local labels = detail_labels(detail, item)
	local author = if detail.author and detail.author ~= "" then detail.author else item.author
	local created = if detail.createdAt and detail.createdAt ~= "" then detail.createdAt else item.createdAt
	local updated = if detail.updatedAt and detail.updatedAt ~= "" then detail.updatedAt else item.updatedAt
	local safe_repo = worktree.safe_text(item.repo, 200)
	local safe_author = worktree.safe_text(author, 100)
	local safe_created = worktree.safe_text(created, 40)
	local safe_updated = worktree.safe_text(updated, 40)
	local kv: { any } = {
		{ { "Repository" }, { ui.span(if safe_repo ~= "" then safe_repo else "—") } },
		{ { "Type" }, { ui.span(if item.kind == "pr" then "Pull request" else "Issue") } },
		{ { "Author" }, { ui.span(if safe_author ~= "" then safe_author else "—") } },
		{ { "Created" }, { ui.span(if safe_created ~= "" then safe_created else "—") } },
		{ { "Updated" }, { ui.span(if safe_updated ~= "" then safe_updated else "—") } },
	}
	local safe_head = worktree.safe_text(detail.headRefName, 200)
	local safe_base = worktree.safe_text(detail.baseRefName, 200)
	if safe_head ~= "" or safe_base ~= "" then
		local branch = ""
		if safe_head ~= "" then
			branch = safe_head
		end
		if safe_base ~= "" then
			branch = (if branch ~= "" then branch .. " → " else "") .. safe_base
		end
		table.insert(kv, { { "Branch" }, { ui.span(branch) } })
	end
	local safe_mergeable = worktree.safe_text(detail.mergeable, 20)
	if safe_mergeable ~= "" and string.upper(safe_mergeable) ~= "UNKNOWN" then
		table.insert(kv, { { "Mergeable" }, { ui.span(string.lower(safe_mergeable)) } })
	end
	table.insert(kv, { { "Labels" }, { ui.span(string_list(labels, "None"), if #labels == 0 then "muted" else "strong") } })
	table.insert(kv, { { "Assignees" }, { ui.span(string_list(detail.assignees, "No one assigned"), if type(detail.assignees) ~= "table" or #detail.assignees == 0 then "muted" else "strong") } })
	table.insert(kv, { { "Reviewers" }, { ui.span(string_list(detail.reviewers, "No reviewers"), if type(detail.reviewers) ~= "table" or #detail.reviewers == 0 then "muted" else "strong") } })

	local checks = if type(detail.checks) == "table" then detail.checks else {}
	local children: { Node } = { ui.kv(kv) }
	if #labels > 0 then
		local badges: { Node } = {}
		for _, l in labels do
			local safe_l = worktree.safe_text(l, 100)
			if safe_l ~= "" then
				table.insert(badges, ui.badge(safe_l, "neutral"))
			end
		end
		table.insert(children, ui.row(badges))
	end
	if #checks > 0 then
		local badges: { Node } = {}
		for _, c in checks do
			local conclusion = string.upper(worktree.safe_text(c.conclusion or c.state or c.status or "pending", 40))
			local tone = if conclusion == "SUCCESS" or conclusion == "NEUTRAL" or conclusion == "SKIPPED" then "success" elseif conclusion == "FAILURE" or conclusion == "ERROR" or conclusion == "TIMED_OUT" then "error" else "pending"
			local cname = worktree.safe_text(c.name or "check", 100)
			table.insert(badges, ui.badge((if cname ~= "" then cname else "check") .. " · " .. string.lower(conclusion), tone))
		end
		table.insert(children, ui.text({ ui.span("Checks", "muted strong") }))
		table.insert(children, ui.row(badges))
	end
	if #checks == 0 then
		table.insert(children, ui.text({ ui.span("No checks reported yet", "muted") }))
	end
	return ui.card({ ui.span("Details", "strong") }, children, { icon = "info" })
end

local function detail_merge(state: any, item: any): Node?
	if not (item.kind == "pr" and item.state == "OPEN") then
		return nil
	end
	local children: { Node } = {}
	if state.pendingMerge and state.pendingMerge ~= "" then
		table.insert(children, ui.text({
			ui.span("Merge this PR (" .. tostring(state.pendingMerge) .. ")? This cannot be undone. ", "strong"),
		}))
		table.insert(children, ui.node("row", { gap = "sm", align = "center", wrap = true }, {
			button("Confirm merge", "detail.confirmMerge", { variant = "primary", size = "sm", disabled = state.busy }),
			button("Cancel", "detail.cancelMerge", { size = "sm" }),
		}))
	else
		table.insert(children, ui.text({ ui.span("Choose a merge method:", "muted") }))
		table.insert(children, ui.node("row", { gap = "sm", align = "center", wrap = true }, {
			button("Merge commit", "detail.merge=merge", { size = "sm", icon = "merge", disabled = state.busy }),
			button("Squash", "detail.merge=squash", { size = "sm", icon = "merge", disabled = state.busy }),
			button("Rebase", "detail.merge=rebase", { size = "sm", icon = "rebase", disabled = state.busy }),
		}))
	end
	return ui.card({ ui.span("Merge", "strong") }, children, { icon = "merge" })
end

local function detail_checkout(state: any, item: any): Node?
	local path = state.detailWorktree
	if type(path) ~= "string" then
		return nil
	end
	local safe_path = worktree.safe_text(path, 500)
	local children: { Node } = {
		ui.text({ ui.span("Worktree: ", "muted"), ui.span(safe_path, "muted") }),
	}
	if state.detailCheckoutLoading or state.detailCheckout == nil then
		table.insert(children, ui.text({ ui.span("Checking checkout…", "muted") }))
	else
		local st = state.detailCheckout
		if st.error and st.error ~= "" then
			table.insert(children, ui.text({ ui.span(tostring(st.error), "warning") }))
		end
		if not st.isGit then
			table.insert(children, ui.text({ ui.span(if st.exists then "Not a git checkout" else "Worktree folder not found", "warning") }))
		else
			local action = git.flow_for_state(st, { pr = state.detailCheckoutPr, canPr = util.repo_ok(item.repo) })
			local info: { any } = {
				ui.text({
					ui.span("Branch: ", "muted"),
					ui.span(if st.branch ~= "" then worktree.safe_text(st.branch, 200) else "detached", "strong"),
					if st.dirty then ui.span("  dirty", "warning") else ui.span("  clean", "success"),
					if st.ahead > 0 then ui.span("  ↑" .. tostring(st.ahead), "muted") else "",
					if st.behind > 0 then ui.span("  ↓" .. tostring(st.behind), "muted") else "",
				}),
			}
			if st.base and st.base ~= "" then
				table.insert(info, ui.text({
					ui.span("Changes vs " .. worktree.safe_text(st.base, 200) .. ": ", "muted"),
					ui.span("+" .. tostring(st.adds or 0), "ins"),
					" ",
					ui.span("-" .. tostring(st.dels or 0), "del"),
				}))
			end
			local btns: { Node } = {}
			if action.kind == "unavailable" then
				table.insert(btns, ui.button(action.label, { size = "sm", disabled = action.hint or true }))
			else
				table.insert(btns, button(action.label, "detail.checkoutAction", { size = "sm", variant = "primary", icon = if action.kind == "view-pr" then "open" else "push", disabled = state.busy }))
			end
			table.insert(btns, button("Open in Files", "detail.openCheckoutFiles", { size = "sm", icon = "folder-open" }))
			if state.detailCheckoutPr and state.detailCheckoutPr.url and state.detailCheckoutPr.url ~= "" and action.kind ~= "view-pr" then
				table.insert(btns, button("Open PR #" .. tostring(state.detailCheckoutPr.number or ""), "detail.openPrUrl", { size = "sm", icon = "open" }))
			end
			table.insert(info, ui.node("row", { gap = "sm", align = "center", wrap = true }, btns))
			for _, n in info do
				table.insert(children, n)
			end
		end
	end
	return ui.card({ ui.span("Checkout", "strong") }, children, { icon = "branch" })
end

local function detail_description(state: any): Node
	local detail = if type(state.detail) == "table" then state.detail else {}
	local children: { Node } = {}
	if state.detailLoading and state.detail == nil then
		table.insert(children, ui.text({ ui.span("Loading…", "muted") }))
	elseif state.detailError and state.detailError ~= "" then
		table.insert(children, ui.text({ ui.span("Detail failed: " .. worktree.safe_text(state.detailError, 500), "error") }))
		table.insert(children, ui.row({ button("Retry", "detail.reload", { size = "sm", icon = "repeat" }) }))
	else
		local body = tostring(detail.body or "")
		if util.trim(body) == "" then
			table.insert(children, ui.text({ ui.span("No description.", "muted") }))
		else
			table.insert(children, ui.md(util.sanitize_markdown(body), { run = false }))
		end
	end
	return ui.card({ ui.span("Description", "strong") }, children, { icon = "doc" })
end

local function detail_comments(state: any): Node?
	local detail = if type(state.detail) == "table" then state.detail else {}
	local comments = if type(detail.comments) == "table" then detail.comments else {}
	if #comments == 0 then
		return nil
	end
	local children: { Node } = {}
	local shown = math.min(#comments, 30)
	for i = 1, shown do
		local c = comments[i]
		local head = "@" .. (if worktree.safe_text(c.author, 100) ~= "" then worktree.safe_text(c.author, 100) else "unknown") .. " · " .. worktree.safe_text(c.createdAt, 40)
		local card_children: { Node } = { ui.md(util.sanitize_markdown(c.body), { run = false }) }
		table.insert(children, with_key(ui.card({ ui.span(head, "muted") }, card_children), "c" .. tostring(i)))
	end
	if #comments > shown then
		table.insert(children, ui.text({ ui.span(tostring(#comments - shown) .. " more comments not shown", "muted") }))
	end
	return ui.card({ ui.span("Comments (" .. tostring(#comments) .. ")", "strong") }, children, { icon = "message" })
end

local function detail_cleanup_prompt(state: any): Node?
	local prompt = worktree.cleanup_prompt(state.detailWorktreeMeta)
	if not prompt then
		return nil
	end
	return ui.card({ ui.span("Worktree cleanup", "strong") }, {
		ui.text({ ui.span(prompt.message, if prompt.highlight then "warning strong" else "info strong") }),
		ui.node("row", { gap = "sm", align = "center", wrap = true }, {
			button("Clean up worktree", "detail.cleanupWorktree", { size = "sm", variant = "primary" }),
			button("Keep", "detail.keepWorktree", { size = "sm" }),
		}),
	}, { icon = "branch", tone = prompt.tone })
end

function views.detail(state: any, _cx: BlockCx): BlockView
	local item = state.detailItem
	if not item then
		return { main = ui.col({ ui.text({ ui.span("No task selected", "muted") }) }) }
	end
	local main_children: { Node } = {
		detail_header(state, item),
		detail_info(state, item),
	}
	local cleanup_prompt = detail_cleanup_prompt(state)
	if cleanup_prompt then
		table.insert(main_children, cleanup_prompt)
	end
	local merge = detail_merge(state, item)
	if merge then
		table.insert(main_children, merge)
	end
	local checkout = detail_checkout(state, item)
	if checkout then
		table.insert(main_children, checkout)
	end
	table.insert(main_children, detail_description(state))
	local comments = detail_comments(state)
	if comments then
		table.insert(main_children, comments)
	end

	local dock_children: { Node } = {
		ui.node("editor", {
			key = "comment",
			text = state.comment,
			placeholder = "Write a comment… (c to focus, Ctrl+Enter to post, Esc to leave)",
			maxLines = 5,
		}),
		ui.node("row", { gap = "sm", align = "center", wrap = true }, {
			button("Comment", "detail.comment", {
				variant = "primary",
				size = "sm",
				icon = "message",
				disabled = state.busy or util.trim(state.comment) == "",
			}),
			ui.text({
				ui.span(if item.kind == "pr" then "Esc back  c comment  w worktree  p PR review  r reload" else "Esc back  c comment  w worktree  r reload", "dim"),
			}),
		}),
	}
	return {
		main = ui.col(main_children),
		dock = ui.col(dock_children),
	}
end

local function settings_header(): Node
	return ui.card({ ui.span("Settings", "strong") }, {
		ui.md("Repositories, clone folders and the agent command live in this plugin's Tern storage. Data comes from the GitHub CLI (`gh`); run `gh auth login` in a shell if it is not signed in. Appearance switches the main list between the chat-style GUI and the plain terminal look.")
	})
end

function views.settings(state: any, _cx: BlockCx): BlockView
	local main_children: { Node } = {
		settings_header(),
		with_key(ui.node("select", {
			variant = "field",
			label = "Appearance",
			value = state.look or "gui",
			options = {
				{ value = "gui", label = "Chat (GUI)" },
				{ value = "tui", label = "Terminal (TUI)" },
			},
		}), "look"),
		with_key(ui.text({ ui.span("Repositories (one owner/repo per line, up to 50)", "muted strong") }), "lbl_repos"),
		ui.node("editor", {
			key = "repos",
			text = state.settingsReposText,
			placeholder = "owner/repo\nanother-owner/another-repo",
			maxLines = 8,
		}),
		ui.node("row", { key = "repos_row", gap = "xs", align = "center", wrap = true }, {
			button("Pick from GitHub", "settings.pickRepos", { size = "sm", icon = "search" }),
			button("Clear", "settings.clearRepos", { size = "sm", variant = "quiet" }),
		}),
		with_key(ui.text({ ui.span("Clone folders (one per line, ~ allowed, up to 20)", "muted strong") }), "lbl_roots"),
		ui.node("editor", {
			key = "roots",
			text = state.settingsRootsText,
			placeholder = "~/repo\n~/repos",
			maxLines = 6,
		}),
		ui.node("row", { key = "roots_row", gap = "xs", align = "center", wrap = true }, {
			button("Reset clone folders", "settings.resetRoots", { size = "sm" }),
		}),
		with_key(ui.text({ ui.span("Agent command (optional, e.g. omp-sandboxed)", "muted strong") }), "lbl_agent"),
		ui.node("input", {
			key = "agent",
			text = state.settingsAgentText,
			placeholder = "omp-sandboxed",
		}),
		ui.node("row", { key = "actions", gap = "xs", align = "center", wrap = true }, {
			button("Save", "settings.save", { variant = "primary", size = "sm", icon = "save" }),
			button("Back", "settings.back", { size = "sm", icon = "arrow-left" }),
		}),
	}
	if state.settingsSaved then
		table.insert(main_children, with_key(ui.text({ ui.span("Saved.", "success") }), "saved"))
	end
	if state.err and state.err ~= "" then
		table.insert(main_children, with_key(ui.text({ ui.span(worktree.safe_text(state.err, 500), "error") }), "err"))
	end
	return {
		main = ui.col(main_children),
		dock = ui.col({
			ui.text({ ui.span("Tab next field  Esc leave field/back  Ctrl+S save  e repositories  r clone folders  a agent command", "dim") }),
		}),
	}
end

function views.new_worktree_entries(state: any): { any }
	local out: { any } = {}
	local q = string.lower(util.trim(state.nwRepoQuery or ""))
	for _, e in (state.nwEntries or {}) do
		local repo = worktree.safe_text(e.repo, 200)
		if q == "" or string.find(string.lower(repo), q, 1, true) ~= nil then
			table.insert(out, e)
		end
	end
	return out
end

local function picker_row(state: any, r: any): Node
	local repo = worktree.safe_text(r.repo, 200)
	local selected = false
	for _, existing in state.repos do
		if existing == repo then
			selected = true
			break
		end
	end
	local value: { any } = {}
	if r.private then
		table.insert(value, ui.span("private", "muted"))
	end
	if selected then
		if #value > 0 then
			table.insert(value, "  ")
		end
		table.insert(value, ui.span("selected", "success strong"))
	end
	return ui.node("item", {
		key = "r" .. util.repo_token(repo),
		label = { ui.span(repo, if selected then "strong" else nil) },
		value = value,
		icon = if selected then "check" else "plus",
		tone = if selected then "success" else nil,
	})
end

function views.picker_visible(state: any): { any }
	local out: { any } = {}
	local q = string.lower(util.trim(state.pickerQuery))
	for _, r in (state.pickerRepos or {}) do
		if q == "" or string.find(string.lower(worktree.safe_text(r.repo, 200)), q, 1, true) ~= nil then
			table.insert(out, r)
		end
	end
	return out
end

function views.picker(state: any, cx: BlockCx): BlockView
	local main_children: { Node } = {
		with_key(ui.text({ ui.span("Pick repositories from your GitHub account", "strong") }), "title"),
		ui.node("input", {
			key = "pquery",
			text = state.pickerQuery,
			placeholder = "Filter repositories…",
			icon = "search",
		}),
		ui.node("row", { key = "bar", gap = "xs", align = "center", wrap = true }, {
			button("Back", "picker.back", { size = "sm", icon = "arrow-left" }),
			button("Refresh", "picker.refresh", { size = "sm", icon = "repeat", busy = state.pickerLoading }),
			with_key(ui.text({ ui.span(#state.repos .. " selected", "muted") }), "count"),
		}),
	}
	if state.pickerLoading and state.pickerRepos == nil then
		table.insert(main_children, with_key(ui.progress(nil, "Loading repositories from GitHub…"), "loading"))
	elseif state.pickerError and state.pickerError ~= "" then
		table.insert(main_children, ui.card({ ui.span("Could not list repositories", "strong") }, {
			ui.text({ ui.span(worktree.safe_text(state.pickerError, 500), "error") }),
			ui.row({ button("Retry", "picker.refresh", { variant = "primary", size = "sm", icon = "repeat" }) }),
		}, { tone = "error" }))
	else
		local rows: { Node } = {}
		local visible = views.picker_visible(state)
		for _, r in visible do
			table.insert(rows, picker_row(state, r))
		end
		if #visible == 0 then
			table.insert(rows, with_key(ui.text({
				ui.span(if state.pickerQuery ~= "" then "No repositories match." else "No repositories found.", "muted"),
			}), "empty"))
		end
		local selected_id: string? = nil
		if type(state.pickerSelected) == "string" and state.pickerSelected ~= "" then
			for _, r in visible do
				if r.repo == state.pickerSelected then
					selected_id = "main.items.r" .. util.repo_token(r.repo)
					break
				end
			end
		end
		local lines = math.max(4, math.floor((cx.rows - 6) * 0.72))
		table.insert(main_children, ui.node("list", {
			key = "items",
			selected = selected_id,
			filter = state.pickerQuery,
			max = { lines = lines },
			empty = { ui.span("No repositories found.", "muted") },
		}, rows))
	end
	return {
		main = ui.col(main_children),
		dock = ui.col({
			ui.text({ ui.span("Enter or click toggles a repository  / filter  Esc back", "dim") }),
		}),
	}
end

function views.setup(state: any, _cx: BlockCx): BlockView
	local item = state.setupItem
	if not item then
		return { main = ui.col({ ui.text({ ui.span("No task selected", "muted") }) }) }
	end
	local kind_label = if item.kind == "pr" then "PR" else "issue"
	local heading = if state.setupReview then "PR review worktree — " else "Start " .. kind_label .. " worktree — "
	local main_children: { Node } = {
		with_key(ui.text({
			ui.span(heading, "strong"),
			ui.span(util.item_ref(item), "accent strong"),
		}), "title"),
		with_key(ui.text({ ui.span(worktree.safe_text(item.title, 300), "muted") }), "subtitle"),
	}

	if state.setupScanning then
		table.insert(main_children, with_key(ui.progress(nil, "Checking local clones and worktrees…"), "scanning"))
		return {
			main = ui.col(main_children),
			dock = ui.col({ ui.text({ ui.span("Esc back", "dim") }) }),
		}
	end

	-- Fields are direct children of `main` so their node ids are main.branch,
	-- main.skill and main.target.
	table.insert(main_children, with_key(ui.text({ ui.span("Branch name", "muted strong") }), "lbl_branch"))
	table.insert(main_children, ui.node("input", {
		key = "branch",
		text = state.setupBranch,
		placeholder = "issue/123-slug",
		icon = "branch",
	}))

	local base_choices = state.setupBaseChoices or { { value = "", label = "Default branch" } }
	table.insert(main_children, with_key(ui.text({ ui.span("Start from", "muted strong") }), "lbl_base"))
	local base_buttons: { Node } = {}
	for _, choice in base_choices do
		local active = state.setupBase == choice.value
		table.insert(base_buttons, button(choice.label, "setup.setBase=" .. choice.value, {
			size = "sm",
			on = active,
			variant = if active then "primary" else "default",
		}))
	end
	table.insert(main_children, with_key(ui.node("row", { gap = "sm", align = "center", wrap = true }, base_buttons), "base_row"))

	table.insert(main_children, with_key(ui.text({ ui.span(if state.setupReview then "Skill for PR review (optional)" else "Skill on start (optional)", "muted strong") }), "lbl_skill"))
	table.insert(main_children, ui.node("input", {
		key = "skill",
		text = state.setupSkill,
		placeholder = "skill name",
		icon = "lightbulb",
	}))

	if state.setupExisting then
		local existing_branch = state.setupExistingBranch or state.setupBranch
		table.insert(main_children, ui.card({ ui.span("Existing worktree", "strong") }, {
			ui.text({ ui.span(tostring(state.setupExisting), "muted") }),
			ui.text({ ui.span("Branch: " .. worktree.safe_text(existing_branch, 200), "muted") }),
			ui.node("row", { gap = "sm", align = "center", wrap = true }, {
				button(if state.setupReview then "Use existing worktree for PR review" else "Open existing worktree", "setup.openExisting", { variant = "primary", size = "sm", icon = "branch" }),
				button("Create another worktree", "setup.fresh", { size = "sm", disabled = state.setupBusy }),
			}),
		}, { icon = "branch" }))
	end

	if state.setupCloneRoot then
		table.insert(main_children, with_key(ui.text({
			ui.span("Worktree in ", "muted"),
			ui.span(tostring(state.setupCloneRoot), "muted"),
		}), "clone_info"))
		local create_label = if state.setupBusy then "Creating…" elseif state.setupReview then "Create worktree & start PR review" else "Create worktree & open agent"
		table.insert(main_children, with_key(ui.node("row", { gap = "sm", align = "center", wrap = true }, {
			button(create_label, "setup.create", {
				variant = "primary",
				size = "sm",
				icon = "branch",
				busy = state.setupBusy,
				disabled = state.setupBusy,
			}),
		}), "create_row"))
	else
		table.insert(main_children, with_key(ui.text({
			ui.span("No local clone of " .. worktree.safe_text(item.repo, 200) .. ". Clone into:", "muted"),
		}), "no_clone"))
		table.insert(main_children, with_key(ui.text({ ui.span("Target folder (or path of an existing clone)", "muted strong") }), "lbl_target"))
		table.insert(main_children, ui.node("input", {
			key = "target",
			text = state.setupTarget,
			placeholder = "~/repo",
			icon = "folder",
		}))
		table.insert(main_children, with_key(ui.node("row", { gap = "sm", align = "center", wrap = true }, {
			button(if state.setupBusy then "Cloning…" elseif state.setupReview then "Clone & start PR review" else "Clone & start " .. kind_label .. " worktree", "setup.clone", {
				variant = "primary",
				size = "sm",
				icon = "download",
				busy = state.setupBusy,
				disabled = state.setupBusy,
			}),
		}), "clone_row"))
	end

	table.insert(main_children, ui.node("row", { key = "nav", gap = "xs", align = "center", wrap = true }, {
		button("Back", "setup.back", { size = "sm", icon = "arrow-left" }),
	}))

	if state.setupError and state.setupError ~= "" then
		table.insert(main_children, with_key(ui.text({ ui.span(worktree.safe_text(state.setupError, 500), "error") }), "err"))
	end

	return {
		main = ui.col(main_children),
		dock = ui.col({
			ui.text({ ui.span("Tab next field  Enter primary action  Esc back", "dim") }),
		}),
	}
end

function views.new_worktree(state: any, _cx: BlockCx): BlockView
	local main_children: { Node } = {
		with_key(ui.text({ ui.span("New worktree", "strong") }), "title"),
	}
	if state.nwLoading then
		table.insert(main_children, with_key(ui.progress(nil, "Scanning local clones…"), "loading"))
		table.insert(main_children, ui.node("row", { key = "nav", gap = "xs", align = "center", wrap = true }, {
			button("Back", "newWorktree.back", { size = "sm", icon = "arrow-left" }),
		}))
		return {
			main = ui.col(main_children),
			dock = ui.col({ ui.text({ ui.span("Esc back", "dim") }) }),
		}
	end
	if state.nwError and state.nwError ~= "" then
		table.insert(main_children, with_key(ui.text({ ui.span(worktree.safe_text(state.nwError, 500), "error") }), "err"))
	end
	local entries = state.nwEntries or {}
	if #entries == 0 then
		table.insert(main_children, ui.md("No local clones found under your clone folders. Pick repositories or change clone folders in Settings."))
		table.insert(main_children, ui.node("row", { gap = "sm", align = "center", wrap = true }, {
			button("Back", "newWorktree.back", { size = "sm", icon = "arrow-left" }),
			button("Settings", "openSettings", { size = "sm", icon = "sliders" }),
		}))
		return {
			main = ui.col(main_children),
			dock = ui.col({ ui.text({ ui.span("Esc back", "dim") }) }),
		}
	end
	local repo_options: { any } = {}
	local selected_entry: any = nil
	local visible_entries = views.new_worktree_entries(state)
	for _, e in visible_entries do
		local safe_repo = worktree.safe_text(e.repo, 200)
		local detail = if e.root and not e.missing then worktree.safe_text(e.root, 500) else "not cloned locally"
		table.insert(repo_options, {
			value = e.repo,
			label = if e.missing then safe_repo .. " (not cloned)" else safe_repo,
			detail = detail,
		})
	end
	for _, e in entries do
		if e.repo == state.nwRepo then
			selected_entry = e
			break
		end
	end
	table.insert(main_children, with_key(ui.text({ ui.span("Repository", "muted strong") }), "lbl_nwRepo"))
	table.insert(main_children, with_key(ui.node("select", {
		variant = "field",
		size = "sm",
		aria = "Repository",
		search = true,
		open = state.nwRepoOpen == true,
		active = state.nwRepoActive,
		query = state.nwRepoQuery or "",
		total = #entries,
		value = state.nwRepo,
		options = repo_options,
		placeholder = "Find a repository…",
		disabled = state.nwCloning or state.nwBusy,
	}), "nwRepo"))

	if selected_entry then
		if selected_entry.missing then
			local root = if state.cloneRoots[1] then state.cloneRoots[1] else util.DEFAULT_CLONE_ROOTS[1]
			local safe_repo = worktree.safe_text(selected_entry.repo, 200)
			local repo_name = string.match(safe_repo, "^[^/]+/(.+)$") or safe_repo
			table.insert(main_children, with_key(ui.text({
				ui.span("Not cloned locally. Clone it into " .. worktree.safe_text(root, 500) .. "/" .. repo_name .. " first.", "warning"),
			}), "nw_missing"))
			table.insert(main_children, ui.node("row", { gap = "sm", align = "center", wrap = true }, {
				button(if state.nwCloning then "Cloning…" else "Clone first", "newWorktree.cloneFirst", {
					size = "sm",
					icon = "download",
					variant = "primary",
					busy = state.nwCloning,
					disabled = state.nwCloning or state.nwBusy,
				}),
			}))
		else
			table.insert(main_children, with_key(ui.text({
				ui.span("Local clone: ", "muted"),
				ui.span(worktree.safe_text(selected_entry.root, 500), "muted"),
			}), "nw_path"))
		end
	end

	table.insert(main_children, with_key(ui.text({ ui.span("Base branch", "muted strong") }), "lbl_nwBase"))
	if state.nwBaseLoading then
		table.insert(main_children, with_key(ui.text({ ui.span("Loading branches…", "muted") }), "nw_baseloading"))
	elseif state.nwBaseError and state.nwBaseError ~= "" then
		table.insert(main_children, with_key(ui.text({ ui.span(tostring(state.nwBaseError), "warning") }), "nw_baseerr"))
	end
	local base_options: { any } = {}
	for _, ref in (state.nwBaseRefs or {}) do
		table.insert(base_options, { value = ref, label = ref })
	end
	local missing_local = selected_entry ~= nil and selected_entry.missing == true
	table.insert(main_children, with_key(ui.node("select", {
		variant = "field",
		size = "sm",
		aria = "Base branch",
		value = state.nwBase or "",
		options = base_options,
		placeholder = if state.nwBaseLoading then "Loading…" else "Choose a base branch",
		disabled = state.nwBaseLoading or state.nwBusy or missing_local,
	}), "nwBase"))

	table.insert(main_children, with_key(ui.text({ ui.span("Starting label / note (optional)", "muted strong") }), "lbl_nwNote"))
	table.insert(main_children, ui.node("input", {
		key = "nwNote",
		text = state.nwNote or "",
		placeholder = "What are you working on? (optional)",
		icon = "file",
	}))

	if selected_entry and not selected_entry.missing then
		table.insert(main_children, with_key(ui.text({
			ui.span("Worktree folder: ", "muted"),
			ui.span(worktree.safe_text(selected_entry.root, 500) .. "/.worktrees/<short-id>", "mono"),
		}), "nw_where"))
		local can_create = not state.nwBusy and not state.nwBaseLoading and (state.nwBase or "") ~= ""
		table.insert(main_children, with_key(ui.node("row", { gap = "sm", align = "center", wrap = true }, {
			button("Create & open", "newWorktree.createOpen", {
				variant = "primary",
				size = "sm",
				icon = "branch",
				busy = state.nwBusy,
				disabled = not can_create,
			}),
			button("Create only", "newWorktree.createOnly", {
				size = "sm",
				icon = "branch",
				disabled = not can_create,
			}),
		}), "nw_actions"))
	end
	table.insert(main_children, ui.node("row", { key = "nav", gap = "xs", align = "center", wrap = true }, {
		button("Back", "newWorktree.back", { size = "sm", icon = "arrow-left", disabled = state.nwBusy or state.nwCloning }),
	}))

	local hint = if state.nwRepoOpen
		then "Type to filter  ↑↓ move  Enter select  Esc close"
		else "Tab note field  / find repository  type to search  Esc back"
	return {
		main = ui.col(main_children),
		dock = ui.col({
			ui.text({ ui.span(hint, "dim") }),
		}),
	}
end

function views.rename_worktree(state: any, _cx: BlockCx): BlockView
	local main_children: { Node } = {
		with_key(ui.text({ ui.span("Rename worktree", "strong") }), "title"),
		with_key(ui.text({ ui.span(worktree.safe_text(state.renamePath, 500), "muted") }), "path"),
		with_key(ui.text({ ui.span("Display name", "muted strong") }), "lbl_rename"),
		ui.node("input", {
			key = "renameText",
			text = state.renameText or "",
			placeholder = "Worktree name",
			icon = "file",
		}),
	}
	if state.renameError and state.renameError ~= "" then
		table.insert(main_children, with_key(ui.text({ ui.span(worktree.safe_text(state.renameError, 500), "error") }), "err"))
	end
	table.insert(main_children, ui.node("row", { key = "actions", gap = "xs", align = "center", wrap = true }, {
		button("Save", "wt.renameSave", { variant = "primary", size = "sm", icon = "save" }),
		button("Reset to auto", "wt.renameReset", { size = "sm" }),
		button("Cancel", "wt.renameCancel", { size = "sm", icon = "arrow-left" }),
	}))
	return {
		main = ui.col(main_children),
		dock = ui.col({ ui.text({ ui.span("Enter save  Tab focus  Esc cancel", "dim") }) }),
	}
end

function views.cleanup(state: any, _cx: BlockCx): BlockView
	local meta = if type(state.cleanupMeta) == "table" then state.cleanupMeta else {}
	local display = if type(meta.displayName) == "string" and meta.displayName ~= "" then worktree.safe_text(meta.displayName, 80) else worktree.safe_text(state.cleanupPath, 500)
	local main_children: { Node } = {
		with_key(ui.text({
			ui.span("Clean up worktree", "strong"),
			ui.span("  " .. display, "accent"),
		}), "title"),
		with_key(ui.text({ ui.span("Path: ", "muted"), ui.span(worktree.safe_text(state.cleanupPath, 500), "muted") }), "path"),
		with_key(ui.text({
			ui.span("Branch: ", "muted"),
			ui.span(worktree.safe_text(state.cleanupBranch, 200), if state.cleanupBranch and state.cleanupBranch ~= "" then "strong" else "muted"),
		}), "branch"),
	}
	if state.cleanupLoading then
		table.insert(main_children, with_key(ui.progress(nil, "Checking worktree…"), "loading"))
		table.insert(main_children, ui.node("row", { key = "actions", gap = "xs", align = "center", wrap = true }, {
			button("Cancel", "cleanup.cancel", { size = "sm", icon = "arrow-left" }),
		}))
		return {
			main = ui.col(main_children),
			dock = ui.col({ ui.text({ ui.span("Esc cancel", "dim") }) }),
		}
	end
	if state.cleanupError and state.cleanupError ~= "" then
		table.insert(main_children, with_key(ui.text({ ui.span(worktree.safe_text(state.cleanupError, 500), "error") }), "err"))
	end
	local inspect_error = state.cleanupInspectError and state.cleanupInspectError ~= ""
	if inspect_error then
		table.insert(main_children, with_key(ui.text({ ui.span("Pre-flight failed: " .. worktree.safe_text(state.cleanupInspectError, 500), "warning") }), "inspect_err"))
	end
	local pre = worktree.cleanup_preflight(state.cleanupDirtyCount, state.cleanupUnpushedCount)
	local dirty_text = if pre.known then tostring(pre.dirty) else "unknown"
	local unpushed_text = if pre.known then tostring(pre.unpushed) else "unknown"
	local dirty_tone = if not pre.known or pre.dirty > 0 then "warning strong" else "success"
	local unpushed_tone = if not pre.known or pre.unpushed > 0 then "warning strong" else "success"
	local kv: { any } = {
		{ { "Dirty / untracked files" }, { ui.span(dirty_text, dirty_tone) } },
		{ { "Unpushed commits" }, { ui.span(unpushed_text, unpushed_tone) } },
	}
	if state.cleanupUpstream and state.cleanupUpstream ~= "" then
		table.insert(kv, { { "Upstream" }, { ui.span(worktree.safe_text(state.cleanupUpstream, 200), "muted") } })
	elseif state.cleanupBase and state.cleanupBase ~= "" then
		table.insert(kv, { { "Compared to" }, { ui.span(worktree.safe_text(state.cleanupBase, 200), "muted") } })
	end
	table.insert(main_children, ui.kv(kv))

	local active_count = state.cleanupActiveCount or 0
	if active_count > 0 then
		local titles = table.concat(state.cleanupActiveTitles or {}, ", ")
		local lines: { Node } = {
			ui.text({ ui.span(tostring(active_count) .. " live pane(s) use this worktree" .. (if titles ~= "" then ": " .. titles else ""), "warning") }),
			ui.text({ ui.span("Close these panes before deleting the worktree.", "muted") }),
		}
		table.insert(main_children, with_key(ui.card({ ui.span("Active panes warning", "warning strong") }, lines, { tone = "warning" }), "active_warn"))
	end

	local branch_name = worktree.safe_text(state.cleanupBranch, 200)
	if branch_name ~= "" then
		table.insert(main_children, ui.node("switch", {
			key = "cleanupDeleteBranch",
			variant = "compact",
			basis = "content",
			shrink = 0,
			label = "Also delete local branch " .. branch_name,
			on = state.cleanupDeleteBranch == true,
			disabled = state.cleanupBusy or inspect_error,
		}))
		if state.cleanupDeleteBranch == true and pre.known and pre.unpushed > 0 then
			local unpushed_n = tostring(pre.unpushed)
			table.insert(main_children, ui.node("switch", {
				key = "cleanupForceBranch",
				variant = "compact",
				basis = "content",
				shrink = 0,
				label = "Force delete local branch " .. branch_name .. " (discards " .. unpushed_n .. " unpushed commit(s))",
				on = state.cleanupForceBranchDelete == true,
				disabled = state.cleanupBusy,
			}))
			if state.cleanupForceBranchDelete ~= true then
				table.insert(main_children, with_key(ui.text({
					ui.span("Local branch will be kept unless force branch deletion is enabled.", "muted"),
				}), "branch_keep_note"))
			end
		end
	end

	local blocked = inspect_error or not pre.known or active_count > 0
	local actions: { Node } = {}
	if blocked then
		local reason = if active_count > 0
			then "Close live panes using this worktree first"
			else "Pre-flight check did not complete"
		table.insert(actions, ui.button("Delete worktree", { size = "sm", variant = "danger", disabled = reason }))
	elseif pre.needs_force then
		table.insert(actions, ui.button("Delete worktree", { size = "sm", variant = "danger", disabled = "Worktree has local changes; use Force delete" }))
		table.insert(actions, button("Force delete (discard local changes)", "cleanup.force", {
			size = "sm",
			variant = "danger",
			disabled = state.cleanupBusy,
		}))
	else
		table.insert(actions, button("Delete worktree", "cleanup.delete", {
			size = "sm",
			variant = "danger",
			busy = state.cleanupBusy,
			disabled = state.cleanupBusy,
		}))
	end
	table.insert(actions, button("Cancel", "cleanup.cancel", { size = "sm", disabled = state.cleanupBusy }))
	table.insert(main_children, ui.node("row", { key = "actions", gap = "xs", align = "center", wrap = true }, actions))

	return {
		main = ui.col(main_children),
		dock = ui.col({ ui.text({ ui.span("Esc cancel  Toggle branch deletion before deleting", "dim") }) }),
	}
end

-- ---------------------------------------------------------------------------
-- T3-style native diff viewer (inline in tasks and popped-out diff block)
-- ---------------------------------------------------------------------------

local function diff_button(label: string, act: string, props: { [string]: any }?): Node
	return button(label, act, props)
end

local function diff_tree_nodes(nodes: any): { any }
	local out: { any } = {}
	if type(nodes) ~= "table" then
		return out
	end
	for _, node in nodes do
		if type(node) == "table" then
			if node.kind == "dir" then
				local children = diff_tree_nodes(node.children or {})
				local label: { any } = {
					ui.span(worktree.safe_text(node.name, 200), "muted"),
					ui.span("  " .. tostring(node.count or 0), "muted"),
				}
				table.insert(out, {
					id = node.id,
					label = label,
					icon = "folder",
					open = true,
					children = children,
				})
			else
				local f = if type(node.file) == "table" then node.file else {}
				local status = difflib.status_badge(f.status)
				local tone = difflib.status_tone(f.status)
				local label: { any } = {
					ui.span(status .. " ", tone),
					ui.span(worktree.safe_text(node.name, 200), "strong"),
					ui.span("  +" .. tostring(f.adds or 0) .. " -" .. tostring(f.dels or 0), "muted"),
				}
				table.insert(out, {
					id = node.id,
					label = label,
					icon = "file",
				})
			end
		end
	end
	return out
end

local function diff_file_card(state: any, file: any, index: number, prefix: string, opts: any): Node
	local token = "f" .. tostring(index)
	local card_key = "file" .. token
	local path_text = worktree.safe_text(file.path, 500)
	local old_text = worktree.safe_text(file.oldPath, 500)
	if old_text ~= "" and old_text ~= path_text then
		path_text = old_text .. " → " .. path_text
	end
	local expanded = type(state.diffExpanded) == "table" and state.diffExpanded[file.path] == true
	local status_text = difflib.status_label(file.status)
	if file.binary then
		status_text = status_text .. " · binary"
	end
	local adds = math.max(0, tonumber(file.adds) or 0)
	local dels = math.max(0, tonumber(file.dels) or 0)
	local body: { Node } = {}
	local end_node = ui.text({
		ui.span("+" .. tostring(adds), "ins"),
		" ",
		ui.span("-" .. tostring(dels), "del"),
	})
	end_node.p = end_node.p or {}
	end_node.p.key = "end"
	table.insert(body, end_node)

	local patch_state = file.patch_state or "none"
	if patch_state == "loaded" or patch_state == "loaded_truncated" then
		if patch_state == "loaded_truncated" or file.truncated then
			table.insert(body, with_key(ui.text({
				ui.span("Diff truncated at 200 KB / 3,000 lines", "warning"),
			}), "truncnote"))
		end
		table.insert(body, ui.node("diff", {
			key = "diff",
			text = tostring(file.patch or ""),
			path = file.path,
			mode = state.diffMode or "unified",
			wrap = state.diffWrap ~= false,
			actions = { line = "diff.line=" .. token },
		}))
	elseif patch_state == "binary_loaded" then
		table.insert(body, with_key(ui.text({
			ui.span("Binary file — no text diff.", "muted"),
		}), "binarynote"))
	elseif patch_state == "loading" then
		table.insert(body, with_key(ui.text({
			ui.span("Loading patch…", "muted"),
		}), "loading"))
	elseif patch_state == "error" then
		table.insert(body, with_key(ui.text({
			ui.span("Patch failed: " .. worktree.safe_text(file.patch_error or "unknown error", 300), "error"),
		}), "err"))
		table.insert(body, with_key(ui.row({
			diff_button("Load patch", "diff.load=" .. token, { size = "sm" }),
		}), "actions"))
	elseif patch_state == "binary" or patch_state == "large" then
		local msg = if patch_state == "binary"
			then "Binary file — load to inspect."
			else "Large diff — load patch on demand (capped at 200 KB / 3,000 lines)."
		table.insert(body, with_key(ui.col({
			ui.text({ ui.span(msg, "muted") }),
			diff_button("Load patch", "diff.load=" .. token, { size = "sm" }),
		}), "placeholder"))
	else
		table.insert(body, with_key(ui.col({
			ui.text({ ui.span("Patch not loaded — expand the card or load it on demand.", "muted") }),
			diff_button("Load patch", "diff.load=" .. token, { size = "sm" }),
		}), "placeholder"))
	end

	local end_id = prefix .. "." .. card_key .. ".end"
	return ui.node("card", {
		key = card_key,
		collapsible = true,
		collapsed = not expanded,
		head = path_text,
		meta = status_text,
		["end"] = end_id,
		inset = true,
		title = worktree.safe_text(file.path, 500),
	}, body)
end

function views.diff(state: any, _cx: BlockCx, opts: any?): BlockView
	local o = if type(opts) == "table" then opts else {}
	local popped = o.popped == true
	local visible = difflib.visible_files(state.diffFiles or {}, state.diffHideTests == true)
	local totals = difflib.totals(visible)
	local tree_open = state.diffTreeOpen ~= false
	local display_name = worktree.safe_text(state.diffDisplayName, 80)
	if display_name == "" then
		display_name = "worktree"
	end
	local branch = worktree.safe_text(state.diffBranch, 200)

	local top_row: { Node } = {}
	if not popped then
		table.insert(top_row, diff_button("Back", "diff.back", { size = "sm", icon = "arrow-left", keys = { "esc" } }))
	end
	local title_spans: { any } = {
		ui.span(display_name, "strong"),
	}
	if branch ~= "" and branch ~= display_name then
		table.insert(title_spans, ui.span("  " .. branch, "muted"))
	end
	table.insert(top_row, ui.text(title_spans))
	table.insert(top_row, ui.node("row", { key = "space", grow = 1 }))
	local aggregate: { any } = {
		ui.span("+" .. tostring(totals.adds), "ins"),
		" ",
		ui.span("-" .. tostring(totals.dels), "del"),
		"  ",
		ui.span(tostring(totals.count) .. if totals.count == 1 then " file" else " files", "muted"),
	}
	table.insert(top_row, ui.text(aggregate))
	table.insert(top_row, diff_button("Pop out", "diff.popout", {
		size = "sm",
		icon = "split",
		disabled = if popped then "Already in a diff block" else false,
		title = if popped then "Already in a diff block" else "Open a side-by-side diff block",
	}))
	table.insert(top_row, diff_button("", "diff.refresh", {
		size = "sm",
		icon = "repeat",
		variant = "quiet",
		title = "Refresh",
		keys = { "r" },
	}))

	local controls: { Node } = {
		ui.node("tabs", {
			key = "diffScope",
			variant = "segmented",
			active = state.diffScope or "uncommitted",
			items = {
				{ id = "uncommitted", label = "Uncommitted" },
				{ id = "branch", label = "Branch" },
				{ id = "commits", label = "Commits" },
			},
		}),
	}
	local base_options: { any } = {
		{ value = "", label = "Automatic merge-base" },
	}
	local base_seen: { [string]: boolean } = { [""] = true }
	for _, ref in state.diffBaseOptions or {} do
		if type(ref) == "string" and ref ~= "" and not base_seen[ref] then
			base_seen[ref] = true
			table.insert(base_options, { value = ref, label = worktree.safe_text(ref, 200) })
		end
	end
	local selected_base = state.diffBaseRef or ""
	if selected_base ~= "" and not base_seen[selected_base] then
		table.insert(base_options, { value = selected_base, label = worktree.safe_text(selected_base, 200) })
	end
	table.insert(controls, ui.node("select", {
		key = "diffBaseRef",
		variant = "quiet",
		size = "sm",
		label = "Base",
		value = selected_base,
		options = base_options,
		placeholder = "Automatic merge-base",
		disabled = state.diffBaseLoading == true,
	}))
	if state.diffBaseError and state.diffBaseError ~= "" then
		table.insert(controls, ui.text({ ui.span("Base refs: " .. worktree.safe_text(state.diffBaseError, 200), "warning") }))
	end
	if state.diffScope == "commits" then
		local commit_options: { any } = {}
		for _, c in state.diffCommits or {} do
			if type(c) == "table" and type(c.sha) == "string" then
				table.insert(commit_options, {
					value = c.sha,
					label = worktree.safe_text(c.short, 16) .. " " .. worktree.safe_text(c.subject, 100),
				})
			end
		end
		table.insert(controls, ui.node("select", {
			key = "diffCommitPick",
			variant = "quiet",
			size = "sm",
			label = "Commit",
			value = state.diffCommitSha or "",
			options = commit_options,
			placeholder = if state.diffCommitsLoading then "Loading commits…" else "Pick a commit",
			disabled = state.diffCommitsLoading == true,
		}))
		if state.diffCommitsError and state.diffCommitsError ~= "" then
			table.insert(controls, ui.text({ ui.span("Commits: " .. worktree.safe_text(state.diffCommitsError, 200), "warning") }))
		end
	end
	table.insert(controls, ui.node("tabs", {
		key = "diffLayoutMode",
		variant = "segmented",
		active = state.diffMode or "unified",
		items = {
			{ id = "unified", label = "Unified" },
			{ id = "split", label = "Split" },
		},
	}))
	table.insert(controls, ui.node("switch", {
		key = "diffWrap",
		variant = "compact",
		label = "Wrap",
		on = state.diffWrap ~= false,
	}))
	table.insert(controls, ui.node("switch", {
		key = "diffWhitespace",
		variant = "compact",
		label = "Hide whitespace",
		title = "Hide whitespace changes (-w)",
		on = state.diffHideWhitespace == true,
	}))
	if difflib.has_tests(state.diffFiles or {}) then
		table.insert(controls, ui.node("switch", {
			key = "diffHideTests",
			variant = "compact",
			label = "Hide tests",
			on = state.diffHideTests == true,
		}))
	end
	table.insert(controls, diff_button("Expand all", "diff.expandAll", { size = "sm" }))
	table.insert(controls, diff_button("Collapse all", "diff.collapseAll", { size = "sm" }))
	table.insert(controls, ui.node("switch", {
		key = "diffTree",
		variant = "compact",
		label = "File tree",
		on = tree_open,
	}))

	local header = ui.node("col", { key = "header", gap = "xs" }, {
		ui.node("row", { key = "top", gap = "xs", align = "center", wrap = true }, top_row),
		ui.node("row", { key = "controls", gap = "xs", align = "center", wrap = true }, controls),
	})

	local body: Node
	if state.diffError and state.diffError ~= "" then
		body = ui.node("col", { key = "body", gap = "sm" }, {
			with_key(ui.card({ ui.span("Could not load diff", "strong") }, {
				ui.text({ ui.span(worktree.safe_text(state.diffError, 400), "error") }),
				ui.row({ diff_button("Retry", "diff.refresh", { size = "sm", icon = "repeat" }) }),
			}, { icon = "warn", tone = "error" }), "differr"),
		})
	elseif state.diffLoading and #(state.diffFiles or {}) == 0 then
		body = ui.node("col", { key = "body", gap = "sm" }, {
			with_key(ui.progress(nil, "Loading diff…"), "loading"),
		})
	elseif #visible == 0 then
		body = ui.node("col", { key = "body", gap = "sm" }, {
			with_key(ui.card({ ui.span("No changes", "strong") }, {
				ui.text({ ui.span("Nothing to show for this scope.", "muted") }),
			}, { icon = "check" }), "empty"),
		})
	elseif tree_open then
		local cards: { Node } = {}
		for i, f in state.diffFiles or {} do
			if type(f) == "table" and (state.diffHideTests ~= true or not f.test) then
				table.insert(cards, diff_file_card(state, f, i, "main.body.files", o))
			end
		end
		local files_col = ui.node("col", { key = "files", gap = "sm" }, cards)
		local tree_nodes = diff_tree_nodes(difflib.build_tree(visible))
		body = ui.node("split", {
			key = "body",
			variant = "hairline",
			sizes = { 0.72, 0.28 },
			min = { "36ch", "22ch" },
		}, {
			files_col,
			ui.node("tree", { key = "diffTree", nodes = tree_nodes }),
		})
	else
		local cards: { Node } = {}
		for i, f in state.diffFiles or {} do
			if type(f) == "table" and (state.diffHideTests ~= true or not f.test) then
				table.insert(cards, diff_file_card(state, f, i, "main.body", o))
			end
		end
		body = ui.node("col", { key = "body", gap = "sm" }, cards)
	end

	local main_children: { Node } = { header, body }

	local dock_children: { Node } = {}
	local hint = "Click a diff line to copy path:line · Shift-click to queue a review note"
	if not popped then
		hint = "Esc back  r refresh  ·  " .. hint
	end
	table.insert(dock_children, ui.text({ ui.span(hint, "dim") }))
	local notes = if type(state.diffReviewNotes) == "table" then state.diffReviewNotes else {}
	if #notes > 0 then
		table.insert(dock_children, ui.node("row", { key = "notes", gap = "xs", align = "center" }, {
			ui.text({ ui.span(tostring(#notes) .. if #notes == 1 then " review note queued" else " review notes queued", "muted") }),
			diff_button("Copy notes", "diff.copyNotes", { size = "sm", icon = "copy" }),
			diff_button("Clear", "diff.clearNotes", { size = "sm" }),
		}))
	end
	return {
		main = ui.col(main_children),
		dock = ui.col(dock_children),
	}
end

function views.render(state: any, cx: BlockCx): BlockView
	if state.mode == "detail" then
		return views.detail(state, cx)
	elseif state.mode == "diff" then
		return views.diff(state, cx, { popped = false })
	elseif state.mode == "settings" then
		return views.settings(state, cx)
	elseif state.mode == "picker" then
		return views.picker(state, cx)
	elseif state.mode == "setup" then
		return views.setup(state, cx)
	elseif state.mode == "newWorktree" then
		return views.new_worktree(state, cx)
	elseif state.mode == "renameWorktree" then
		return views.rename_worktree(state, cx)
	elseif state.mode == "cleanup" then
		return views.cleanup(state, cx)
	end
	return views.list(state, cx)
end

return views
