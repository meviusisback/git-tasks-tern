-- Render functions for the `tasks` block. Pure: no processes or state edits.

local util = require("./util")
local git = require("./git")
local worktree = require("./worktree")
local difflib = require("./diff")
local providers = require("./providers")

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

-- Tern's field primitive (inputs have no inline label prop): `stacked` for
-- multi-line editors; `grid` below for everything else.
local function field_stacked(key: string, label: string, control: Node): Node
	return with_key(ui.node("field", { variant = "stacked", label = label }, { control }), key)
end

-- The PR-details look shared by detail cards and every form: a Tern `field`
-- grid — aligned 12ch label column on the left, value/control on the right,
-- 28px rows. One control or several per row.
local function field_grid(key: string, label: string, control: Node): Node
	return with_key(ui.node("field", { variant = "grid", label = label, labelWidth = "12ch" }, { control }), key)
end

local function field_grid_many(key: string, label: string, controls: { Node }): Node
	return with_key(ui.node("field", { variant = "grid", label = label, labelWidth = "12ch" }, controls), key)
end

-- PR-detail card look for forms: a titled card with an icon around a field grid
-- (same shape as the Details / Description cards in views.detail).
local function section_card(key: string, title: string, icon: string, children: { Node }): Node
	return with_key(ui.card({ ui.span(title, "strong") }, children, { icon = icon }), key)
end

-- Agent card: Provider row plus Model row only when the provider has a
-- catalog (omp/pi discovered, claude/copilot seeds).
local function agent_card(opts: { [string]: any }): Node
	local base = providers.normalize_base(opts.provider)
	local discovered = if type(opts.catalog) == "table" then opts.catalog[base] else nil
	local has_catalog = providers.has_model_catalog(base, discovered)
	local loading = type(opts.loading) == "table" and opts.loading[base] == true
	local rows: { Node } = {
		field_grid("f_" .. opts.keyPrefix .. "Provider", "Provider", with_key(ui.node("select", {
			variant = "field",
			size = "sm",
			aria = "Agent provider",
			basis = "content",
			shrink = 0,
			value = providers.combine(base, opts.sandboxed ~= false),
			options = providers.options(),
			placeholder = "Choose an agent",
			disabled = opts.disabled == true,
		}), opts.keyPrefix .. "Provider")),
	}
	if has_catalog then
		table.insert(rows, field_grid("f_" .. opts.keyPrefix .. "Model", "Model", with_key(ui.node("select", {
			variant = "field",
			size = "sm",
			aria = "Model",
			basis = "content",
			shrink = 0,
			value = providers.effective_model(base, opts.model, discovered),
			options = providers.model_options(base, discovered),
			placeholder = if loading then "Loading…" else "Default",
			disabled = opts.disabled == true,
		}), opts.keyPrefix .. "Model")))
	end
	return section_card(opts.keyPrefix .. "_agent", "Agent", "sliders", rows)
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
	return util.sort_items(util.active_items(filtered), state.filter.sort)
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

-- GUI rendering of one item: a state badge in the card head, a clean
-- author/repository identity row, and state/label details on their own row.
-- motionKey keeps the feed's layout transition stable when filters change.
local function gui_card(item: any, selected: boolean, cols: number): Node
	local token = util.item_token(item)
	local is_pr = item.kind == "pr"
	local is_wt = item.kind == "worktree"
	local full_title = if is_wt then worktree_name(item) else (if worktree.safe_text(item.title, 300) ~= "" then worktree.safe_text(item.title, 300) else "(untitled)")
	local author = worktree.safe_text(tostring(item.author or ""), 100)
	local age = util.fmt_age(item.updatedAt)

	local state_label = ""
	local state_tone: string? = nil
	if is_wt then
		local pr_label, pr_tone = worktree_pr_badge(item)
		if pr_label then
			state_label, state_tone = pr_label, pr_tone
		end
	else
		local st = util.state_text(item)
		if st ~= "" then
			state_label = string.upper(string.sub(st, 1, 1)) .. string.sub(st, 2)
			state_tone = if item.isDraft then "muted" elseif st == "open" then "accent" elseif st == "merged" then "info" else "muted"
		end
	end
	local title = fit_text(full_title, math.max(12, cols - 8 - (if state_label ~= "" then 4 else 0)))
	local children: { Node } = {}

	-- Identity row: author/avatar and age on the left, repository and number
	-- on the right. Worktrees show their checkout path here instead.
	local meta: { Node } = {}
	if is_wt then
		local path = worktree.safe_text(item.path, 500)
		if path ~= "" then
			table.insert(meta, ui.node("avatar", {
				variant = "square",
				icon = "folder",
				seed = tostring(item.path or item.repo or "worktree"),
				size = "sm",
				title = path,
			}))
			table.insert(meta, shrink_text({ ui.span(path, "muted") }))
		end
	else
		if author ~= "" then
			table.insert(meta, ui.node("avatar", { text = author, seed = author, size = "sm", title = "@" .. author }))
			table.insert(meta, shrink_text({ ui.span("@" .. author) }))
		end
	end
	if age ~= "" then
		table.insert(meta, ui.text({ ui.span(age, "muted") }))
	end
	local ref_node: Node? = nil
	if not is_wt then
		local repo = tostring(item.repo or "")
		local number = tonumber(item.number)
		local owner, name = string.match(repo, "^([^/]+)/(.+)$")
		local shown = repo
		-- Avoid repeating the owner when it is already beside the avatar, and
		-- drop it on narrow panes so the identity row stays readable.
		if owner and name and (cols < 56 or (author ~= "" and string.lower(owner) == string.lower(author))) then
			shown = name
		end
		local spans: { any } = {}
		if shown ~= "" then
			table.insert(spans, ui.span(worktree.safe_text(shown, 120), "muted"))
		end
		if number and number > 0 then
			if #spans > 0 then
				table.insert(spans, "  ")
			end
			table.insert(spans, ui.span("#" .. tostring(number), "mono"))
		end
		if #spans > 0 then
			ref_node = shrink_text(spans)
		end
	end
	if ref_node then
		if #meta > 0 then
			table.insert(meta, ui.node("row", { key = "metaSpacer", grow = 1 }))
		end
		table.insert(meta, ref_node)
	end
	if #meta > 0 then
		table.insert(children, ui.node("row", { key = "meta", gap = "sm", align = "center", wrap = true }, meta))
	end

	-- State details and labels occupy their own row; the identity line stays
	-- uncluttered when none of them apply.
	local badges: { Node } = {}
	if is_wt then
		local branch = worktree.safe_text(item.branch, 200)
		if branch ~= "" and branch ~= worktree_name(item) then
			table.insert(badges, ui.badge(branch, "neutral"))
		end
	else
		local rl = util.review_label(item.reviewDecision)
		if rl ~= "" then
			local rl_tone = if rl == "approved" then "success" elseif rl == "changes requested" then "error" else "warning"
			table.insert(badges, ui.badge(rl, rl_tone))
		end
		local cs = util.check_summary(item)
		if cs.tone ~= "none" then
			local ct = if cs.tone == "ok" then "success" elseif cs.tone == "fail" then "error" else "pending"
			table.insert(badges, ui.badge(cs.label, ct))
		end
		if type(item.labels) == "table" then
			for i, lab in item.labels do
				if i > 3 then
					break
				end
				local safe_lab = worktree.safe_text(if type(lab) == "table" then (lab.name or "") else lab, 100)
				if safe_lab ~= "" then
					table.insert(badges, ui.badge(safe_lab, "neutral"))
				end
			end
			if #item.labels > 3 then
				table.insert(badges, ui.text({ ui.span("+" .. tostring(#item.labels - 3) .. " more", "muted") }))
			end
		end
	end
	if #badges > 0 then
		table.insert(children, ui.node("row", { key = "badges", gap = "sm", align = "center", wrap = true }, badges))
	end

	if is_wt then
		table.insert(children, ui.node("row", { key = "wtActions", gap = "sm", align = "center" }, {
			button("View diff", "wt.diff:" .. token, { size = "sm", icon = "diff", keys = { "d" } }),
		}))
		local prompt = worktree_prompt(item)
		if prompt then
			table.insert(children, ui.node("col", { key = "wtPrompt", gap = "sm" }, {
				ui.text({ ui.span(prompt.message, if prompt.highlight then "warning strong" else "info strong") }),
				ui.node("row", { gap = "sm", align = "center", wrap = true }, {
					button("Clean up worktree", "wt.cleanup:" .. token, { size = "sm", variant = if prompt.highlight then "primary" else "default" }),
					button("Keep", "wt.keep:" .. token, { size = "sm" }),
				}),
			}))
		end
	end

	local card_key = "i" .. token
	local props: { [string]: any } = {
		icon = if is_pr then "merge" elseif is_wt then "branch" else "inbox",
		title = full_title,
		selected = selected,
		motionKey = token,
		grow = 1,
		actions = { click = "open:" .. token },
	}
	if state_label ~= "" then
		table.insert(children, with_key(ui.badge(state_label, state_tone), "end"))
		props["end"] = "main.feed.wrap" .. token .. "." .. card_key .. ".end"
	end
	local card = with_key(ui.card({ ui.span(title, "strong") }, children, props), card_key)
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
		gap = "md",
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
		gap = "xs",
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
	local facts: { { label: string, value: Node } } = {}
	local function fact(label: string, value: Node)
		table.insert(facts, { label = label, value = value })
	end
	local function muted(text: string): Node
		return ui.text({ ui.span(text, "muted") })
	end
	fact("Repository", ui.text({ ui.span(if safe_repo ~= "" then safe_repo else "—") }))
	fact("Type", ui.text({ ui.span(if item.kind == "pr" then "Pull request" else "Issue") }))
	fact("Author", ui.text({ ui.span(if safe_author ~= "" then safe_author else "—") }))
	fact("Created", ui.text({ ui.span(if safe_created ~= "" then safe_created else "—") }))
	fact("Updated", ui.text({ ui.span(if safe_updated ~= "" then safe_updated else "—") }))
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
		fact("Branch", ui.text({ ui.span(branch) }))
	end
	local safe_mergeable = worktree.safe_text(detail.mergeable, 20)
	if safe_mergeable ~= "" and string.upper(safe_mergeable) ~= "UNKNOWN" then
		fact("Mergeable", ui.text({ ui.span(string.lower(safe_mergeable)) }))
	end

	local label_badges: { Node } = {}
	for _, l in labels do
		local safe_l = worktree.safe_text(l, 100)
		if safe_l ~= "" then
			table.insert(label_badges, ui.badge(safe_l, "neutral"))
		end
	end
	fact("Labels", if #label_badges > 0 then ui.node("row", { gap = "xs", align = "center", wrap = true }, label_badges) else muted("None"))
	fact("Assignees", if type(detail.assignees) == "table" and #detail.assignees > 0
		then ui.text({ ui.span(string_list(detail.assignees, ""), "strong") })
		else muted("No one assigned"))
	fact("Reviewers", if type(detail.reviewers) == "table" and #detail.reviewers > 0
		then ui.text({ ui.span(string_list(detail.reviewers, ""), "strong") })
		else muted("No reviewers"))

	local checks = if type(detail.checks) == "table" then detail.checks else {}
	if #checks > 0 then
		local badges: { Node } = {}
		for _, c in checks do
			local conclusion = string.upper(worktree.safe_text(c.conclusion or c.state or c.status or "pending", 40))
			local tone = if conclusion == "SUCCESS" or conclusion == "NEUTRAL" or conclusion == "SKIPPED" then "success" elseif conclusion == "FAILURE" or conclusion == "ERROR" or conclusion == "TIMED_OUT" then "error" else "pending"
			local cname = worktree.safe_text(c.name or "check", 100)
			table.insert(badges, ui.badge((if cname ~= "" then cname else "check") .. " · " .. string.lower(conclusion), tone))
		end
		fact("Checks", ui.node("row", { gap = "xs", align = "center", wrap = true }, badges))
	else
		fact("Checks", muted("None"))
	end

	local children: { Node } = {}
	for _, f in facts do
		local key = "info_" .. string.lower((string.gsub(f.label, "%s+", "_")))
		table.insert(children, field_grid(key, f.label, f.value))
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
	local content: Node
	if state.detailLoading and state.detail == nil then
		content = ui.text({ ui.span("Loading…", "muted") })
	elseif state.detailError and state.detailError ~= "" then
		content = ui.col({
			ui.text({ ui.span("Detail failed: " .. worktree.safe_text(state.detailError, 500), "error") }),
			ui.row({ button("Retry", "detail.reload", { size = "sm", icon = "repeat" }) }),
		})
	else
		local body = tostring(detail.body or "")
		if util.trim(body) == "" then
			content = ui.text({ ui.span("No description.", "muted") })
		else
			content = ui.md(util.sanitize_markdown(body), { run = false })
		end
	end
	return ui.card({}, { field_grid("f_description", "Description", content) }, { icon = "doc" })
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
		field_stacked("f_repos", "Repositories (one owner/repo per line, up to 50)", ui.node("editor", {
			key = "repos",
			text = state.settingsReposText,
			placeholder = "owner/repo\nanother-owner/another-repo",
			maxLines = 8,
		})),
		ui.node("row", { key = "repos_row", gap = "xs", align = "center", wrap = true }, {
			button("Pick from GitHub", "settings.pickRepos", { size = "sm", icon = "search" }),
			button("Clear", "settings.clearRepos", { size = "sm", variant = "quiet" }),
		}),
		field_stacked("f_roots", "Clone folders (one per line, ~ allowed, up to 20)", ui.node("editor", {
			key = "roots",
			text = state.settingsRootsText,
			placeholder = "~/repo\n~/repos",
			maxLines = 6,
		})),
		ui.node("row", { key = "roots_row", gap = "xs", align = "center", wrap = true }, {
			button("Reset clone folders", "settings.resetRoots", { size = "sm" }),
		}),
		field_grid("f_agent", "Agent command", ui.node("input", {
			key = "agent",
			text = state.settingsAgentText,
			placeholder = "optional, e.g. omp-sandboxed",
		})),
		ui.node("row", { key = "actions", gap = "xs", align = "center", wrap = true }, {
			button("Back", "settings.back", { size = "sm", icon = "arrow-left" }),
			button("Save", "settings.save", { variant = "primary", size = "sm", icon = "save" }),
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

	-- Inputs live inside Tern `field` rows; ids are main.f_<name>.<input>
	-- (FIELD_IDS in host.luau mirrors this).
	local worktree_fields: { Node } = {
		field_grid("f_branch", "Branch name", ui.node("input", {
			key = "branch",
			text = state.setupBranch,
			placeholder = "issue/123-slug",
			icon = "branch",
		})),
	}

	local base_choices = state.setupBaseChoices or { { value = "", label = "Default branch" } }
	local setup_base_options: { any } = {}
	for _, choice in base_choices do
		table.insert(setup_base_options, { value = choice.value, label = choice.label })
	end
	table.insert(worktree_fields, field_grid("f_base", "From", ui.node("select", {
		variant = "field",
		size = "sm",
		key = "setupBase",
		aria = "Start from",
		basis = "content",
		shrink = 0,
		value = state.setupBase or "",
		options = setup_base_options,
		placeholder = "Default branch",
		disabled = state.setupBusy,
	})))

	table.insert(worktree_fields, field_grid(
		"f_skill",
		if state.setupReview then "Skill (PR review)" else "Skill on start",
		ui.node("input", {
			key = "skill",
			text = state.setupSkill,
			placeholder = "optional",
			icon = "lightbulb",
		})
	))

	if not state.setupCloneRoot then
		table.insert(worktree_fields, field_grid("f_target", "Clone into", ui.node("input", {
			key = "target",
			text = state.setupTarget,
			placeholder = "~/repo",
			icon = "folder",
		})))
	end

	table.insert(main_children, section_card("setup_worktree", "Worktree", "branch", worktree_fields))
	table.insert(main_children, agent_card({
		keyPrefix = "setup",
		provider = state.setupProvider,
		sandboxed = state.setupSandboxed,
		model = state.setupModel,
		catalog = state.modelCatalog,
		loading = state.modelLoading,
		disabled = state.setupBusy == true,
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
		local create_label = if state.setupBusy then "Creating…" elseif state.setupReview then "Create worktree & start PR review" else "Create worktree & open agent"
		table.insert(main_children, with_key(ui.node("row", { gap = "sm", align = "center", wrap = true }, {
			button("Back", "setup.back", { size = "sm", icon = "arrow-left" }),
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
			ui.span("No local clone of " .. worktree.safe_text(item.repo, 200) .. ".", "muted"),
		}), "no_clone"))
		table.insert(main_children, with_key(ui.node("row", { gap = "sm", align = "center", wrap = true }, {
			button("Back", "setup.back", { size = "sm", icon = "arrow-left" }),
			button(if state.setupBusy then "Cloning…" elseif state.setupReview then "Clone & start PR review" else "Clone & start " .. kind_label .. " worktree", "setup.clone", {
				variant = "primary",
				size = "sm",
				icon = "download",
				busy = state.setupBusy,
				disabled = state.setupBusy,
			}),
		}), "clone_row"))
	end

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
	local main_children: { Node } = {}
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
			button("New repo", "newRepo", { size = "sm", icon = "plus" }),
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
	local worktree_fields: { Node } = {}
	-- Repository picker and New repo share one field row, like a detail fact.
	table.insert(worktree_fields, field_grid_many("f_repo", "Repository", {
		with_key(ui.node("select", {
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
		}), "nwRepo"),
		button("New repo", "newRepo", { size = "sm", icon = "plus", disabled = state.nwBusy or state.nwCloning }),
	}))

	if selected_entry and selected_entry.missing then
		local root = if state.cloneRoots[1] then state.cloneRoots[1] else util.DEFAULT_CLONE_ROOTS[1]
		local safe_repo = worktree.safe_text(selected_entry.repo, 200)
		local repo_name = string.match(safe_repo, "^[^/]+/(.+)$") or safe_repo
		table.insert(worktree_fields, with_key(ui.text({
			ui.span("Not cloned locally. Clone it into " .. worktree.safe_text(root, 500) .. "/" .. repo_name .. " first.", "warning"),
		}), "nw_missing"))
		table.insert(worktree_fields, ui.node("row", { gap = "sm", align = "center", wrap = true }, {
			button(if state.nwCloning then "Cloning…" else "Clone first", "newWorktree.cloneFirst", {
				size = "sm",
				icon = "download",
				variant = "primary",
				busy = state.nwCloning,
				disabled = state.nwCloning or state.nwBusy,
			}),
		}))
	end

	local base_options: { any } = {}
	for _, ref in (state.nwBaseRefs or {}) do
		table.insert(base_options, { value = ref, label = ref })
	end
	local missing_local = selected_entry ~= nil and selected_entry.missing == true
	table.insert(worktree_fields, field_grid("f_base", "From", ui.node("select", {
		variant = "field",
		size = "sm",
		key = "nwBase",
		aria = "Base branch",
		basis = "content",
		shrink = 0,
		value = state.nwBase or "",
		options = base_options,
		placeholder = if state.nwBaseLoading then "Loading…" else "Choose a base branch",
		disabled = state.nwBaseLoading or state.nwBusy or missing_local,
	})))

	if state.nwBaseLoading then
		table.insert(worktree_fields, with_key(ui.text({ ui.span("Loading branches…", "muted") }), "nw_baseloading"))
	elseif state.nwBaseError and state.nwBaseError ~= "" then
		table.insert(worktree_fields, with_key(ui.text({ ui.span(tostring(state.nwBaseError), "warning") }), "nw_baseerr"))
	end

	table.insert(worktree_fields, field_grid("f_note", "Note", ui.node("input", {
		key = "nwNote",
		text = state.nwNote or "",
		placeholder = "What are you working on? (optional)",
		icon = "file",
	})))

	table.insert(main_children, section_card("nw_worktree", "Worktree", "branch", worktree_fields))
	table.insert(main_children, agent_card({
		keyPrefix = "nw",
		provider = state.nwProvider,
		sandboxed = state.nwSandboxed,
		model = state.nwModel,
		catalog = state.modelCatalog,
		loading = state.modelLoading,
		disabled = state.nwCloning == true or state.nwBusy == true,
	}))

	local has_actions = selected_entry ~= nil and not selected_entry.missing
	if has_actions then
		local can_create = not state.nwBusy and not state.nwBaseLoading and (state.nwBase or "") ~= ""
		table.insert(main_children, with_key(ui.node("row", { gap = "sm", align = "center", wrap = true }, {
			button("Back", "newWorktree.back", { size = "sm", icon = "arrow-left", disabled = state.nwBusy or state.nwCloning }),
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
	else
		table.insert(main_children, ui.node("row", { key = "nav", gap = "xs", align = "center", wrap = true }, {
			button("Back", "newWorktree.back", { size = "sm", icon = "arrow-left", disabled = state.nwBusy or state.nwCloning }),
		}))
	end

	local hint = if state.nwRepoOpen
		then "Type to filter  ↑↓ move  Enter select  Esc close"
		else "Tab note field  / find repository  Esc back"
	return {
		main = ui.col(main_children),
		dock = ui.col({
			ui.text({ ui.span(hint, "dim") }),
		}),
	}
end

function views.new_repo(state: any, _cx: BlockCx): BlockView
	local main_children: { Node } = {
		with_key(ui.text({ ui.span("New repo", "strong") }), "title"),
	}
	if state.nrError and state.nrError ~= "" then
		table.insert(main_children, with_key(ui.text({ ui.span(worktree.safe_text(state.nrError, 500), "error") }), "err"))
	end
	local repo_fields: { Node } = {
		field_grid("f_nrName", "Folder name", ui.node("input", {
			key = "nrName",
			text = state.nrName or "",
			placeholder = "my-project",
			icon = "folder",
		})),
	}
	local root_options: { any } = {}
	for _, root in (state.cloneRoots or {}) do
		table.insert(root_options, { value = root, label = root })
	end
	table.insert(repo_fields, field_grid("f_nrRoot", "Under", ui.node("select", {
		variant = "field",
		size = "sm",
		key = "nrRoot",
		aria = "Clone folder",
		basis = "content",
		shrink = 0,
		value = state.nrRoot or "",
		options = root_options,
		placeholder = "Choose a folder…",
		disabled = state.nrBusy,
	})))
	local nr_name = util.trim(state.nrName or "")
	table.insert(repo_fields, with_key(ui.text({
		ui.span("Will create: ", "muted"),
		ui.span(tostring(state.nrRoot or "") .. "/" .. (if nr_name ~= "" then worktree.safe_text(nr_name, 100) else "<name>"), "mono"),
	}), "nr_where"))
	table.insert(main_children, section_card("nr_repo", "Repository", "folder", repo_fields))
	table.insert(main_children, agent_card({
		keyPrefix = "nr",
		provider = state.nrProvider,
		sandboxed = state.nrSandboxed,
		model = state.nrModel,
		catalog = state.modelCatalog,
		loading = state.modelLoading,
		disabled = state.nrBusy == true,
	}))
	table.insert(main_children, with_key(ui.node("row", { gap = "sm", align = "center", wrap = true }, {
		button("Back", "newRepo.back", { size = "sm", icon = "arrow-left", disabled = state.nrBusy }),
		button(if state.nrBusy then "Creating…" else "Create & open", "newRepo.createOpen", {
			variant = "primary",
			size = "sm",
			icon = "branch",
			busy = state.nrBusy,
			disabled = state.nrBusy,
		}),
		button("Create only", "newRepo.createOnly", {
			size = "sm",
			icon = "branch",
			disabled = state.nrBusy,
		}),
	}), "nr_actions"))
	return {
		main = ui.col(main_children),
		dock = ui.col({
			ui.text({ ui.span("Tab name field  Esc back to new worktree", "dim") }),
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
		button("Cancel", "wt.renameCancel", { size = "sm", icon = "arrow-left" }),
		button("Save", "wt.renameSave", { variant = "primary", size = "sm", icon = "save" }),
		button("Reset to auto", "wt.renameReset", { size = "sm" }),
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
	local actions: { Node } = {
		button("Cancel", "cleanup.cancel", { size = "sm", icon = "arrow-left", disabled = state.cleanupBusy }),
	}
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

local function diff_file_card(state: any, file: any, index: number): Node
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
			ui.text({ ui.span("Patch not loaded — load it on demand.", "muted") }),
			diff_button("Load patch", "diff.load=" .. token, { size = "sm" }),
		}), "placeholder"))
	end

	local head: { any } = {
		ui.span(path_text, "strong"),
		ui.span("  "),
		ui.span(status_text, difflib.status_tone(file.status)),
		ui.span("  "),
		ui.span("+" .. tostring(adds), "ins"),
		ui.span(" "),
		ui.span("-" .. tostring(dels), "del"),
	}
	return ui.node("section", {
		key = card_key,
		collapsible = true,
		collapsed = not expanded,
		head = head,
		title = worktree.safe_text(file.path, 500),
	}, body)
end

function views.diff(state: any, _cx: BlockCx, opts: any?): BlockView
	local o = if type(opts) == "table" then opts else {}
	local popped = o.popped == true
	local visible = difflib.visible_files(state.diffFiles or {}, state.diffHideTests == true)
	local totals = difflib.totals(visible)
	local tree_open = state.diffTreeOpen == true
	local mode = if state.diffMode == "split" then "split" else "unified"
	local expanded_map = if type(state.diffExpanded) == "table" then state.diffExpanded else {}
	local all_collapsed = true
	for _, f in visible do
		if type(f) == "table" and expanded_map[f.path] == true then
			all_collapsed = false
			break
		end
	end

	local left: { Node } = {}
	if not popped then
		table.insert(left, diff_button("", "diff.back", {
			size = "sm",
			icon = "arrow-left",
			variant = "quiet",
			title = "Back to tasks (Esc)",
		}))
	end
	table.insert(left, ui.node("tabs", {
		key = "diffScope",
		variant = "segmented",
		active = state.diffScope or "uncommitted",
		items = {
			{ id = "uncommitted", label = "Uncommitted" },
			{ id = "branch", label = "Branch" },
			{ id = "commits", label = "Commits" },
		},
	}))
	if state.diffScope == "branch" then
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
		table.insert(left, ui.node("select", {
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
			table.insert(left, ui.text({ ui.span("Base refs: " .. worktree.safe_text(state.diffBaseError, 200), "warning") }))
		end
	elseif state.diffScope == "commits" then
		local commit_options: { any } = {}
		for _, c in state.diffCommits or {} do
			if type(c) == "table" and type(c.sha) == "string" then
				table.insert(commit_options, {
					value = c.sha,
					label = worktree.safe_text(c.short, 16) .. " " .. worktree.safe_text(c.subject, 100),
				})
			end
		end
		table.insert(left, ui.node("select", {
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
			table.insert(left, ui.text({ ui.span("Commits: " .. worktree.safe_text(state.diffCommitsError, 200), "warning") }))
		end
	end

	local right: { Node } = {}
	table.insert(right, ui.text({
		ui.span("+" .. tostring(totals.adds), "ins"),
		" ",
		ui.span("-" .. tostring(totals.dels), "del"),
		"  ",
		ui.span(tostring(totals.count) .. if totals.count == 1 then " file" else " files", "muted"),
	}))
	table.insert(right, ui.node("buttons", { key = "diffLayoutMode", variant = "joined", size = "sm", label = "Diff layout" }, {
		diff_button("", "diff.mode=unified", { icon = "unified", title = "Unified diff view", on = mode == "unified" }),
		diff_button("", "diff.mode=split", { icon = "split", title = "Split diff view", on = mode == "split" }),
	}))
	local tools: { Node } = {}
	table.insert(tools, diff_button("", "diff.refresh", {
		icon = "repeat",
		title = "Refresh diff (r)",
		busy = state.diffLoading == true,
	}))
	if #visible > 0 then
		table.insert(tools, diff_button("", if all_collapsed then "diff.expandAll" else "diff.collapseAll", {
			icon = if all_collapsed then "expand" else "shrink",
			title = if all_collapsed then "Expand all files" else "Collapse all files",
		}))
	end
	table.insert(tools, diff_button("", "diff.toggleWrap", {
		icon = "align-justify",
		title = if state.diffWrap ~= false then "Disable line wrapping" else "Enable line wrapping",
		on = state.diffWrap ~= false,
	}))
	table.insert(tools, diff_button("", "diff.toggleWhitespace", {
		icon = "eraser",
		title = if state.diffHideWhitespace == true then "Show whitespace changes" else "Hide whitespace changes",
		on = state.diffHideWhitespace == true,
	}))
	if difflib.has_tests(state.diffFiles or {}) then
		table.insert(tools, diff_button("", "diff.toggleTests", {
			icon = "list-checks",
			title = if state.diffHideTests == true then "Show test files" else "Hide test files",
			on = state.diffHideTests == true,
		}))
	end
	if #visible > 0 then
		table.insert(tools, diff_button("", "diff.toggleTree", {
			icon = "tree",
			title = if tree_open then "Hide file tree" else "Show file tree",
			on = tree_open,
		}))
	end
	if not popped then
		table.insert(tools, diff_button("", "diff.popout", {
			icon = "pip",
			title = "Open in dedicated diff block",
		}))
	end
	table.insert(right, ui.node("buttons", { key = "diffTools", variant = "toolbar", size = "sm", label = "Diff tools" }, tools))

	local header = ui.node("row", { key = "header", gap = "sm", align = "center", wrap = true }, {
		ui.node("row", { key = "diffLeft", gap = "xs", align = "center", wrap = true }, left),
		ui.node("row", { key = "diffSpace", grow = 1 }),
		ui.node("row", { key = "diffRight", gap = "xs", align = "center", wrap = true }, right),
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
		local files: { Node } = {}
		for i, f in state.diffFiles or {} do
			if type(f) == "table" and (state.diffHideTests ~= true or not f.test) then
				table.insert(files, diff_file_card(state, f, i))
			end
		end
		local files_col = ui.node("col", { key = "files", gap = "sm" }, files)
		local tree_nodes = diff_tree_nodes(difflib.build_tree(visible))
		body = ui.node("split", {
			key = "body",
			variant = "hairline",
			sizes = { 0.64, 0.36 },
			min = { "34ch", "22ch" },
		}, {
			files_col,
			ui.node("tree", { key = "diffTree", nodes = tree_nodes }),
		})
	else
		local files: { Node } = {}
		for i, f in state.diffFiles or {} do
			if type(f) == "table" and (state.diffHideTests ~= true or not f.test) then
				table.insert(files, diff_file_card(state, f, i))
			end
		end
		body = ui.node("col", { key = "body", gap = "sm" }, files)
	end

	local main_children: { Node } = { header, body }
	local notes = if type(state.diffReviewNotes) == "table" then state.diffReviewNotes else {}
	if #notes > 0 then
		return {
			main = ui.col(main_children),
			dock = ui.col({
				ui.node("row", { key = "notes", gap = "xs", align = "center", wrap = true }, {
					ui.text({ ui.span(tostring(#notes) .. if #notes == 1 then " review note queued" else " review notes queued", "muted") }),
					diff_button("Copy notes", "diff.copyNotes", { size = "sm", icon = "copy" }),
					diff_button("Clear", "diff.clearNotes", { size = "sm", variant = "quiet" }),
				}),
			}),
		}
	end
	return { main = ui.col(main_children) }
end

function views.start_recent_repos(state: any): { string }
	local out: { string } = {}
	local seen: { [string]: boolean } = {}
	local list = if type(state.recentRepos) == "table" then state.recentRepos else {}
	for _, raw in list do
		if type(raw) == "string" and raw ~= "No project" and util.repo_ok(raw) then
			local key = string.lower(raw)
			if not seen[key] then
				seen[key] = true
				table.insert(out, raw)
				if #out >= 5 then
					break
				end
			end
		end
	end
	return out
end

function views.start_repo_entries(state: any): { any }
	local query = if type(state.startRepoQuery) == "string" then state.startRepoQuery else ""
	return util.start_repo_entries(state.repos, state.startCloneList, state.recentRepos, query)
end

function views.start(state: any, _cx: BlockCx): BlockView
	local mode = state.startMode or "worktree"
	if mode ~= "pr" and mode ~= "worktree" and mode ~= "repo" then
		mode = "worktree"
	end
	local repo = state.startRepo or ""
	local query = if type(state.startRepoQuery) == "string" then state.startRepoQuery else ""
	local repo_entries = views.start_repo_entries(state)
	local total_repos = #util.start_repo_entries(state.repos, state.startCloneList, state.recentRepos, nil)
	local recent_list = views.start_recent_repos(state)
	local function mode_chip(label: string, value: string, icon: string): Node
		return button(label, "start.mode=" .. value, {
			size = "sm",
			icon = icon,
			variant = if mode == value then "primary" else "default",
			role = "start-chip",
			basis = "content",
			shrink = 0,
		})
	end
	local placeholder = if mode == "pr"
		then "Search pull requests and issues…"
		elseif mode == "repo"
		then "Folder name (optional), e.g. my-project"
		else "Describe a task — / for skills, @ for files"
	local repo_options: { any } = {}
	for _, e in repo_entries do
		local safe_repo = worktree.safe_text(e.repo, 200)
		table.insert(repo_options, {
			value = e.repo,
			label = safe_repo,
			detail = if e.is_local then "local clone" else "not cloned locally",
			group = if query == "" then (if e.recent then "Recent" else "Repositories") else nil,
		})
	end
	local hero = ui.node("col", {
		key = "starthero",
		role = "start-hero",
		gap = "xs",
		align = "center",
	}, {
		with_key(ui.node("text", {
			role = "start-title",
			spans = { ui.span("What should we work on?", "strong") },
		}), "start_title"),
		with_key(ui.node("text", {
			role = "start-subtitle",
			spans = { ui.span("Start a new thread from a PR or issue, a fresh worktree, or a new repository.", "muted") },
		}), "start_subtitle"),
	})
	local chips = ui.node("row", {
		key = "startchips",
		role = "start-chips",
		gap = "xs",
		align = "center",
		justify = "center",
		wrap = true,
	}, {
		mode_chip("From a PR or issue", "pr", "list"),
		mode_chip("New worktree", "worktree", "branch"),
		mode_chip("New repo", "repo", "folder"),
	})
	local repo_control: Node? = nil
	if mode ~= "repo" then
		if total_repos > 0 then
			repo_control = with_key(ui.node("select", {
				variant = "field",
				size = "sm",
				aria = "Repository",
				search = true,
				open = state.startRepoOpen == true,
				active = state.startRepoActive,
				query = query,
				total = total_repos,
				value = repo,
				options = repo_options,
				placeholder = "Find a repository…",
				empty = "No matching repositories",
			}), "startRepo")
		else
			repo_control = button("Follow repos", "openPicker", {
				size = "sm",
				icon = "plus",
				title = "Choose repositories to follow",
				aria = "Follow repositories",
			})
		end
	end
	local bar_left_children: { Node } = {}
	if repo_control then
		table.insert(bar_left_children, repo_control)
	end
	local start_base = providers.normalize_base(state.startProvider)
	local start_discovered = if type(state.modelCatalog) == "table" then state.modelCatalog[start_base] else nil
	local start_loading = type(state.modelLoading) == "table" and state.modelLoading[start_base] == true
	table.insert(bar_left_children, with_key(ui.node("select", {
		variant = "field",
		size = "sm",
		aria = "Agent",
		title = "Agent",
		basis = "content",
		shrink = 0,
		value = providers.combine(start_base, state.startSandboxed ~= false),
		options = providers.options(),
		placeholder = "Agent",
	}), "startProvider"))
	if providers.has_model_catalog(start_base, start_discovered) then
		table.insert(bar_left_children, with_key(ui.node("select", {
			variant = "field",
			size = "sm",
			aria = "Model",
			title = "Model",
			basis = "content",
			shrink = 0,
			value = providers.effective_model(start_base, state.startModel, start_discovered),
			options = providers.model_options(start_base, start_discovered),
			placeholder = if start_loading then "Loading…" else "Default",
		}), "startModel"))
	end
	local bar_right_children: { Node } = {}
	if mode == "worktree" then
		table.insert(bar_right_children, button("Skills", "start.skills", {
			size = "sm",
			variant = "quiet",
			icon = "sparkle",
			title = "Insert a skill (/)",
		}))
		table.insert(bar_right_children, button("Files", "start.files", {
			size = "sm",
			variant = "quiet",
			icon = "file",
			title = "Attach a file (@)",
		}))
	end
	table.insert(bar_right_children, button("Start", "start.go", {
		size = "sm",
		variant = "primary",
		icon = "arrow-up",
		role = "start-submit",
		title = "Start",
		basis = "content",
		shrink = 0,
	}))
	local composer_children: { Node } = {
		ui.node("editor", {
			key = "startPrompt",
			role = "start-input",
			aria = "Task prompt",
			text = state.startPrompt or "",
			cursor = util.utf16_clamp(state.startPrompt or "", state.startPromptCursor),
			placeholder = placeholder,
			maxLines = 8,
		}),
	}
	local start_images = if mode == "worktree" and type(state.startImages) == "table" then state.startImages else {}
	if #start_images > 0 then
		local pills: { Node } = {}
		for i, image in start_images do
			local raw_name = if type(image) == "table" and type(image.name) == "string" and image.name ~= ""
				then image.name
				else util.basename(type(image) == "table" and tostring(image.path or "") or "")
			local name = worktree.safe_text(raw_name, 80)
			if name == "" then
				name = "image"
			end
			table.insert(pills, ui.node("attachment", {
				key = if type(image) == "table" and type(image.id) == "string" and image.id ~= "" then image.id else "img" .. tostring(i),
				variant = "pill",
				name = name,
				mime = if type(image) == "table" and type(image.mime) == "string" then image.mime else nil,
				size = if type(image) == "table" and type(image.size) == "number" then image.size else nil,
				removable = true,
				role = "start-image",
			}))
		end
		table.insert(composer_children, ui.node("row", {
			key = "startimages",
			role = "start-images",
			gap = "xs",
			align = "center",
			wrap = true,
		}, pills))
	end
	table.insert(composer_children, ui.node("row", {
		key = "startcomposerbar",
		role = "start-composer-bar",
		gap = "sm",
		align = "center",
		justify = "between",
		wrap = true,
	}, {
		ui.node("row", { key = "startcomposerleft", gap = "xs", align = "center", wrap = true }, bar_left_children),
		ui.node("row", { key = "startcomposerright", gap = "xs", align = "center" }, bar_right_children),
	}))
	if type(state.startError) == "string" and state.startError ~= "" then
		table.insert(composer_children, with_key(ui.text({
			ui.span(worktree.safe_text(state.startError, 300), "error"),
		}), "starterror"))
	end
	if type(state.startCloneError) == "string" and state.startCloneError ~= "" then
		table.insert(composer_children, with_key(ui.text({
			ui.span("Local clone scan: " .. worktree.safe_text(state.startCloneError, 240), "warning"),
		}), "startcloneerror"))
	end
	local composer = ui.node("col", {
		key = "startcomposer",
		role = "start-composer",
		gap = "sm",
		align = "stretch",
	}, composer_children)
	local recent_row: Node? = nil
	if mode ~= "repo" and #recent_list > 0 then
		local chips_children: { Node } = {
			with_key(ui.text({ ui.span("Recent", "muted strong") }), "startrecentlabel"),
		}
		for i, r in recent_list do
			local safe_repo = worktree.safe_text(r, 200)
			local short = worktree.safe_text(string.match(safe_repo, "^[^/]+/(.+)$") or safe_repo, 40)
			local selected = r == repo
			table.insert(chips_children, with_key(button(short, "start.recent=" .. r, {
				size = "sm",
				variant = "quiet",
				on = selected,
				role = "start-recent-chip",
				title = safe_repo,
				aria = "Use repository " .. safe_repo,
			}), "recent" .. tostring(i)))
		end
		recent_row = ui.node("row", {
			key = "startrecent",
			role = "start-recent",
			gap = "xs",
			align = "center",
			wrap = true,
		}, chips_children)
	end
	local completion: Node? = nil
	if state.startCompKind == "skill" or state.startCompKind == "file" then
		local kind = state.startCompKind
		local items: { Node } = {}
		local selected = math.clamp(tonumber(state.startCompSelected) or 1, 1, math.max(#(state.startCompItems or {}), 1))
		for i, it in (state.startCompItems or {}) do
			table.insert(items, ui.node("item", {
				key = "c" .. tostring(i),
				label = { ui.span(worktree.safe_text(it.label or "", 240), if i == selected then "strong" else nil) },
				value = { ui.span(worktree.safe_text(it.detail or "", 120), "muted") },
				icon = it.icon,
			}))
		end
		local selected_id = if #items > 0
			then "main.startpage.startcompwrap.startcomp.c" .. tostring(math.min(selected, #items))
			else nil
		local message = if type(state.startCompMessage) == "string" and state.startCompMessage ~= ""
			then worktree.safe_text(state.startCompMessage, 160)
			else if #items == 0 then "No matches" else nil
		local header = if kind == "skill"
			then "Skills — type to filter, Enter inserts, Esc closes"
			else "Files — type to filter, Enter attaches, Esc closes"
		local comp_children: { Node } = {
			with_key(ui.text({ ui.span(header, "muted") }), "startcomphead"),
		}
		if #items > 0 and message then
			table.insert(comp_children, with_key(ui.text({ ui.span(message, "muted") }), "startcompmsg"))
		end
		table.insert(comp_children, ui.node("list", {
			key = "startcomp",
			role = "start-comp-list",
			selected = selected_id,
			filter = state.startCompQuery or "",
			max = { lines = 6 },
			empty = { ui.span(message or "No matches", "muted") },
		}, items))
		completion = ui.node("col", {
			key = "startcompwrap",
			role = "start-completions",
			gap = "xs",
			align = "stretch",
		}, comp_children)
	end
	local footer = ui.node("row", {
		key = "startfooter",
		role = "start-footer",
		gap = "sm",
		align = "center",
		justify = "end",
		wrap = true,
	}, {
		with_key(button("Settings", "openSettings", {
			size = "sm",
			variant = "quiet",
			icon = "sliders",
			title = "Repositories and settings",
			aria = "Repositories and settings",
		}), "startSettings"),
	})
	local page_children: { Node } = { hero, chips, composer }
	if recent_row then
		table.insert(page_children, recent_row)
	end
	if completion then
		table.insert(page_children, completion)
	end
	table.insert(page_children, footer)
	local hint = if state.startRepoOpen
		then "Type to filter repositories  ↑↓ move  Enter select  Esc close"
		elseif mode == "pr"
		then "Type a PR or issue search  Enter search  Esc close"
		elseif mode == "repo"
		then "Type a folder name  Enter create  Esc close"
		else "Enter start  Shift+Enter newline  / skills  @ files  Esc close"
	return {
		main = ui.col({
			ui.node("col", {
				key = "startpage",
				role = "start-page",
				gap = "md",
				align = "stretch",
			}, page_children),
		}),
		dock = ui.col({
			ui.text({ ui.span(hint, "dim") }),
		}),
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
	elseif state.mode == "newRepo" then
		return views.new_repo(state, cx)
	elseif state.mode == "renameWorktree" then
		return views.rename_worktree(state, cx)
	elseif state.mode == "cleanup" then
		return views.cleanup(state, cx)
	elseif state.mode == "start" then
		return views.start(state, cx)
	end
	return views.list(state, cx)
end

return views
