-- T3-style sidebar thread list UI bundle: active tabs grouped by repository,
-- plus the collapsible Settled archive. It renders the model and sends
-- validated actions back to the window half; it does no I/O itself.

local MAX_ITEMS = 64
local MAX_SETTLED = 20

-- Item metadata for the context menu built in event(). Keys are stable item
-- indices from the last update; values carry only display/action flags.
local item_info = {}
local settled_info = {}

-- Drag state: pointerdown on a thread/settled row starts a candidate;
-- moving past DRAG_THRESHOLD px makes it a drag. Dropping a thread on the
-- Settled section settles it, dropping a thread on a repository group
-- moves it there, and dropping a settled row on Active unsettles it.
-- Plain presses are untouched (candidate discarded on pointerup).
local DRAG_THRESHOLD = 6
local drag = nil
local drag_suppress_key = nil
local last_model = nil
-- Sidebar region zoom (UI font size / 13) from the model. Event x/y are
-- unzoomed viewport px from the root corner; ghost positions are CSS px
-- inside the zoomed region, so coordinates are divided by this zoom.
local region_zoom = 1

-- Drop-zone geometry. Tern captures the pointer to the pressed row for the
-- whole drag, so ev.target stays the source row and can't tell which section
-- is under the cursor; ev.x/ev.y stay live, so the drop zone is computed
-- geometrically from ev.y against the Active/Settled boundary.
-- Pointermove is bound only on root (see mount): ev.x/ev.y there are
-- root-relative viewport px. Falls back to client coordinates if absent.
local function drag_rel(ev)
	return tonumber(ev.x) or tonumber(ev.clientX) or 0, tonumber(ev.y) or tonumber(ev.clientY) or 0
end

-- Layout in CSS px inside the zoomed region, mirrored from sidebar.css:
-- heights are pinned there so this sum stays exact.
local DROP_HEAD_H = 41 -- .ts-section-head height
local DROP_SECTION_GAP = 4 -- .ts-section gap
local DROP_ITEMS_GAP = 4 -- .ts-items gap
local DROP_ROOT_GAP = 8 -- .ts-root gap
local DROP_SETTLED_EXTRA = 4 -- .ts-settled margin-top
local DROP_H_GROUP = 30 -- .ts-group height
local DROP_H_THREAD = 61 -- .ts-thread height
local DROP_H_MORE = 27 -- .ts-more height
local DROP_H_EMPTY = 33 -- .ts-empty height

local function settled_top_css(model)
	local items = if type(model) == "table" and type(model.items) == "table" then model.items else {}
	local n = math.min(#items, MAX_ITEMS)
	local h = DROP_HEAD_H + DROP_SECTION_GAP
	local items_h = 0
	for i = 1, n do
		local item = items[i]
		items_h += if type(item) == "table" and item.kind == "group" then DROP_H_GROUP else DROP_H_THREAD
	end
	if n > 1 then
		items_h += (n - 1) * DROP_ITEMS_GAP
	end
	h += items_h
	local more = if type(model) == "table" then tonumber(model.itemsMore) or 0 else 0
	if more > 0 then
		h += DROP_SECTION_GAP + DROP_H_MORE
	end
	if n == 0 then
		h += DROP_SECTION_GAP + DROP_H_EMPTY
	end
	return h + DROP_ROOT_GAP + DROP_SETTLED_EXTRA
end

-- Index of the Active-list row under a CSS-px y inside the zoomed region.
-- Mirrors the flex column layout: section head, gap, then slots separated
-- by DROP_ITEMS_GAP. Only rows actually present in the model are counted.
local function active_item_index_at(y_css)
	local items = if type(last_model) == "table" and type(last_model.items) == "table" then last_model.items else {}
	local n = math.min(#items, MAX_ITEMS)
	local top = DROP_HEAD_H + DROP_SECTION_GAP
	for i = 1, n do
		local item = items[i]
		local h = if type(item) == "table" and item.kind == "group" then DROP_H_GROUP else DROP_H_THREAD
		if y_css >= top and y_css < top + h then
			return i
		end
		top += h + DROP_ITEMS_GAP
	end
	return nil
end

-- Repository group row under y that can accept the dragged thread.
local function group_target_at(drag_state, y)
	if not drag_state or drag_state.kind ~= "thread" then
		return nil
	end
	local index = active_item_index_at(y / region_zoom)
	if not index then
		return nil
	end
	local info = item_info[index]
	if type(info) == "table" and info.kind == "group" and info.canDrop == true
		and (info.key ~= drag_state.group_key or drag_state.is_worktree ~= true) then
		return "group:" .. tostring(index)
	end
	return nil
end

-- y is root-relative viewport px (from root-bound pointermove or the last
-- recorded move). Makes the zone decision purely vertical-geometric.
local function zone_for_y(y)
	if y / region_zoom >= settled_top_css(last_model) then
		return "settled"
	end
	return "active"
end

local function drop_zone(ev)
	local x, y = drag_rel(ev)
	if x < 0 then
		return nil
	end
	return group_target_at(drag, y) or zone_for_y(y)
end

local function drag_highlight()
	if not drag or not drag.active then
		return nil
	end
	if drag.kind == "thread" and drag.over == "settled" then
		return "settled"
	end
	if drag.kind == "settled" and drag.over == "active" then
		return "active"
	end
	return nil
end

local function update(ui, model)
	if type(model) == "table" then
		last_model = model
		local rz = tonumber(model.regionZoom)
		if rz ~= nil and rz > 0 then
			region_zoom = rz
		end
	end
	local items = if type(model) == "table" and type(model.items) == "table" then model.items else {}
	local info = {}
	local sinfo = {}
	local active_count = if type(model) == "table" then tonumber(model.activeCount) or 0 else 0
	ui.text("activeCount", tostring(active_count))
	ui.classes("empty", "ts-empty" .. (if #items > 0 then " ts-hidden" else ""))
	ui.classes("activeSection", "ts-section ts-active" .. (if drag_highlight() == "active" then " is-drop-target" else ""))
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
			local has_agent = not is_group and item.hasAgent == true
			local agent_state = tostring(item.agentState or "")
			if agent_state ~= "working" and agent_state ~= "waiting_input"
				and agent_state ~= "idle" and agent_state ~= "exited" then
				agent_state = ""
			end
			info[i] = {
				kind = if is_group then "group" else "thread",
				collapsed = collapsed,
				busy = busy,
				canMove = item.canMove == true,
				key = if is_group then tostring(item.key or "") else nil,
				canDrop = is_group and item.canDrop == true,
				groupKey = if is_group then nil else tostring(item.groupKey or ""),
				isWorktree = not is_group and tostring(item.path or "") ~= "",
				hasAgent = has_agent,
				tab = item.tab,
				title = tostring(item.title or "Thread"),
				meta = tostring(item.meta or ""),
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
			if drag and drag.active and drag.over == "group:" .. tostring(i) then
				cls ..= " is-drop-target"
			end
			if drag and drag.active and drag.source_key == row then
				cls ..= " is-drag-src"
			end
			if not is_group and not busy then
				if has_agent then
					ui.attr(row, "title", "Drag to Settled to settle or onto a repository to move")
				elseif item.canMove == true then
					ui.attr(row, "title", "Drag onto a repository to move")
				else
					ui.unset(row, "title")
				end
			else
				ui.unset(row, "title")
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
			local settle_off = act_off or not has_agent
			ui.classes(settle_btn, "ts-act ts-act-settle" .. (if has_agent then "" else " ts-hidden") .. (if settle_off then " is-disabled" else ""))
			ui.classes(close_btn, "ts-act ts-act-close" .. (if is_group then " ts-hidden" else "") .. (if act_off then " is-disabled" else ""))
			if settle_off then
				ui.attr(settle_btn, "disabled", "disabled")
				ui.attr(settle_btn, "aria-disabled", "true")
			else
				ui.unset(settle_btn, "disabled")
				ui.attr(settle_btn, "aria-disabled", "false")
			end
			if act_off then
				ui.attr(close_btn, "disabled", "disabled")
				ui.attr(close_btn, "aria-disabled", "true")
			else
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
			ui.unset(row, "title")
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
			.. (if drag_highlight() == "settled" then " is-drop-target" else "")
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
			sinfo[i] = { open = open, title = tostring(rec.title or "Settled thread"), meta = tostring(rec.meta or "") }
			ui.classes(slot, "ts-settled-slot")
			ui.classes(key, "ts-settled-row" .. (if open then "" else " ts-no-open") .. (if drag and drag.active and drag.source_key == key then " is-drag-src" else ""))
			ui.attr(key, "title", "Drag to Active to unsettle")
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
			ui.unset(key, "title")
			ui.attr(key, "disabled", "disabled")
			ui.attr(key, "aria-disabled", "true")
		end
	end
	local more = if type(settled) == "table" then tonumber(settled.more) or 0 else 0
	ui.classes("settledMore", "ts-more" .. (if more > 0 then "" else " ts-hidden"))
	ui.text("settledMore", if more > 0 then "+" .. tostring(more) .. " more" else "")
	item_info = info
	settled_info = sinfo
end

-- The drag ghost is an absolutely-positioned (in root) clone of the row
-- that follows the pointer (and never intercepts it). Shown on activation,
-- moved on every pointermove, hidden on release/cancel. Tern rejects
-- inline `style` attributes, so position is stepped in 4px classes:
-- ts-gx<N> sets the `translate` property, ts-gy<N> the `transform`.
local GHOST_STEP = 4
-- Must match the generated ts-gx/ts-gy grid in sidebar.css (0..816, 0..2400).
local GHOST_MAX_X = 816
local GHOST_MAX_Y = 2400
local function drag_ghost_place(ui, x, y)
	local lx = x / region_zoom
	local ly = y / region_zoom
	local gx = math.max(0, math.min(GHOST_MAX_X, math.floor(lx / GHOST_STEP + 0.5))) * GHOST_STEP
	local gy = math.max(0, math.min(GHOST_MAX_Y, math.floor(ly / GHOST_STEP + 0.5))) * GHOST_STEP
	ui.classes("dragGhost", "ts-ghost ts-gx" .. tostring(gx) .. " ts-gy" .. tostring(gy))
end

local function drag_ghost_show(ui, x, y)
	ui.text("ghostTitle", drag.title or "")
	ui.text("ghostMeta", drag.meta or "")
	drag_ghost_place(ui, x, y)
end

local function drag_ghost_hide(ui)
	ui.classes("dragGhost", "ts-ghost ts-hidden")
end

-- Repaint from the last model so drag visuals (drop highlight, dimmed
-- source row) follow update()'s classes; update() reads `drag`.
local function drag_paint(ui)
	if last_model then
		update(ui, last_model)
	end
	ui.classes("root", if drag and drag.active then "ts-root is-dragging" else "ts-root")
end

return {
	mount = function(ui, model)
		ui.el("root", "", "section")
		ui.classes("root", "ts-root")
		ui.attr("root", "aria-label", "Threads")
		ui.bind("root", "pointermove")
		ui.bind("root", "pointerup")
		ui.bind("root", "pointercancel")

		ui.el("activeSection", "root", "section")
		ui.classes("activeSection", "ts-section ts-active")
		ui.bind("activeSection", "pointerup")
		ui.bind("activeSection", "pointercancel")
		ui.el("activeHead", "activeSection", "div")
		ui.bind("activeHead", "pointerup")
		ui.bind("activeHead", "pointercancel")
		ui.classes("activeHead", "ts-section-head")
		ui.el("activeLabel", "activeHead", "span")
		ui.classes("activeLabel", "ts-label")
		ui.text("activeLabel", "Active")
		ui.el("activeCount", "activeHead", "span")
		ui.classes("activeCount", "ts-count")
		ui.el("newThread", "activeHead", "button")
		ui.classes("newThread", "ts-new")
		ui.attr("newThread", "type", "button")
		ui.attr("newThread", "aria-label", "New thread")
		ui.attr("newThread", "title", "Open the Git Tasks start page")
		ui.bind("newThread", "click")
		ui.text("newThread", "+ New")
		ui.el("items", "activeSection", "div")
		ui.classes("items", "ts-items")
		ui.bind("items", "pointerup")
		ui.bind("items", "pointercancel")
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
			ui.bind(row, "pointerdown")
			ui.bind(row, "pointerup")
			ui.bind(row, "pointercancel")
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
		ui.bind("settledSection", "pointerup")
		ui.bind("settledSection", "pointercancel")
		ui.el("settledHead", "settledSection", "button")
		ui.classes("settledHead", "ts-section-head ts-settled-head")
		ui.attr("settledHead", "type", "button")
		ui.attr("settledHead", "aria-expanded", "true")
		ui.bind("settledHead", "click")
		ui.bind("settledHead", "pointerup")
		ui.bind("settledHead", "pointercancel")
		ui.el("settledChev", "settledHead", "span")
		ui.classes("settledChev", "ts-chev")
		ui.el("settledLabel", "settledHead", "span")
		ui.classes("settledLabel", "ts-label")
		ui.text("settledLabel", "Settled")
		ui.el("settledCount", "settledHead", "span")
		ui.classes("settledCount", "ts-count")
		ui.el("settledBody", "settledSection", "div")
		ui.classes("settledBody", "ts-settled-body")
		ui.bind("settledBody", "pointerup")
		ui.bind("settledBody", "pointercancel")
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
			ui.bind(key, "pointerdown")
			ui.bind(key, "pointerup")
			ui.bind(key, "pointercancel")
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
		ui.el("dragGhost", "root", "div")
		ui.classes("dragGhost", "ts-ghost ts-hidden")
		ui.el("ghostDot", "dragGhost", "span")
		ui.classes("ghostDot", "ts-dot")
		ui.el("ghostBody", "dragGhost", "span")
		ui.classes("ghostBody", "ts-item-body")
		ui.el("ghostTitle", "ghostBody", "span")
		ui.classes("ghostTitle", "ts-title")
		ui.el("ghostMeta", "ghostBody", "span")
		ui.classes("ghostMeta", "ts-meta")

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
				if info.busy == true and info.hasAgent == true then
					table.insert(rows, {
						id = "busy",
						label = "Agent is working — wait to settle or close",
						disabled = true,
					})
				else
					if info.canMove == true then
						table.insert(rows, {
							id = "move:" .. tostring(index) .. tab_suffix,
							label = "Move to repo…",
						})
					end
					if info.hasAgent == true then
						table.insert(rows, {
							id = "settle:" .. tostring(index) .. tab_suffix,
							label = "Settle thread",
						})
					end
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
			elseif action == "move" then
				ui.send("panel", "action", "moveThread:" .. index_s .. ":" .. (tab_s or ""))
			end
			return
		end
		if event_name == "pointerdown" then
			drag_suppress_key = nil
			local button = tonumber(ev.button)
			if button ~= nil and button ~= 0 then
				return
			end
			local pid = tonumber(ev.pointerId)
			local down_row = string.match(key, "^row(%d+)$")
			if down_row then
				local index = tonumber(down_row)
				local info = if index then item_info[index] else nil
				if index and type(info) == "table" and info.kind == "thread" then
					drag = {
						kind = "thread",
						index = index,
						tab = info.tab,
						title = info.title,
						meta = info.meta,
					group_key = info.groupKey or "",
					is_worktree = info.isWorktree == true,
					source_key = key,
					pointer_id = pid,
						x0 = tonumber(ev.clientX) or 0,
						y0 = tonumber(ev.clientY) or 0,
						active = false,
						over = nil,
					}
				end
				return
			end
			local down_settled = string.match(key, "^srow(%d+)$")
			if down_settled then
				local index = tonumber(down_settled)
				local sinfo = if index then settled_info[index] else nil
				if index and type(sinfo) == "table" then
					drag = {
						kind = "settled",
						index = index,
						title = sinfo.title,
						meta = sinfo.meta,
						source_key = key,
						pointer_id = pid,
						x0 = tonumber(ev.clientX) or 0,
						y0 = tonumber(ev.clientY) or 0,
						active = false,
						over = nil,
					}
				end
			end
			return
		end
		if event_name == "pointermove" then
			if not drag then
				return
			end
			local pid = tonumber(ev.pointerId)
			if drag.pointer_id ~= nil and pid ~= nil and pid ~= drag.pointer_id then
				return
			end
			if not drag.active then
				local dx = (tonumber(ev.clientX) or drag.x0) - drag.x0
				local dy = (tonumber(ev.clientY) or drag.y0) - drag.y0
				if dx * dx + dy * dy < DRAG_THRESHOLD * DRAG_THRESHOLD then
					return
				end
				local rx, ry = drag_rel(ev)
				drag.last_y = ry
				drag.active = true
				drag.over = drop_zone(ev)
				drag_paint(ui)
				drag_ghost_show(ui, rx, ry)
				return
			end
			local rx, ry = drag_rel(ev)
			drag.last_y = ry
			drag_ghost_place(ui, rx, ry)
			local zone = drop_zone(ev)
			if zone and zone ~= drag.over then
				drag.over = zone
				drag_paint(ui)
			end
			return
		end
		if event_name == "pointerup" or event_name == "pointercancel" then
			if not drag then
				return
			end
			local pid = tonumber(ev.pointerId)
			if drag.pointer_id ~= nil and pid ~= nil and pid ~= drag.pointer_id then
				return
			end
			local finished = drag
			drag = nil
			if not finished.active then
				return
			end
			drag_ghost_hide(ui)
			drag_suppress_key = finished.source_key
			if event_name == "pointerup" then
				-- pointerup is routed to the captured row/section, whose
				-- ev.x/ev.y are relative to that node, not root. Use the
				-- last root-bound pointermove position instead.
				local target = if finished.last_y ~= nil
					then (group_target_at(finished, finished.last_y) or zone_for_y(finished.last_y))
					else finished.over
				local group_index = if type(target) == "string" then string.match(target, "^group:(%d+)$") else nil
				if finished.kind == "thread" and group_index then
					local ginfo = item_info[tonumber(group_index)]
					if type(ginfo) == "table" and ginfo.kind == "group" and ginfo.canDrop == true then
						ui.send(
							"panel",
							"action",
							"moveThreadTo:" .. tostring(finished.index) .. ":" .. tostring(finished.tab or "")
								.. ":" .. tostring(ginfo.key)
						)
					end
				elseif finished.kind == "thread" and target == "settled" then
					local info = item_info[finished.index]
					if type(info) == "table" and info.hasAgent == true then
						ui.send("panel", "action", "settleThread:" .. tostring(finished.index) .. ":" .. tostring(finished.tab or ""))
					end
				elseif finished.kind == "settled" and target == "active" then
					ui.send("panel", "action", "unsettle:" .. tostring(finished.index))
				end
			end
			drag_paint(ui)
			return
		end
		if event_name ~= "click" then
			return
		end
		if drag_suppress_key ~= nil and key == drag_suppress_key then
			drag_suppress_key = nil
			return
		end
		if key == "newThread" then
			ui.send("panel", "action", "openStart")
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
			if index and type(info) == "table" and info.kind == "thread" and info.hasAgent == true then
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
				ui.send("panel", "action", "openSettled:" .. tostring(index))
			end
		end
	end,
}
