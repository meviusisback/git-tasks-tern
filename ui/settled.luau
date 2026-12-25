-- Settled threads sidebar UI bundle: a compact, collapsible list of archived
-- threads. The window half supplies sanitized records and handles actions.

local MAX_ROWS = 20

local function update(ui, model)
	local records = if type(model) == "table" and type(model.records) == "table" then model.records else {}
	local collapsed = type(model) == "table" and model.collapsed == true
	local empty = #records == 0
	ui.classes("root", "settled-panel" .. (if collapsed then " settled-collapsed" else "") .. (if empty then " settled-empty" else ""))
	ui.attr("root", "data-count", tostring(if type(model) == "table" then model.count or #records else #records))
	ui.attr("head", "aria-expanded", if collapsed then "false" else "true")
	ui.text("chev", if collapsed then "▸" else "▾")
	ui.text("count", tostring(if type(model) == "table" then model.count or #records else #records))
	for i = 1, MAX_ROWS do
		local row = "row" .. tostring(i)
		local rec = records[i]
		if type(rec) == "table" then
			local open = rec.open == true
			ui.classes(row, "settled-row" .. (if open then "" else " settled-no-open"))
			ui.text("rt" .. tostring(i), tostring(rec.title or "Settled thread"))
			ui.text("rm" .. tostring(i), tostring(rec.meta or ""))
			if open then
				ui.unset(row, "disabled")
				ui.attr(row, "aria-disabled", "false")
			else
				ui.attr(row, "disabled", "disabled")
				ui.attr(row, "aria-disabled", "true")
			end
		else
			ui.classes(row, "settled-row settled-hidden")
			ui.text("rt" .. tostring(i), "")
			ui.text("rm" .. tostring(i), "")
			ui.attr(row, "disabled", "disabled")
		end
	end
	local more = if type(model) == "table" then tonumber(model.more) or 0 else 0
	ui.classes("more", "settled-more" .. (if more > 0 then "" else " settled-hidden"))
	ui.text("more", if more > 0 then "+" .. tostring(more) .. " more" else "")
end

return {
	mount = function(ui, model)
		ui.el("root", "", "section")
		ui.classes("root", "settled-panel")
		ui.attr("root", "aria-label", "Settled threads")

		ui.el("head", "root", "button")
		ui.classes("head", "settled-head")
		ui.attr("head", "type", "button")
		ui.attr("head", "aria-expanded", "true")
		ui.bind("head", "click")
		ui.el("chev", "head", "span")
		ui.classes("chev", "settled-chev")
		ui.el("label", "head", "span")
		ui.classes("label", "settled-label")
		ui.text("label", "Settled")
		ui.el("count", "head", "span")
		ui.classes("count", "settled-count")

		ui.el("body", "root", "div")
		ui.classes("body", "settled-body")
		for i = 1, MAX_ROWS do
			local row = "row" .. tostring(i)
			ui.el(row, "body", "button")
			ui.classes(row, "settled-row")
			ui.attr(row, "type", "button")
			ui.bind(row, "click")
			ui.el("rt" .. tostring(i), row, "span")
			ui.classes("rt" .. tostring(i), "settled-title")
			ui.el("rm" .. tostring(i), row, "span")
			ui.classes("rm" .. tostring(i), "settled-meta")
		end
		ui.el("more", "body", "div")
		ui.classes("more", "settled-more")

		update(ui, model)
	end,
	update = update,
	event = function(ui, ev)
		if ev.ev ~= "click" then
			return
		end
		if ev.key == "head" then
			ui.send("panel", "action", "toggle")
			return
		end
		local key = tostring(ev.key or "")
		if string.sub(key, 1, 3) == "row" then
			local index = tonumber(string.sub(key, 4))
			if index and index >= 1 and index <= MAX_ROWS then
				ui.send("panel", "action", "openPr:" .. tostring(index))
			end
		end
	end,
}
