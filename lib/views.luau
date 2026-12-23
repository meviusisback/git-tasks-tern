-- Render functions for the `tasks` block. Pure: no processes or state edits.

local util = require("./util")
local git = require("./git")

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
	local node = ui.button(label, p)
	return node
end

local function with_key(node: Node, key: string): Node
	local p: { [string]: any } = node.p or {}
	p.key = key
	node.p = p
	return node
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
		table.insert(label, ui.span(tostring(item.branch or item.title or ""), "strong"))
	else
		local cs = util.check_summary(item)
		if cs.tone ~= "none" then
			local ct = if cs.tone == "ok" then "success" elseif cs.tone == "fail" then "error" else "warning"
			table.insert(label, ui.span("● ", ct))
		end
		if item.isDraft then
			table.insert(label, ui.span("draft ", "muted"))
		end
		table.insert(label, ui.span(tostring(item.title or "(untitled)"), "strong"))
	end

	local detail: { any } = {}
	if item.kind == "worktree" then
		table.insert(detail, ui.span(tostring(item.path or ""), "muted"))
	else
		local ref = if grouped then "#" .. tostring(item.number or 0) else util.item_ref(item)
		table.insert(detail, ui.span(ref .. "  @" .. (if tostring(item.author or "") ~= "" then tostring(item.author) else "?"), "muted"))
		local labels = util.labels_text(item.labels)
		if labels ~= "" then
			table.insert(detail, ui.span("  " .. labels, "muted"))
		end
	end

	local value: { any }
	if item.kind == "worktree" then
		value = { ui.span("open", "muted") }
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
	}), key)
end

local function list_problem_view(problem: any, state: any): Node
	local heads = {
		missing = "GitHub CLI not found",
		auth = "GitHub CLI not signed in",
		failed = "Could not load tasks",
	}
	local help = {
		missing = "Install the GitHub CLI (gh) on this machine and sign in, then press r.",
		auth = "Run `gh auth login` in a shell on this machine, then press r.",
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
		local first = util.safe_text(warnings[1] or "")
		if #first > 150 then
			first = string.sub(first, 1, 147) .. "…"
		end
		local more = if #warnings > 1 then "  (+" .. tostring(#warnings - 1) .. " more)" else ""
		table.insert(lines, ui.text({ ui.span("! " .. first .. more, "warning") }))
	end
	table.insert(lines, ui.text({
		ui.span("↑↓ move  ⏎ open  / search  r refresh  f state  t kind  w worktree  , settings", "dim"),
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
	local full_title = tostring(if is_wt then (item.branch or item.title or "") else (item.title or "(untitled)"))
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
		chip_badge("open", "success")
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
		local p = tostring(item.path or "")
		if p ~= "" then
			chip(shrink_text({ ui.span(p, "muted") }), utf8.len(p) or #p)
		end
	end
	if type(item.labels) == "table" and #item.labels > 0 then
		for i, lab in item.labels do
			if i > 3 then
				break
			end
			chip_badge(tostring(lab.name or lab), "neutral")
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

local function gui_header(state: any): Node
	local open = 0
	for _, it in (state.items or {}) do
		if it.kind ~= "worktree" and it.state == "OPEN" then
			open += 1
		end
	end
	return ui.node("row", { key = "guihead", gap = "sm", align = "center" }, {
		ui.node("avatar", { variant = "square", icon = "list", seed = "git-tasks", size = "lg", title = "Git Tasks" }),
		ui.text({ ui.span("Git Tasks", "strong"), ui.span("  " .. tostring(#state.repos) .. if #state.repos == 1 then " repo" else " repos", "muted") }),
		ui.badge(tostring(open) .. " open", if open > 0 then "accent" else "muted"),
	})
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

function views.list(state: any, cx: BlockCx): BlockView
	if #state.repos == 0 then
		local children: { Node } = {
			ui.md("Pick the repositories to follow. Git Tasks reads issues and pull requests through the GitHub CLI (`gh`), like a local Orca-style Tasks view."),
			ui.row({
				button("Choose repositories", "openSettings", { variant = "primary", size = "sm", icon = "folder" }),
				button("Pick from GitHub", "openPicker", { size = "sm", icon = "search" }),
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

	-- One line: every filter is a field dropdown, then group + icon actions.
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
			table.insert(repo_options, { value = repo, label = repo })
		end
		table.insert(controls, with_key(ui.node("select", {
			variant = "field",
			size = "sm",
			label = "Repo",
			value = current_repo,
			options = repo_options,
			placeholder = "All repos",
		}), "repo"))
	end
	table.insert(controls, with_key(ui.node("select", {
		variant = "field",
		size = "sm",
		label = "Sort",
		value = state.filter.sort,
		options = SORT_OPTIONS,
	}), "sort"))
	table.insert(controls, ui.node("switch", {
		key = "group",
		variant = "compact",
		label = "Group",
		title = "Group by repository",
		on = state.filter.group,
	}))
	table.insert(controls, button("", "refresh", { size = "sm", icon = "repeat", variant = "quiet", title = "Refresh" }))
	table.insert(controls, button("", "openSettings", { size = "sm", icon = "sliders", variant = "quiet", title = "Settings" }))
	table.insert(main_children, with_key(ui.node("row", {
		key = "controls",
		gap = "xs",
		align = "center",
	}, controls), "controls"))

	if state.look == "gui" then
		table.insert(main_children, 1, gui_header(state))
		if state.itemsLoading and #(state.items or {}) == 0 then
			table.insert(main_children, with_key(ui.progress(nil, "Loading tasks across " .. #state.repos .. " repositories…"), "loading"))
		elseif state.itemsError and #(state.items or {}) == 0 then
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
		if state.itemsLoading and #(state.items or {}) == 0 then
			table.insert(main_children, with_key(ui.progress(nil, "Loading tasks across " .. #state.repos .. " repositories…"), "loading"))
		elseif state.itemsError and #(state.items or {}) == 0 then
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
	return table.concat(list, ", ")
end

local function detail_header(state: any, item: any): Node
	local detail = state.detail
	local title = if type(detail) == "table" and detail.title and detail.title ~= "" then detail.title else item.title
	local is_draft = item.isDraft or (type(detail) == "table" and detail.isDraft)
	local state_label = if is_draft then "draft" else string.lower(tostring((if type(detail) == "table" and detail.state and detail.state ~= "" then detail.state else item.state) or ""))
	local state_tone = if is_draft then "muted" elseif string.upper(state_label) == "OPEN" then "accent" elseif string.upper(state_label) == "MERGED" then "info" else "muted"
	local kind_label = if item.kind == "pr" then "Pull request" else "Issue"
	local ref = util.item_ref(item)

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
	table.insert(action_rows, ui.row(row_one))
	if #row_two > 0 then
		table.insert(action_rows, ui.row(row_two))
	end
	local children: { Node } = {
		with_key(ui.text({ ui.span(tostring(title or ""), "strong") }), "title"),
	}
	for _, n in action_rows do
		table.insert(children, n)
	end
	if state.busy then
		table.insert(children, ui.text({ ui.span("Working…", "muted") }))
	end
	if state.err and state.err ~= "" then
		table.insert(children, with_key(ui.text({ ui.span(util.safe_text(state.err), "error") }), "err"))
	end
	return ui.card(head_spans, children, { icon = if item.kind == "pr" then "merge" else "inbox" })
end

local function detail_info(state: any, item: any): Node
	local detail = if type(state.detail) == "table" then state.detail else {}
	local labels = detail_labels(detail, item)
	local author = if detail.author and detail.author ~= "" then detail.author else item.author
	local created = if detail.createdAt and detail.createdAt ~= "" then detail.createdAt else item.createdAt
	local updated = if detail.updatedAt and detail.updatedAt ~= "" then detail.updatedAt else item.updatedAt
	local kv: { any } = {
		{ { "Repository" }, { ui.span(item.repo) } },
		{ { "Type" }, { ui.span(if item.kind == "pr" then "Pull request" else "Issue") } },
		{ { "Author" }, { ui.span(tostring(author or "—")) } },
		{ { "Created" }, { ui.span(tostring(created or "—")) } },
		{ { "Updated" }, { ui.span(tostring(updated or "—")) } },
	}
	if (detail.headRefName and detail.headRefName ~= "") or (detail.baseRefName and detail.baseRefName ~= "") then
		local branch = ""
		if detail.headRefName and detail.headRefName ~= "" then
			branch = detail.headRefName
		end
		if detail.baseRefName and detail.baseRefName ~= "" then
			branch = (if branch ~= "" then branch .. " → " else "") .. detail.baseRefName
		end
		table.insert(kv, { { "Branch" }, { ui.span(branch) } })
	end
	if detail.mergeable and detail.mergeable ~= "" and detail.mergeable ~= "UNKNOWN" then
		table.insert(kv, { { "Mergeable" }, { ui.span(string.lower(detail.mergeable)) } })
	end
	table.insert(kv, { { "Labels" }, { ui.span(string_list(labels, "None"), if #labels == 0 then "muted" else "strong") } })
	table.insert(kv, { { "Assignees" }, { ui.span(string_list(detail.assignees, "No one assigned"), if type(detail.assignees) ~= "table" or #detail.assignees == 0 then "muted" else "strong") } })
	table.insert(kv, { { "Reviewers" }, { ui.span(string_list(detail.reviewers, "No reviewers"), if type(detail.reviewers) ~= "table" or #detail.reviewers == 0 then "muted" else "strong") } })

	local checks = if type(detail.checks) == "table" then detail.checks else {}
	local children: { Node } = { ui.kv(kv) }
	if #labels > 0 then
		local badges: { Node } = {}
		for _, l in labels do
			table.insert(badges, ui.badge(tostring(l), "neutral"))
		end
		table.insert(children, ui.row(badges))
	end
	if #checks > 0 then
		local badges: { Node } = {}
		for _, c in checks do
			local conclusion = string.upper(tostring(c.conclusion or c.state or c.status or "pending"))
			local tone = if conclusion == "SUCCESS" or conclusion == "NEUTRAL" or conclusion == "SKIPPED" then "success" elseif conclusion == "FAILURE" or conclusion == "ERROR" or conclusion == "TIMED_OUT" then "error" else "pending"
			table.insert(badges, ui.badge(tostring(c.name or "check") .. " · " .. string.lower(conclusion), tone))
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
		table.insert(children, ui.row({
			button("Confirm merge", "detail.confirmMerge", { variant = "primary", size = "sm", disabled = state.busy }),
			button("Cancel", "detail.cancelMerge", { size = "sm" }),
		}))
	else
		table.insert(children, ui.text({ ui.span("Choose a merge method:", "muted") }))
		table.insert(children, ui.row({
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
	local children: { Node } = {
		ui.text({ ui.span("Worktree: ", "muted"), ui.span(path, "muted") }),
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
					ui.span(if st.branch ~= "" then st.branch else "detached", "strong"),
					if st.dirty then ui.span("  dirty", "warning") else ui.span("  clean", "success"),
					if st.ahead > 0 then ui.span("  ↑" .. tostring(st.ahead), "muted") else "",
					if st.behind > 0 then ui.span("  ↓" .. tostring(st.behind), "muted") else "",
				}),
			}
			if st.base and st.base ~= "" then
				table.insert(info, ui.text({
					ui.span("Changes vs " .. tostring(st.base) .. ": ", "muted"),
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
			table.insert(info, ui.row(btns))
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
		table.insert(children, ui.text({ ui.span("Detail failed: " .. util.safe_text(state.detailError), "error") }))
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
		local head = "@" .. util.safe_text(c.author or "unknown") .. " · " .. util.safe_text(c.createdAt or "")
		local card_children: { Node } = { ui.md(util.sanitize_markdown(c.body), { run = false }) }
		table.insert(children, with_key(ui.card({ ui.span(head, "muted") }, card_children), "c" .. tostring(i)))
	end
	if #comments > shown then
		table.insert(children, ui.text({ ui.span(tostring(#comments - shown) .. " more comments not shown", "muted") }))
	end
	return ui.card({ ui.span("Comments (" .. tostring(#comments) .. ")", "strong") }, children, { icon = "message" })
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
		ui.row({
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
		ui.node("row", { key = "repos_row" }, {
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
		ui.node("row", { key = "roots_row" }, {
			button("Reset clone folders", "settings.resetRoots", { size = "sm" }),
		}),
		with_key(ui.text({ ui.span("Agent command (optional, e.g. omp-sandboxed)", "muted strong") }), "lbl_agent"),
		ui.node("input", {
			key = "agent",
			text = state.settingsAgentText,
			placeholder = "omp-sandboxed",
		}),
		ui.node("row", { key = "actions" }, {
			button("Save", "settings.save", { variant = "primary", size = "sm", icon = "save" }),
			button("Back", "settings.back", { size = "sm", icon = "arrow-left" }),
		}),
	}
	if state.settingsSaved then
		table.insert(main_children, with_key(ui.text({ ui.span("Saved.", "success") }), "saved"))
	end
	if state.err and state.err ~= "" then
		table.insert(main_children, with_key(ui.text({ ui.span(tostring(state.err), "error") }), "err"))
	end
	return {
		main = ui.col(main_children),
		dock = ui.col({
			ui.text({ ui.span("Tab next field  Esc leave field/back  Ctrl+S save  e repositories  r clone folders  a agent command", "dim") }),
		}),
	}
end

local function picker_row(state: any, r: any): Node
	local repo = tostring(r.repo)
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
		if q == "" or string.find(string.lower(tostring(r.repo)), q, 1, true) ~= nil then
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
		ui.node("row", { key = "bar" }, {
			button("Back", "picker.back", { size = "sm", icon = "arrow-left" }),
			button("Refresh", "picker.refresh", { size = "sm", icon = "repeat", busy = state.pickerLoading }),
			with_key(ui.text({ ui.span(#state.repos .. " selected", "muted") }), "count"),
		}),
	}
	if state.pickerLoading and state.pickerRepos == nil then
		table.insert(main_children, with_key(ui.progress(nil, "Loading repositories from GitHub…"), "loading"))
	elseif state.pickerError and state.pickerError ~= "" then
		table.insert(main_children, ui.card({ ui.span("Could not list repositories", "strong") }, {
			ui.text({ ui.span(tostring(state.pickerError), "error") }),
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
		with_key(ui.text({ ui.span(tostring(item.title or ""), "muted") }), "subtitle"),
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
	table.insert(main_children, with_key(ui.row(base_buttons), "base_row"))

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
			ui.text({ ui.span("Branch: " .. tostring(existing_branch), "muted") }),
			ui.row({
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
		table.insert(main_children, with_key(ui.row({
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
			ui.span("No local clone of " .. tostring(item.repo) .. ". Clone into:", "muted"),
		}), "no_clone"))
		table.insert(main_children, with_key(ui.text({ ui.span("Target folder (or path of an existing clone)", "muted strong") }), "lbl_target"))
		table.insert(main_children, ui.node("input", {
			key = "target",
			text = state.setupTarget,
			placeholder = "~/repo",
			icon = "folder",
		}))
		table.insert(main_children, with_key(ui.row({
			button(if state.setupBusy then "Cloning…" elseif state.setupReview then "Clone & start PR review" else "Clone & start " .. kind_label .. " worktree", "setup.clone", {
				variant = "primary",
				size = "sm",
				icon = "download",
				busy = state.setupBusy,
				disabled = state.setupBusy,
			}),
		}), "clone_row"))
	end

	table.insert(main_children, ui.node("row", { key = "nav" }, {
		button("Back", "setup.back", { size = "sm", icon = "arrow-left" }),
	}))

	if state.setupError and state.setupError ~= "" then
		table.insert(main_children, with_key(ui.text({ ui.span(tostring(state.setupError), "error") }), "err"))
	end

	return {
		main = ui.col(main_children),
		dock = ui.col({
			ui.text({ ui.span("Tab next field  Enter primary action  Esc back", "dim") }),
		}),
	}
end

function views.render(state: any, cx: BlockCx): BlockView
	if state.mode == "detail" then
		return views.detail(state, cx)
	elseif state.mode == "settings" then
		return views.settings(state, cx)
	elseif state.mode == "picker" then
		return views.picker(state, cx)
	elseif state.mode == "setup" then
		return views.setup(state, cx)
	end
	return views.list(state, cx)
end

return views
