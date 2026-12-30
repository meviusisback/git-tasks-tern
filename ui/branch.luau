--!nocheck
-- Sidebar branch panel UI bundle: renders the host-supplied model and sends
-- validated panel actions back to the window half. It does no I/O itself.

local current = nil
local pending_merge = nil
local pending_settle = false
local last_merge_prompt = nil
local open_merge_menu = nil

local function hidden(ui, key, base, hide)
	if hide then
		ui.classes(key, base .. " bp-hidden")
	else
		ui.classes(key, base)
	end
end

local function tone_class(tone)
	local t = tostring(tone or "muted")
	if t == "ok" or t == "bad" or t == "warn" or t == "accent" then
		return "tone-" .. t
	end
	return "tone-muted"
end

local function update(ui, m)
	current = m or {}
	local model = current
	local active = model.active == true
	local busy = model.busy == true
	local collapsed = model.collapsed == true
	local agent_active = tostring(model.agentActive or "")
	local root_class = "branch-panel"
		.. (if active then "" else " bp-inactive")
		.. (if collapsed then " bp-collapsed" else "")
		.. (if busy then " bp-busy" else "")
		.. (if agent_active ~= "" then " bp-agent-active" else "")
	ui.classes("root", root_class)
	ui.attr("root", "aria-busy", if busy then "true" else "false")
	ui.attr("root", "data-active", if active then "true" else "false")
	ui.attr("root", "data-busy", if busy then "true" else "false")
	ui.attr("root", "data-pr-loading", if model.prLoading == true then "true" else "false")
	local pr_attr = "none"
	if type(model.pr) == "table" then
		pr_attr = string.lower(tostring(model.pr.state or ""))
		if pr_attr == "" then
			pr_attr = "unknown"
		end
	end
	ui.attr("root", "data-pr-state", pr_attr)
	ui.attr("root", "data-settled", if model.settled == true then "true" else "false")
	ui.attr("root", "data-agent-active", agent_active)
	if not active then
		return
	end

	ui.attr("chev", "aria-expanded", if collapsed then "false" else "true")
	ui.text("chev", if collapsed then "▸" else "▾")

	local repo = tostring(model.repo or "")
	local repo_label = if repo ~= "" then repo else "git checkout"
	local repo_url = tostring(model.repoUrl or "")
	ui.text("repo", repo_label)
	ui.attr("repo", "title", repo)
	hidden(ui, "repoLink", "bp-gh", repo_url == "")
	if repo_url ~= "" then
		ui.attr("repoLink", "title", "Open " .. repo_url .. " on GitHub")
		ui.attr("repoLink", "aria-label", "Open " .. repo .. " on GitHub")
	else
		ui.attr("repoLink", "title", "")
		ui.attr("repoLink", "aria-label", "")
	end
	local repo_initial = string.upper(string.sub(repo ~= "" and repo or "G", 1, 1))
	if repo_initial == "" then
		repo_initial = "G"
	end
	ui.text("repoIcon", repo_initial)

	local branch = tostring(model.branch or "")
	ui.text("branch", if branch ~= "" then branch else "detached")
	ui.attr("branch", "title", branch)

	local summary = tostring(model.summary or "")
	local sync = tostring(model.sync or "")
	local head_meta = summary
	if sync ~= "" and head_meta ~= "" then
		head_meta ..= " · " .. sync
	elseif sync ~= "" then
		head_meta = sync
	end
	ui.text("headMeta", head_meta)

	ui.text("status", summary)
	ui.classes("status", "bp-pill " .. tone_class(model.summaryTone))
	if sync ~= "" then
		ui.text("sync", sync)
		hidden(ui, "sync", "bp-meta", false)
	else
		ui.text("sync", "")
		hidden(ui, "sync", "bp-meta", true)
	end

	local has_diff = model.hasDiff == true
	local adds = math.max(0, tonumber(model.adds) or 0)
	local dels = math.max(0, tonumber(model.dels) or 0)
	local changes = math.max(0, tonumber(model.changes) or 0)
	local ext_changes = math.max(0, tonumber(model.untracked) or 0)
	local base = tostring(model.base or "")
	local show_stats = adds > 0 or dels > 0
	local diff_parts: { string } = {}
	local file_count = math.max(changes, ext_changes)
	if file_count > 0 then
		table.insert(diff_parts, tostring(file_count) .. (if file_count == 1 then " file" else " files"))
	end
	if base ~= "" then
		table.insert(diff_parts, "vs " .. base)
	end
	local diff_meta = table.concat(diff_parts, " · ")

	local pr = if type(model.pr) == "table" then model.pr else nil
	-- The diff summary lives in the PR box when a PR is shown; otherwise it
	-- stays in the branch summary. Never render both at once.
	hidden(ui, "diffRow", "bp-row bp-diff-row", not has_diff or pr ~= nil)
	if has_diff and pr == nil then
		if show_stats then
			hidden(ui, "diffAdds", "bp-adds", false)
			hidden(ui, "diffDels", "bp-dels", false)
			ui.text("diffAdds", "+" .. tostring(adds))
			ui.text("diffDels", "-" .. tostring(dels))
		else
			hidden(ui, "diffAdds", "bp-adds", true)
			hidden(ui, "diffDels", "bp-dels", true)
			ui.text("diffAdds", "")
			ui.text("diffDels", "")
		end
		ui.text("diffBase", diff_meta)
	end

	hidden(ui, "prBox", "bp-pr", pr == nil)
	if pr ~= nil then
		local number = tostring(pr.number or "")
		ui.text("prBadge", "PR #" .. number)
		local state = string.lower(tostring(pr.state or ""))
		if pr.draft == true then
			state = "draft"
		end
		ui.text("prState", state)
		local state_tone = "accent"
		if pr.draft == true then
			state_tone = "warn"
		elseif state == "merged" then
			state_tone = "ok"
		elseif state == "closed" then
			state_tone = "muted"
		end
		ui.classes("prState", "bp-pr-state " .. tone_class(state_tone))

		local title = tostring(pr.title or "")
		ui.text("prTitle", title)
		if title ~= "" then
			ui.attr("prTitle", "title", title)
		else
			ui.unset("prTitle", "title")
		end

		local checks = if type(pr.checks) == "table" then pr.checks else nil
		local checks_label = if checks then tostring(checks.label or "") else ""
		local review = tostring(pr.review or "")
		local has_meta = checks_label ~= "" or review ~= ""
		hidden(ui, "prMeta", "bp-pr-meta-row", not has_meta)
		if checks_label ~= "" then
			ui.text("checks", checks_label)
			ui.classes("checks", "bp-pr-meta " .. tone_class(checks and checks.tone or "muted"))
			hidden(ui, "checks", "bp-pr-meta " .. tone_class(checks and checks.tone or "muted"), false)
		else
			ui.text("checks", "")
			hidden(ui, "checks", "bp-pr-meta", true)
		end
		if review ~= "" then
			ui.text("review", review)
			ui.classes("review", "bp-pr-meta " .. tone_class(pr.reviewTone))
			hidden(ui, "review", "bp-pr-meta " .. tone_class(pr.reviewTone), false)
		else
			ui.text("review", "")
			hidden(ui, "review", "bp-pr-meta", true)
		end

		hidden(ui, "prDiff", "bp-pr-diff-row", not has_diff)
		if has_diff then
			if show_stats then
				hidden(ui, "prDiffAdds", "bp-adds", false)
				hidden(ui, "prDiffDels", "bp-dels", false)
				ui.text("prDiffAdds", "+" .. tostring(adds))
				ui.text("prDiffDels", "-" .. tostring(dels))
			else
				hidden(ui, "prDiffAdds", "bp-adds", true)
				hidden(ui, "prDiffDels", "bp-dels", true)
				ui.text("prDiffAdds", "")
				ui.text("prDiffDels", "")
			end
			ui.text("prDiffMeta", diff_meta)
		end
	end

	local checking = model.prLoading == true and pr == nil
	hidden(ui, "checking", "bp-meta bp-checking", not checking)
	ui.text("checking", if checking then "Checking GitHub PR…" else "")

	local pr_error = tostring(model.prError or "")
	hidden(ui, "error", "bp-error", pr_error == "")
	ui.text("error", pr_error)

	local notice = if type(model.notice) == "table" then model.notice else nil
	local notice_text = if notice then tostring(notice.text or "") else ""
	hidden(ui, "notice", "bp-notice " .. tone_class(notice and notice.tone), notice_text == "")
	ui.text("notice", notice_text)

	local primary = if type(model.primary) == "table" then model.primary else {}
	local kind = tostring(primary.kind or "")
	local primary_disabled = busy or primary.disabled == true or kind == "" or kind == "unavailable"
	local busy_label = tostring(model.busyLabel or "")
	local primary_label = if busy and busy_label ~= "" then busy_label else tostring(primary.label or "Unavailable")
	ui.text("primary", primary_label)
	ui.classes("primary", "bp-primary" .. (if primary_disabled then " bp-disabled" else "") .. (if busy then " bp-busy" else ""))
	if primary_disabled then
		ui.attr("primary", "disabled", "disabled")
		ui.attr("primary", "aria-disabled", "true")
	else
		ui.unset("primary", "disabled")
		ui.attr("primary", "aria-disabled", "false")
	end
	local primary_hint = tostring(primary.hint or "")
	if primary_hint ~= "" then
		ui.attr("primary", "title", primary_hint)
	else
		ui.unset("primary", "title")
	end

	local hint = primary_hint
	if hint == "" and notice_text ~= "" then
		hint = ""
	end
	hidden(ui, "hint", "bp-hint", hint == "")
	ui.text("hint", hint)

	local review_disabled = busy
	ui.classes("reviewBtn", "bp-review-btn" .. (if review_disabled then " bp-disabled" else ""))
	if review_disabled then
		ui.attr("reviewBtn", "disabled", "disabled")
		ui.attr("reviewBtn", "aria-disabled", "true")
	else
		ui.unset("reviewBtn", "disabled")
		ui.attr("reviewBtn", "aria-disabled", "false")
	end

	local actions = if type(model.actions) == "table" then model.actions else {}
	local menu_disabled = busy or #actions == 0
	ui.classes("menuBtn", "bp-menu-btn" .. (if menu_disabled then " bp-disabled" else ""))
	if menu_disabled then
		ui.attr("menuBtn", "disabled", "disabled")
		ui.attr("menuBtn", "aria-disabled", "true")
	else
		ui.unset("menuBtn", "disabled")
		ui.attr("menuBtn", "aria-disabled", "false")
	end
	local prompt_id = tonumber(model.mergePromptId)
	if prompt_id and prompt_id > 0 and prompt_id ~= last_merge_prompt
		and type(model.pr) == "table" and tostring(model.pr.state or "") == "OPEN"
		and model.busy ~= true then
		last_merge_prompt = prompt_id
		if type(open_merge_menu) == "function" then
			open_merge_menu(ui)
		end
	end
end

open_merge_menu = function(ui)
	ui.menu("primary", {
		{ id = "merge", label = "Create a merge commit" },
		{ id = "squash", label = "Squash and merge" },
		{ id = "rebase", label = "Rebase and merge" },
	})
end

local function open_actions_menu(ui, model)
	local rows = {}
	local actions = if type(model.actions) == "table" then model.actions else {}
	for _, action in actions do
		if type(action) == "table" then
			if action.sep == true then
				table.insert(rows, "-")
			elseif type(action.id) == "string" and action.id ~= "" and #action.id <= 64 then
				table.insert(rows, {
					id = action.id,
					label = tostring(action.label or action.id),
					disabled = action.disabled == true or model.busy == true,
				})
			end
		end
	end
	if #rows > 0 then
		ui.menu("menuBtn", rows)
	end
end

return {
	mount = function(ui, model)
		ui.el("root", "", "section")
		ui.classes("root", "branch-panel")
		ui.attr("root", "aria-label", "Branch status")

		ui.el("head", "root", "div")
		ui.classes("head", "bp-head")
		ui.bind("head", "click")
		ui.el("repoIcon", "head", "span")
		ui.classes("repoIcon", "bp-avatar")
		ui.el("headText", "head", "div")
		ui.classes("headText", "bp-head-text")
		ui.el("repo", "headText", "span")
		ui.classes("repo", "bp-repo")
		ui.el("repoLink", "head", "button")
		ui.classes("repoLink", "bp-gh")
		ui.attr("repoLink", "type", "button")
		ui.attr("repoLink", "title", "Open on GitHub")
		ui.attr("repoLink", "aria-label", "Open repository on GitHub")
		ui.text("repoLink", "GitHub ↗")
		ui.bind("repoLink", "click")
		ui.el("branchRow", "headText", "div")
		ui.classes("branchRow", "bp-branch-row")
		ui.el("branch", "branchRow", "span")
		ui.classes("branch", "bp-branch")
		ui.el("headMeta", "branchRow", "span")
		ui.classes("headMeta", "bp-head-meta")
		ui.el("chev", "head", "button")
		ui.classes("chev", "bp-chev")
		ui.attr("chev", "type", "button")
		ui.attr("chev", "aria-label", "Toggle branch panel")
		ui.attr("chev", "title", "Toggle branch panel")
		ui.attr("chev", "aria-expanded", "true")
		ui.bind("chev", "click")

		ui.el("body", "root", "div")
		ui.classes("body", "bp-body")

		ui.el("statusRow", "body", "div")
		ui.classes("statusRow", "bp-row bp-status-row")
		ui.el("status", "statusRow", "span")
		ui.classes("status", "bp-pill tone-muted")
		ui.el("sync", "statusRow", "span")
		ui.classes("sync", "bp-meta")

		ui.el("diffRow", "body", "div")
		ui.classes("diffRow", "bp-row bp-diff-row")
		ui.el("diffAdds", "diffRow", "span")
		ui.classes("diffAdds", "bp-adds")
		ui.el("diffDels", "diffRow", "span")
		ui.classes("diffDels", "bp-dels")
		ui.el("diffBase", "diffRow", "span")
		ui.classes("diffBase", "bp-diff-base")

		ui.el("notice", "body", "div")
		ui.classes("notice", "bp-notice tone-muted")

		ui.el("actions", "body", "div")
		ui.classes("actions", "bp-actions")
		ui.el("primary", "actions", "button")
		ui.classes("primary", "bp-primary")
		ui.attr("primary", "type", "button")
		ui.bind("primary", "click")
		ui.el("reviewBtn", "actions", "button")
		ui.classes("reviewBtn", "bp-review-btn")
		ui.attr("reviewBtn", "type", "button")
		ui.attr("reviewBtn", "title", "Review changes in Tern")
		ui.attr("reviewBtn", "aria-label", "Review diff in Tern")
		ui.text("reviewBtn", "Review")
		ui.bind("reviewBtn", "click")
		ui.el("menuBtn", "actions", "button")
		ui.classes("menuBtn", "bp-menu-btn")
		ui.attr("menuBtn", "type", "button")
		ui.attr("menuBtn", "aria-label", "Branch actions")
		ui.attr("menuBtn", "title", "Actions")
		ui.bind("menuBtn", "click")
		ui.text("menuBtn", "⋯")
		ui.el("hint", "body", "div")
		ui.classes("hint", "bp-hint")

		ui.el("prBox", "body", "div")
		ui.classes("prBox", "bp-pr")
		ui.el("prLine", "prBox", "div")
		ui.classes("prLine", "bp-pr-line")
		ui.el("prBadge", "prLine", "span")
		ui.classes("prBadge", "bp-pr-badge")
		ui.el("prState", "prLine", "span")
		ui.classes("prState", "bp-pr-state tone-muted")
		ui.el("prTitle", "prBox", "div")
		ui.classes("prTitle", "bp-pr-title")
		ui.el("prMeta", "prBox", "div")
		ui.classes("prMeta", "bp-pr-meta-row")
		ui.el("checks", "prMeta", "span")
		ui.classes("checks", "bp-pr-meta")
		ui.el("review", "prMeta", "span")
		ui.classes("review", "bp-pr-meta")
		ui.el("prDiff", "prBox", "div")
		ui.classes("prDiff", "bp-pr-diff-row")
		ui.el("prDiffAdds", "prDiff", "span")
		ui.classes("prDiffAdds", "bp-adds")
		ui.el("prDiffDels", "prDiff", "span")
		ui.classes("prDiffDels", "bp-dels")
		ui.el("prDiffMeta", "prDiff", "span")
		ui.classes("prDiffMeta", "bp-diff-base")

		ui.el("checking", "body", "div")
		ui.classes("checking", "bp-meta bp-checking")
		ui.el("error", "body", "div")
		ui.classes("error", "bp-error")

		update(ui, model)
	end,
	update = update,
	event = function(ui, ev)
		local model = current
		if not model then
			return
		end
		if ev.ev == "menu" then
			if ev.key == "menuBtn" then
				local id = tostring(ev.value or "")
				if id == "" then
					return
				end
				if id == "merge" then
					if type(model.pr) == "table" and tostring(model.pr.state) == "OPEN" then
						pending_settle = false
						open_merge_menu(ui)
					end
				elseif id == "settle" then
					pending_merge = nil
					pending_settle = true
					ui.confirm("primary", {
						title = "Settle this thread?",
						message = "Closes idle panes and archives the thread. Clean worktrees are cleaned up after a few days. Local changes, unpushed commits, or active work keep the worktree.",
						confirm = "Settle",
						cancel = "Cancel",
						destructive = true,
						default = "cancel",
					})
				else
					ui.send("panel", "action", id)
				end
			elseif ev.key == "primary" then
				local method = tostring(ev.value or "")
				if method == "merge" or method == "squash" or method == "rebase" then
					pending_merge = method
					local pr = if type(model.pr) == "table" then model.pr else {}
					local base = tostring(model.mergeBase or "")
					if base == "" then
						base = tostring(pr.baseRefName or "")
					end
					if base == "" then
						base = "main"
					end
					local label = if method == "squash" then "Squash and merge."
						elseif method == "rebase" then "Rebase and merge."
						else "Create a merge commit."
					ui.confirm("primary", {
						title = "Merge PR #" .. tostring(pr.number or "") .. " into " .. base .. "?",
						message = label .. " This merges the pull request on GitHub and cannot be undone.",
						confirm = "Merge",
						cancel = "Cancel",
						destructive = true,
						default = "cancel",
					})
				else
					pending_merge = nil
				end
			end
			return
		elseif ev.ev == "confirm" then
			if ev.key == "primary" then
				if pending_settle then
					pending_settle = false
					if ev.value == "confirm" and model.busy ~= true then
						ui.send("panel", "action", "settle")
					end
					return
				end
				local method = pending_merge
				pending_merge = nil
				if ev.value == "confirm" and method ~= nil and model.busy ~= true then
					ui.send("panel", "action", "merge:" .. method)
				end
			end
			return
		elseif ev.ev == "click" then
			if ev.key == "head" then
				local target = tostring(ev.target or "")
				if target ~= "repoLink" and target ~= "chev" and model.active == true then
					ui.send("panel", "action", "collapse")
				end
			elseif ev.key == "chev" then
				if model.active == true then
					ui.send("panel", "action", "collapse")
				end
			elseif ev.key == "repoLink" then
				if tostring(model.repoUrl or "") ~= "" and model.active == true then
					ui.send("panel", "action", "open-repo")
				end
			elseif ev.key == "primary" then
				if model.busy == true then
					return
				end
				local primary = if type(model.primary) == "table" then model.primary else {}
				local kind = tostring(primary.kind or "")
				if primary.disabled == true or kind == "" or kind == "unavailable" then
					return
				end
				if kind == "merge" then
					open_merge_menu(ui)
				else
					ui.send("panel", "action", "primary")
				end
			elseif ev.key == "reviewBtn" then
				if model.busy == true then
					return
				end
				ui.send("panel", "action", "review-diff")
			elseif ev.key == "menuBtn" then
				if model.busy == true then
					return
				end
				open_actions_menu(ui, model)
			end
		end
	end,
}
