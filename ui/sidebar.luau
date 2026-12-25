-- T3-style sidebar thread list UI bundle: active tabs grouped by repository,
-- plus the collapsible Settled archive. It renders the model and sends
-- validated actions back to the window half; it does no I/O itself.

local MAX_ITEMS = 64
local MAX_SETTLED = 20

-- Item metadata for the context menu built in event(). Keys are stable item
-- indices from the last update; values carry only display/action flags.
local item_info = {}

local function update(ui, model)
	local items = if type(model) == "table" and type(model.items) == "table" then model.items else {}
	local info = {}
	local active_count = if type(model) == "table" then tonumber(model.activeCount) or 0 else 0
	ui.text("activeCount", tostring(active_count))
	ui.classes("empty", "ts-empty" .. (if #items > 0 then " ts-hidden" else ""))
	for i = 1, MAX_ITEMS do
		local slot = "item" .. tostring(i)
		local row = "row" .. tostring(i)
		local settle_btn = "actSettle" .. tostring(i)
		local close_btn = "actClose" .. tostring(i)
		local item = items[i]
		if type(item) == "table" then
			local is_group = item.kind == "group"
			local active = item.active == true
			local busy = item.busy == true
			local collapsed = item.collapsed == true
			local agent_state = tostring(item.agentState or "")
			if agent_state ~= "working" and agent_state ~= "waiting_input"
				and agent_state ~= "idle" and agent_state ~= "exited" then
				agent_state = ""
			end
			info[i] = {
				kind = if is_group then "group" else "thread",
				collapsed = collapsed,
				busy = busy,
				tab = item.tab,
			}
			ui.classes(slot, "ts-slot" .. (if active and not is_group then " is-active" else ""))
			local cls = "ts-item " .. (if is_group then "ts-group" else "ts-thread")
			if active then
				cls ..= " is-active"
			end
			if busy then
				cls ..= " is-busy"
			end
			if collapsed then
				cls ..= " is-collapsed"
			end
			if agent_state ~= "" and not is_group then
				cls ..= " agent-" .. agent_state
			end
			ui.classes(row, cls)
			ui.unset(row, "disabled")
			ui.attr(row, "aria-disabled", "false")
			if is_group then
				ui.attr(row, "aria-expanded", if collapsed then "false" else "true")
			else
				ui.unset(row, "aria-expanded")
			end
			local act_off = busy and not is_group
			ui.classes(settle_btn, "ts-act ts-act-settle" .. (if is_group then " ts-hidden" else "") .. (if act_off then " is-disabled" else ""))
			ui.classes(close_btn, "ts-act ts-act-close" .. (if is_group then " ts-hidden" else "") .. (if act_off then " is-disabled" else ""))
			if act_off then
				ui.attr(settle_btn, "disabled", "disabled")
				ui.attr(settle_btn, "aria-disabled", "true")
				ui.attr(close_btn, "disabled", "disabled")
				ui.attr(close_btn, "aria-disabled", "true")
			else
				ui.unset(settle_btn, "disabled")
				ui.attr(settle_btn, "aria-disabled", "false")
				ui.unset(close_btn, "disabled")
				ui.attr(close_btn, "aria-disabled", "false")
			end
			ui.text("chev" .. tostring(i), if is_group then (if collapsed then "▸" else "▾") else "")
			if is_group then
				local label = tostring(item.title or "")
				local initial = string.upper(string.sub(label, 1, 1))
				if initial == "" then
					initial = "?"
				end
				ui.classes("dot" .. tostring(i), "ts-avatar")
				ui.text("dot" .. tostring(i), initial)
			else
				ui.classes("dot" .. tostring(i), "ts-dot")
				ui.text("dot" .. tostring(i), "")
			end
			ui.text("title" .. tostring(i), tostring(item.title or "Thread"))
			ui.text("meta" .. tostring(i), tostring(item.meta or ""))
			ui.text("tail" .. tostring(i), tostring(item.tail or ""))
			local pr_badge = "prBadge" .. tostring(i)
			local pr_num = tonumber(item.prNumber)
			if pr_num and pr_num > 0 and not is_group then
				local pstate = string.upper(tostring(item.prState or ""))
				local badge_cls = "ts-pr-badge"
				if pstate == "OPEN" then
					badge_cls ..= " is-open"
				elseif pstate == "MERGED" then
					badge_cls ..= " is-merged"
				elseif pstate == "CLOSED" then
					badge_cls ..= " is-closed"
				else
					badge_cls ..= " is-unknown"
				end
				ui.classes(pr_badge, badge_cls)
				ui.text(pr_badge, "#" .. tostring(pr_num))
				ui.attr(pr_badge, "title", "PR #" .. tostring(pr_num) .. (if pstate ~= "" then " · " .. pstate else ""))
			else
				ui.classes(pr_badge, "ts-pr-badge ts-hidden")
				ui.text(pr_badge, "")
				ui.unset(pr_badge, "title")
			end
			if item.dirty == true and not is_group then
				ui.classes("dirty" .. tostring(i), "ts-dirty")
				ui.attr("dirty" .. tostring(i), "title", "Uncommitted changes")
			else
				ui.classes("dirty" .. tostring(i), "ts-dirty ts-hidden")
				ui.unset("dirty" .. tostring(i), "title")
			end
		else
			ui.classes(slot, "ts-slot ts-hidden")
			ui.classes(row, "ts-item ts-hidden")
			ui.classes(settle_btn, "ts-act ts-act-settle ts-hidden")
			ui.classes(close_btn, "ts-act ts-act-close ts-hidden")
			ui.classes("dot" .. tostring(i), "ts-dot")
			ui.text("dot" .. tostring(i), "")
			ui.classes("prBadge" .. tostring(i), "ts-pr-badge ts-hidden")
			ui.text("prBadge" .. tostring(i), "")
			ui.unset("prBadge" .. tostring(i), "title")
			ui.classes("dirty" .. tostring(i), "ts-dirty ts-hidden")
			ui.unset("dirty" .. tostring(i), "title")
			ui.attr(settle_btn, "disabled", "disabled")
			ui.attr(settle_btn, "aria-disabled", "true")
			ui.attr(close_btn, "disabled", "disabled")
			ui.attr(close_btn, "aria-disabled", "true")
			ui.attr(row, "disabled", "disabled")
			ui.attr(row, "aria-disabled", "true")
			ui.unset(row, "aria-expanded")
			ui.text("chev" .. tostring(i), "")
			ui.text("title" .. tostring(i), "")
			ui.text("meta" .. tostring(i), "")
			ui.text("tail" .. tostring(i), "")
		end
	end
	local items_more = if type(model) == "table" then tonumber(model.itemsMore) or 0 else 0
	ui.classes("activeMore", "ts-more" .. (if items_more > 0 then "" else " ts-hidden"))
	ui.text("activeMore", if items_more > 0 then "+" .. tostring(items_more) .. " more threads" else "")

	local settled = if type(model) == "table" and type(model.settled) == "table" then model.settled else {}
	local records = if type(settled.records) == "table" then settled.records else {}
	local collapsed = settled.collapsed == true
	local count = if type(settled) == "table" then tonumber(settled.count) or #records else #records
	local empty = #records == 0
	ui.classes(
		"settledSection",
		"ts-section ts-settled"
			.. (if empty then " ts-settled-empty" else "")
			.. (if collapsed then " is-collapsed" else "")
	)
	ui.attr("settledHead", "aria-expanded", if collapsed then "false" else "true")
	ui.text("settledChev", if collapsed then "▸" else "▾")
	ui.text("settledCount", tostring(count))
	for i = 1, MAX_SETTLED do
		local slot = "sslot" .. tostring(i)
		local key = "srow" .. tostring(i)
		local unsettle_btn = "actUnsettle" .. tostring(i)
		local rec = records[i]
		if type(rec) == "table" then
			local open = rec.open == true
			ui.classes(slot, "ts-settled-slot")
			ui.classes(key, "ts-settled-row" .. (if open then "" else " ts-no-open"))
			ui.classes(unsettle_btn, "ts-act ts-act-unsettle")
			ui.unset(unsettle_btn, "disabled")
			ui.attr(unsettle_btn, "aria-disabled", "false")
			ui.text("stitle" .. tostring(i), tostring(rec.title or "Settled thread"))
			ui.text("smeta" .. tostring(i), tostring(rec.meta or ""))
			if open then
				ui.unset(key, "disabled")
				ui.attr(key, "aria-disabled", "false")
			else
				ui.attr(key, "disabled", "disabled")
				ui.attr(key, "aria-disabled", "true")
			end
		else
			ui.classes(slot, "ts-settled-slot ts-hidden")
			ui.classes(key, "ts-settled-row ts-hidden")
			ui.classes(unsettle_btn, "ts-act ts-act-unsettle ts-hidden")
			ui.attr(unsettle_btn, "disabled", "disabled")
			ui.attr(unsettle_btn, "aria-disabled", "true")
			ui.text("stitle" .. tostring(i), "")
			ui.text("smeta" .. tostring(i), "")
			ui.attr(key, "disabled", "disabled")
			ui.attr(key, "aria-disabled", "true")
		end
	end
	local more = if type(settled) == "table" then tonumber(settled.more) or 0 else 0
	ui.classes("settledMore", "ts-more" .. (if more > 0 then "" else " ts-hidden"))
	ui.text("settledMore", if more > 0 then "+" .. tostring(more) .. " more" else "")
	item_info = info
end

return {
	mount = function(ui, model)
		ui.el("root", "", "section")
		ui.classes("root", "ts-root")
		ui.attr("root", "aria-label", "Threads")

		ui.el("activeSection", "root", "section")
		ui.classes("activeSection", "ts-section ts-active")
		ui.el("activeHead", "activeSection", "div")
		ui.classes("activeHead", "ts-section-head")
		ui.el("activeLabel", "activeHead", "span")
		ui.classes("activeLabel", "ts-label")
		ui.text("activeLabel", "Active")
		ui.el("activeCount", "activeHead", "span")
		ui.classes("activeCount", "ts-count")
		ui.el("items", "activeSection", "div")
		ui.classes("items", "ts-items")
		for i = 1, MAX_ITEMS do
			local slot = "item" .. tostring(i)
			local row = "row" .. tostring(i)
			local settle_btn = "actSettle" .. tostring(i)
			local close_btn = "actClose" .. tostring(i)
			ui.el(slot, "items", "div")
			ui.classes(slot, "ts-slot ts-hidden")
			ui.el(row, slot, "button")
			ui.classes(row, "ts-item ts-hidden")
			ui.attr(row, "type", "button")
			ui.bind(row, "click")
			ui.bind(row, "contextmenu")
			ui.el("chev" .. tostring(i), row, "span")
			ui.classes("chev" .. tostring(i), "ts-chev")
			ui.el("dot" .. tostring(i), row, "span")
			ui.classes("dot" .. tostring(i), "ts-dot")
			ui.el("body" .. tostring(i), row, "span")
			ui.classes("body" .. tostring(i), "ts-item-body")
			ui.el("title" .. tostring(i), "body" .. tostring(i), "span")
			ui.classes("title" .. tostring(i), "ts-title")
			ui.el("meta" .. tostring(i), "body" .. tostring(i), "span")
			ui.classes("meta" .. tostring(i), "ts-meta")
			ui.el("prBadge" .. tostring(i), row, "span")
			ui.classes("prBadge" .. tostring(i), "ts-pr-badge ts-hidden")
			ui.el("dirty" .. tostring(i), row, "span")
			ui.classes("dirty" .. tostring(i), "ts-dirty ts-hidden")
			ui.attr("dirty" .. tostring(i), "aria-label", "Uncommitted changes")
			ui.text("dirty" .. tostring(i), "✎")
			ui.el("tail" .. tostring(i), row, "span")
			ui.classes("tail" .. tostring(i), "ts-tail")
			ui.el(settle_btn, slot, "button")
			ui.classes(settle_btn, "ts-act ts-act-settle ts-hidden")
			ui.attr(settle_btn, "type", "button")
			ui.attr(settle_btn, "aria-label", "Settle thread")
			ui.attr(settle_btn, "title", "Settle thread")
			ui.bind(settle_btn, "click")
			ui.text(settle_btn, "✓")
			ui.el(close_btn, slot, "button")
			ui.classes(close_btn, "ts-act ts-act-close ts-hidden")
			ui.attr(close_btn, "type", "button")
			ui.attr(close_btn, "aria-label", "Close tab")
			ui.attr(close_btn, "title", "Close tab")
			ui.bind(close_btn, "click")
			ui.text(close_btn, "×")
		end
		ui.el("activeMore", "activeSection", "div")
		ui.classes("activeMore", "ts-more ts-hidden")
		ui.el("empty", "activeSection", "div")
		ui.classes("empty", "ts-empty")
		ui.text("empty", "No open threads")

		ui.el("settledSection", "root", "section")
		ui.classes("settledSection", "ts-section ts-settled")
		ui.el("settledHead", "settledSection", "button")
		ui.classes("settledHead", "ts-section-head ts-settled-head")
		ui.attr("settledHead", "type", "button")
		ui.attr("settledHead", "aria-expanded", "true")
		ui.bind("settledHead", "click")
		ui.el("settledChev", "settledHead", "span")
		ui.classes("settledChev", "ts-chev")
		ui.el("settledLabel", "settledHead", "span")
		ui.classes("settledLabel", "ts-label")
		ui.text("settledLabel", "Settled")
		ui.el("settledCount", "settledHead", "span")
		ui.classes("settledCount", "ts-count")
		ui.el("settledBody", "settledSection", "div")
		ui.classes("settledBody", "ts-settled-body")
		for i = 1, MAX_SETTLED do
			local slot = "sslot" .. tostring(i)
			local key = "srow" .. tostring(i)
			local unsettle_btn = "actUnsettle" .. tostring(i)
			ui.el(slot, "settledBody", "div")
			ui.classes(slot, "ts-settled-slot ts-hidden")
			ui.el(key, slot, "button")
			ui.classes(key, "ts-settled-row")
			ui.attr(key, "type", "button")
			ui.bind(key, "click")
			ui.bind(key, "contextmenu")
			ui.el("stitle" .. tostring(i), key, "span")
			ui.classes("stitle" .. tostring(i), "ts-title")
			ui.el("smeta" .. tostring(i), key, "span")
			ui.classes("smeta" .. tostring(i), "ts-meta")
			ui.el(unsettle_btn, slot, "button")
			ui.classes(unsettle_btn, "ts-act ts-act-unsettle ts-hidden")
			ui.attr(unsettle_btn, "type", "button")
			ui.attr(unsettle_btn, "aria-label", "Unsettle thread")
			ui.attr(unsettle_btn, "title", "Unsettle thread")
			ui.bind(unsettle_btn, "click")
			ui.text(unsettle_btn, "↺")
		end
		ui.el("settledMore", "settledBody", "div")
		ui.classes("settledMore", "ts-more")

		update(ui, model)
	end,
	update = update,
	event = function(ui, ev)
		local event_name = tostring(ev.ev or "")
		local key = tostring(ev.key or "")
		if event_name == "contextmenu" then
			local settled_index = string.match(key, "^srow(%d+)$")
			if settled_index then
				local index = tonumber(settled_index)
				if index and index >= 1 and index <= MAX_SETTLED then
					ui.menu("root", {
						{
							id = "unsettle:" .. tostring(index),
							label = "Unsettle thread",
						},
					}, {
						x = tonumber(ev.clientX) or 0,
						y = tonumber(ev.clientY) or 0,
					})
				end
				return
			end
			local item_index = string.match(key, "^row(%d+)$")
			if not item_index then
				return
			end
			local index = tonumber(item_index)
			local info = if index then item_info[index] else nil
			if type(info) ~= "table" then
				return
			end
			local rows = {}
			local tab_suffix = if info.tab ~= nil then ":" .. tostring(info.tab) else ""
			if info.kind == "thread" then
				if info.busy == true then
					table.insert(rows, {
						id = "busy",
						label = "Agent is working — wait to settle or close",
						disabled = true,
					})
				else
					table.insert(rows, {
						id = "settle:" .. tostring(index) .. tab_suffix,
						label = "Settle thread",
					})
					table.insert(rows, {
						id = "close:" .. tostring(index) .. tab_suffix,
						label = "Close tab",
						destructive = true,
					})
				end
			elseif info.kind == "group" then
				table.insert(rows, {
					id = "toggle:" .. tostring(index),
					label = if info.collapsed == true then "Expand project" else "Collapse project",
				})
			end
			if #rows == 0 then
				return
			end
			ui.menu("root", rows, {
				x = tonumber(ev.clientX) or 0,
				y = tonumber(ev.clientY) or 0,
			})
			return
		end
		if event_name == "menu" and key == "root" then
			local value = tostring(ev.value or "")
			local action, index_s, tab_s = string.match(value, "^(%a+):(%d+):?(%d*)$")
			if not action or not index_s then
				return
			end
			if action == "settle" then
				ui.send("panel", "action", "settleThread:" .. index_s .. ":" .. (tab_s or ""))
			elseif action == "close" then
				ui.send("panel", "action", "closeTab:" .. index_s .. ":" .. (tab_s or ""))
			elseif action == "toggle" then
				ui.send("panel", "action", "item:" .. index_s)
			elseif action == "unsettle" then
				ui.send("panel", "action", "unsettle:" .. index_s)
			end
			return
		end
		if event_name ~= "click" then
			return
		end
		if key == "settledHead" then
			ui.send("panel", "action", "toggleSettled")
			return
		end
		local row_index = string.match(key, "^row(%d+)$")
		if row_index then
			local index = tonumber(row_index)
			if index and index >= 1 and index <= MAX_ITEMS then
				ui.send("panel", "action", "item:" .. tostring(index))
			end
			return
		end
		local settle_index = string.match(key, "^actSettle(%d+)$")
		if settle_index then
			local index = tonumber(settle_index)
			local info = if index then item_info[index] else nil
			if index and type(info) == "table" and info.kind == "thread" then
				ui.send("panel", "action", "settleThread:" .. tostring(index) .. ":" .. tostring(info.tab or ""))
			end
			return
		end
		local close_index = string.match(key, "^actClose(%d+)$")
		if close_index then
			local index = tonumber(close_index)
			local info = if index then item_info[index] else nil
			if index and type(info) == "table" and info.kind == "thread" then
				ui.send("panel", "action", "closeTab:" .. tostring(index) .. ":" .. tostring(info.tab or ""))
			end
			return
		end
		local unsettle_index = string.match(key, "^actUnsettle(%d+)$")
		if unsettle_index then
			local index = tonumber(unsettle_index)
			if index and index >= 1 and index <= MAX_SETTLED then
				ui.send("panel", "action", "unsettle:" .. tostring(index))
			end
			return
		end
		local settled_index = string.match(key, "^srow(%d+)$")
		if settled_index then
			local index = tonumber(settled_index)
			if index and index >= 1 and index <= MAX_SETTLED then
				ui.send("panel", "action", "openPr:" .. tostring(index))
			end
		end
	end,
}
