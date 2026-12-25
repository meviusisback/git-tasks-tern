-- GitHub PR status footer: rendered at the bottom of the sidebar below the
-- thread list so the project card at the top stays focused on the checkout.

local function hidden(ui, key, base, yes)
	ui.classes(key, base .. (if yes then " bp-hidden" else ""))
end

local function tone_class(tone)
	return "tone-" .. tostring(tone or "muted")
end

local function update(ui, model)
	local active = type(model) == "table" and model.active == true
	local pr = if active and type(model.pr) == "table" then model.pr else nil
	local pr_error = if active then tostring(model.prError or "") else ""
	local checking = active and model.prLoading == true and pr == nil
	local show = pr ~= nil or checking or pr_error ~= ""
	ui.classes("root", "pr-panel" .. (if show then "" else " bp-hidden"))
	if not show then
		return
	end

	hidden(ui, "prBox", "bp-pr", pr == nil)
	if pr ~= nil then
		ui.text("prBadge", "PR #" .. tostring(pr.number or ""))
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
	else
		ui.text("prBadge", "")
		ui.text("prState", "")
		ui.text("prTitle", "")
		ui.unset("prTitle", "title")
		ui.text("checks", "")
		ui.text("review", "")
		hidden(ui, "prMeta", "bp-pr-meta-row", true)
	end

	hidden(ui, "checking", "bp-meta bp-checking", not checking)
	ui.text("checking", if checking then "Checking GitHub PR…" else "")
	hidden(ui, "error", "bp-error", pr_error == "")
	ui.text("error", pr_error)
end

return {
	mount = function(ui, model)
		ui.el("root", "", "section")
		ui.classes("root", "pr-panel bp-hidden")
		ui.attr("root", "aria-label", "GitHub pull request")

		ui.el("prBox", "root", "div")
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

		ui.el("checking", "root", "div")
		ui.classes("checking", "bp-meta bp-checking")
		ui.el("error", "root", "div")
		ui.classes("error", "bp-error")

		update(ui, model)
	end,
	update = update,
	event = function(_ui, _ev)
	end,
}
