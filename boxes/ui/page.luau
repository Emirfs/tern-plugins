--!strict
-- The page around a box's views: the head row, the boxes on the left (or a select when the pane is narrow),
-- the selected box's header and tabs, the states with nothing to show, the dock and the sheets over the pane.

local Bot = require("../lib/bot")
local Kit = require("./kit")
local Line = require("../lib/line")
local Model = require("../lib/model")
local View = require("../lib/view")

local ui = tern.ui
local with = Kit.with

local Page = {}

--- The rows of the head's Add box menu and of a box's More menu, in order: what the keys move through.
Page.ADD = {
	{ id = "do=add-import", label = "Import a devices.json…", icon = "download", detail = "Every box of a project, with its key" },
	{ id = "do=add-new", label = "New box…", icon = "plus", detail = "Make an id and a key for a board that has none" },
	{ id = "do=add-known", label = "Box with its id and key…", icon = "key", detail = "A board that was flashed already" },
} :: { any }

function Page.more(device: Model.Device, alone: boolean): { any }
	return {
		{ id = "do=rename", label = "Rename…", icon = "pen", keys = { "n" } },
		{ id = "do=aliases", label = "Other names…", icon = "tag" },
		{ id = "do=board", label = "Board type…", icon = "cpu" },
		{ id = "do=link", label = if device.port then `Serial port ({device.port})…` else "Link a serial port…", icon = "plug" },
		"-",
		if alone
			then { id = "do=show-all", label = "Show every box here", icon = "box" } :: any
			else { id = "do=beside", label = "Open beside", icon = "columns", keys = { "v" } },
		{ id = "do=copy-id", label = "Copy id", icon = "copy" },
		{ id = "do=open-folder", label = "Open home folder", icon = "folder-open", disabled = if device.home then false else "It has no home folder yet." },
		"-",
		{ id = "do=remove", label = "Remove…", icon = "trash", danger = true },
	}
end

local function menu_state(c: Kit.Ctx, id: string): (boolean, string?)
	local menu = c.pane.menu
	if menu and menu.id == id then
		return true, menu.active
	end
	return false, nil
end

---------------------------------------------------------------------------
-- Head

function Page.head(c: Kit.Ctx): Node
	local s = c.state
	local title: { Span | string } = { ui.span("Boxes", "title") }
	local right: { Node } = {}
	if s then
		local counts = View.counts(s)
		local meta = if counts.total == 0 then "   none yet" else `   {counts.online} of {counts.total} online`
		if counts.faults > 0 then
			meta ..= ` · {counts.faults} {if counts.faults == 1 then "fault" else "faults"}`
		end
		table.insert(title, ui.span(meta, "muted"))
		for i, broker in View.brokers(s) do
			table.insert(right, with(ui.badge(broker.text, broker.tone), { key = "broker" .. i, title = broker.title }))
		end
		if #s.brokers == 0 and counts.total > 0 then
			table.insert(right, with(ui.badge("No broker", "warning"), { key = "broker0", title = "No MQTT broker connection is up." }))
		end
	end
	if c.problem and s then
		table.insert(right, with(ui.badge("Helper down", "error"), { key = "helper", title = c.problem }))
	end
	if #c.health > 0 then
		table.insert(right, with(ui.badge(`{#c.health} setup {if #c.health == 1 then "problem" else "problems"}`, "warning"), {
			key = "health",
			title = table.concat(c.health, "\n"),
			actions = { click = "do=health" },
		}))
	end
	local open, active = menu_state(c, "add")
	table.insert(right, ui.node("menu", {
		key = "add",
		text = "Add box",
		icon = "plus",
		title = "Add box (a)",
		align = "end",
		open = open,
		active = active,
		disabled = if s then false else "The helper is not answering yet.",
		items = Page.ADD,
	}))
	table.insert(right, ui.button("Refresh", { key = "refresh", icon = "repeat", keys = { "r" }, actions = { click = "refresh" } }))
	return ui.node("row", { key = "head", justify = "between", align = "center", wrap = true, gap = "md" }, {
		ui.node("text", { key = "title", spans = title }),
		ui.node("row", { key = "end", gap = "sm", align = "center", wrap = true }, right),
	})
end

---------------------------------------------------------------------------
-- States without boxes

--- The helper has not answered yet: what it is doing, in the page's shape.
function Page.starting(): Node
	return ui.node("col", { key = "body", gap = "lg" }, {
		ui.node("spinner", { key = "what", style = "dots", label = { ui.span("Starting the helper", "strong"), ui.span("   it holds the link to the brokers; the first start takes a few seconds", "muted") } }),
		ui.node("skeleton", { key = "rows", shape = "rows", rows = 4 }),
		ui.node("skeleton", { key = "tiles", shape = "card", tiles = 4 }),
	})
end

--- Why the helper does not answer, when the next try is, and Retry.
function Page.problem(c: Kit.Ctx): Node
	local wait = c.retry_in
	return Kit.card("main.problem", "The helper is not answering", { key = "problem", tone = "error", icon = "plug" },
		ui.button("Retry now", { icon = "repeat", keys = { "r" }, actions = { click = "refresh" } }), {
			with(ui.code(c.problem or ""), { key = "why" }),
			ui.node("text", {
				key = "hint",
				spans = {
					ui.span(if wait then `Next try in {wait} s. ` else "Trying now. ", "muted"),
					ui.span("bun helper/cli.ts doctor", "code"),
					ui.span(" in the plugin's folder checks the setup.", "muted"),
				},
			}),
		})
end

function Page.no_boxes(): Node
	return ui.node("col", { key = "body" }, {
		ui.node("empty", {
			key = "none",
			icon = "box",
			title = "No boxes yet",
			text = "A box is one of your ESP boards: it reaches this computer from anywhere through MQTT brokers, in end-to-end encrypted envelopes. Add the boards of a project at once, or one by one.",
		}, {
			ui.button("Import a devices.json…", { key = "import", variant = "primary", icon = "download", keys = { "i" }, actions = { click = "do=add-import" } }),
			ui.button("New box…", { key = "new", icon = "plus", keys = { "n" }, actions = { click = "do=add-new" } }),
			ui.button("Box with its id and key…", { key = "known", icon = "key", keys = { "k" }, actions = { click = "do=add-known" } }),
		}),
	})
end

---------------------------------------------------------------------------
-- The boxes

local function mark(device: Model.Device, size: string, key: string): Node
	return ui.node("avatar", {
		key = key,
		variant = "square",
		text = View.board_mark(device.board),
		seed = "board:" .. (device.board or "none"),
		size = size,
		status = View.MOOD_TONE[View.mood(device)],
		title = View.BOARD_NAMES[device.board or ""] or "Board not set",
	})
end

--- The boxes as a list, with a filter over it.
function Page.side(c: Kit.Ctx): Node
	local items: { Node } = {}
	for _, device in c.shown do
		-- The state's colour is the dot on the box's mark.
		local line = View.status_sentence(device, c.now)
		local row: { Node } = {
			mark(device, "md", "mark"),
			ui.node("col", { key = "text", gap = "none", grow = 1, min = { w = "26ch" } }, {
				ui.node("text", { key = "name", wrap = "none", spans = { ui.span(device.label, "strong") } }),
				ui.node("text", {
					key = "line",
					wrap = "none",
					truncate = "end",
					spans = { ui.span(line, "muted") },
				}),
			}),
		}
		if #device.faults > 0 then
			table.insert(row, with(ui.badge(if #device.faults == 1 then device.faults[1].code else `{#device.faults} faults`, "muted"), { key = "faults" }))
		end
		table.insert(items, ui.node("item", { key = device.id, label = device.label, title = device.id, role = "boxes.box" }, {
			ui.node("row", { key = "row", gap = "md", align = "center" }, row),
		}))
	end
	local selected = if c.device then "main.body.side.boxes." .. c.device.id else nil
	return ui.node("col", { key = "side", gap = "sm", role = "boxes.side", min = { w = "44ch" }, max = { w = "44ch" }, basis = "content" }, {
		ui.node("input", {
			key = "filter",
			text = c.pane.filter.text,
			cursor = Line.caret(c.pane.filter),
			placeholder = "Filter boxes",
			icon = "search",
			-- In the Control view "/" filters the wire.
			keys = if c.pane.view == "control" then nil else { "/" },
			clear = true,
		}),
		ui.node("list", {
			key = "boxes",
			selected = selected,
			filter = c.pane.filter.text,
			empty = { ui.span("No box matches the filter", "muted") },
		}, items),
	})
end

--- The selected box's header: its mark, name, status in plain words and home folder; its More menu (and, in
--- a narrow pane, the select that picks the box).
function Page.box_head(c: Kit.Ctx, device: Model.Device): Node
	local name: { Span | string } = { ui.span(device.label, "strong") }
	if #device.aliases > 0 then
		table.insert(name, ui.span("   also " .. table.concat(device.aliases, ", "), "muted"))
	end
	local status: { Span | string } = {}
	for i, part in View.status_line(device, c.now) do
		if i > 1 then
			table.insert(status, ui.span("  ·  ", "dim"))
		end
		table.insert(status, ui.span(part.text, "muted"))
	end
	local home: { Span | string }
	if device.home then
		home = { ui.span("Home  ", "dim"), ui.link(View.short_path(device.home, c.user_home), View.file_url(device.home), "path") }
	else
		home = { ui.span("No home folder yet", "dim") }
	end
	local right: { Node } = {}
	if not c.wide and c.state and #c.state.devices > 1 then
		local options: { any } = {}
		for _, each in c.state.devices do
			table.insert(options, { value = each.id, label = each.label, detail = View.status_sentence(each, c.now) })
		end
		table.insert(right, ui.node("select", { key = "pick", variant = "field", value = device.id, options = options, title = "Pick a box (↑ ↓)" }))
	end
	if not c.pane.alone then
		table.insert(right, ui.button(if c.wide then "Open beside" else "", {
			key = "beside",
			variant = "quiet",
			icon = "columns",
			keys = { "v" },
			title = "Open this box alone in a pane beside this one",
			actions = { click = "do=beside" },
		}))
	end
	local open, active = menu_state(c, "more")
	table.insert(right, ui.node("menu", {
		key = "more",
		text = "More",
		caret = true,
		align = "end",
		title = `Rename, board, serial port, remove (m)`,
		open = open,
		active = active,
		items = Page.more(device, c.pane.alone == true),
	}))
	return ui.node("row", { key = "top", justify = "between", align = "start", gap = "md", wrap = true }, {
		ui.node("row", { key = "who", gap = "md", align = "center" }, {
			mark(device, "lg", "mark"),
			ui.node("col", { key = "text", gap = "none" }, {
				ui.node("text", { key = "name", spans = name }),
				ui.node("text", { key = "status", spans = status }),
				ui.node("text", { key = "home", hidden = c.cols < Kit.SLIM_COLS, spans = home }),
			}),
		}),
		ui.node("row", { key = "end", gap = "sm", align = "center" }, right),
	})
end

function Page.nav(c: Kit.Ctx): Node
	local cards = if c.data and c.data.home.value then #c.data.home.value.cards else 0
	local bot = Bot.badge(c.crew and c.crew.bot)
	local items: { any } = {}
	for _, id in Model.VIEWS do
		-- A count or a state rides on the tab as its badge.
		local badge: string? = nil
		if id == "protocols" and cards > 0 then
			badge = tostring(cards)
		elseif id == "chat" then
			-- Its bot's state, when there is something to say.
			badge = bot
		end
		table.insert(items, { id = id, label = Model.VIEW_TITLES[id], badge = badge })
	end
	return ui.node("tabs", { key = "nav", active = c.pane.view, items = items })
end

---------------------------------------------------------------------------
-- The dock

local VIEW_HINTS: { [string]: { Kit.Hint } } = {
	status = {},
	chat = {},
	control = { { keys = { "w" }, what = "Wi-Fi and more" } },
	protocols = { { keys = { "j", "k" }, what = "card" } },
	work = { { keys = { "left", "right" }, what = "activity, notebook" }, { keys = { "j", "k" }, what = "day" } },
	files = { { keys = { "j", "k" }, what = "file" }, { keys = { "enter" }, what = "open" }, { keys = { "left", "right" }, what = "photo" } },
}

local function legend(c: Kit.Ctx): Node
	local pane = c.pane
	local hints: { Kit.Hint }
	if pane.secret then
		hints = { { keys = { "enter" }, what = "copy the key" } }
	elseif pane.form then
		hints = { { keys = { "tab" }, what = "next field" }, { keys = { "enter" }, what = string.lower(pane.form.go) }, { keys = { "esc" }, what = "cancel" } }
	elseif pane.pick then
		hints = { { keys = { "up", "down" }, what = "choose" }, { keys = { "enter" }, what = "take it" }, { keys = { "esc" }, what = "cancel" } }
	elseif pane.confirm then
		hints = { { keys = { "enter" }, what = string.lower(pane.confirm.go) }, { keys = { "esc" }, what = string.lower(pane.confirm.stay) } }
	elseif pane.menu then
		hints = { { keys = { "up", "down" }, what = "choose" }, { keys = { "enter" }, what = "do it" }, { keys = { "esc" }, what = "close" } }
	elseif pane.focus == "draft" then
		local asked = c.crew and c.crew.bot and c.crew.bot.ask
		hints = { { keys = { "enter" }, what = if asked then "answer" else "send" }, { keys = { "shift", "enter" }, what = "new line" }, { keys = { "esc" }, what = "leave the field" }, { keys = { "tab" }, what = "views" } }
	elseif pane.focus == "command" then
		hints = { { keys = { "enter" }, what = "send" }, { keys = { "up", "down" }, what = "earlier commands" }, { keys = { "esc" }, what = "leave the field" }, { keys = { "tab" }, what = "views" } }
	elseif pane.focus then
		hints = { { keys = { "esc" }, what = "clear and leave" }, { keys = { "enter" }, what = "keep it" } }
	elseif not c.state then
		hints = { { keys = { "r" }, what = "try again" } }
	elseif not c.device then
		hints = { { keys = { "a" }, what = "add a box" }, { keys = { "r" }, what = "refresh" } }
	else
		hints = { { keys = { "tab" }, what = "views" }, { keys = { "up", "down" }, what = "box" } }
		local own: { Kit.Hint } = VIEW_HINTS[pane.view] or {}
		for _, hint in own do
			if pane.view == "work" and hint.keys[1] == "left" then
				-- The parts this home has.
				local names: { string } = {}
				for _, id in Model.work_shown(c.data and c.data.home.value) do
					table.insert(names, string.lower(Model.WORK_TITLES[id]))
				end
				table.insert(hints, { keys = hint.keys, what = table.concat(names, ", ") })
			elseif not (hint.what == "day" and pane.work ~= "journal") then
				-- Only the journal has days.
				table.insert(hints, hint)
			end
		end
		if pane.view == "chat" then
			local crew = c.crew
			local bot = crew and crew.bot
			if bot then
				table.insert(hints, { keys = { "enter" }, what = "write" })
				if bot.ask and #bot.ask.choices > 0 then
					table.insert(hints, { keys = { "1", tostring(math.min(9, #bot.ask.choices)) }, what = "answer" })
				end
				table.insert(hints, { keys = { "b" }, what = "open in Bots" })
			elseif crew and crew.there then
				table.insert(hints, { keys = { "enter" }, what = "give it a bot" })
			end
		end
		if c.wide then
			table.insert(hints, { keys = { "/" }, what = "filter" })
		end
		table.insert(hints, { keys = { "m" }, what = "more" })
		if not pane.alone then
			table.insert(hints, { keys = { "v" }, what = "open beside" })
			table.insert(hints, { keys = { "a" }, what = "add a box" })
		end
	end
	return Kit.legend(hints)
end

function Page.dock(c: Kit.Ctx): Node
	local pane = c.pane
	local children: { Node } = {}
	local confirm = pane.confirm
	if confirm then
		local body: { Node } = {}
		if #confirm.lines > 0 then
			table.insert(body, with(ui.code(table.concat(confirm.lines, "\n")), { key = "sent" }))
		end
		if confirm.note then
			table.insert(body, Kit.muted(confirm.note, "note"))
		end
		table.insert(children, Kit.card("dock.confirm", confirm.title, {
			key = "confirm",
			tone = if confirm.danger then "error" else "accent",
			icon = if confirm.danger then "warn" else "send",
		}, ui.node("row", { gap = "sm" }, {
			ui.button(confirm.stay, { key = "cancel", variant = "quiet", keys = { "esc" }, actions = { click = "back" } }),
			ui.button(confirm.go, { key = "go", variant = if confirm.danger then "danger" else "primary", keys = { "enter" }, actions = { click = "confirm-go" } }),
		}), body))
	end
	if pane.busy then
		table.insert(children, ui.node("spinner", { key = "busy", style = "dots", label = { ui.span(pane.busy, "muted") } }))
	elseif pane.notice then
		local bad = pane.notice.level == "error"
		table.insert(children, ui.node("row", { key = "notice", gap = "sm", align = "center" }, {
			ui.node("icon", { key = "ic", name = if bad then "warn" else "check", tone = if bad then "error" else "success" }),
			ui.node("text", { key = "text", grow = 1, basis = 0, spans = { ui.span(pane.notice.text, if bad then "error" else "") } }),
			ui.button("", { key = "close", size = "sm", variant = "quiet", icon = "x", title = "Dismiss (esc)", actions = { click = "dismiss" } }),
		}))
	end
	table.insert(children, legend(c))
	return ui.node("col", { gap = "sm" }, children)
end

---------------------------------------------------------------------------
-- Sheets over the pane

function Page.layer(c: Kit.Ctx): Node
	local pane = c.pane
	local sheets: { Node } = {}
	local form, pick, secret = pane.form, pane.pick, pane.secret
	if secret then
		table.insert(sheets, ui.node("overlay", {
			key = "secret",
			modal = true,
			size = "md",
			icon = "key",
			head = `The key of {secret.label}`,
			meta = secret.id,
			foot = "layer.secret.foot",
		}, {
			ui.node("text", { key = "about", spans = { ui.span("Flash this key and the id into the board. It is shown this once: Boxes keeps its own copy in the credential store and never shows it again.") } }),
			ui.node("input", { key = "key", text = secret.key, cursor = 0, readonly = true, mono = true, variant = "field", buttons = { { act = "secret-copy", icon = "copy", title = "Copy the key" } } }),
			ui.node("row", { key = "foot", gap = "sm", justify = "end" }, {
				ui.button("Close without copying", { key = "close", variant = "quiet", actions = { click = "secret-close" } }),
				ui.button("Copy the key", { key = "copy", variant = "primary", icon = "copy", keys = { "enter" }, actions = { click = "secret-copy" } }),
			}),
		}))
	elseif form then
		local children: { Node } = {}
		if form.note then
			table.insert(children, Kit.muted(form.note, "note"))
		end
		for _, field in form.fields do
			table.insert(children, ui.node("field", { key = field.id, label = field.label, hint = field.hint, error = field.error }, {
				ui.node("input", {
					key = "in",
					text = field.line.text,
					cursor = Line.caret(field.line),
					placeholder = field.placeholder,
					secret = field.secret,
					mono = field.mono,
					variant = "field",
				}),
			}))
		end
		table.insert(children, ui.node("row", { key = "foot", gap = "sm", justify = "end" }, {
			ui.button("Cancel", { key = "cancel", variant = "quiet", keys = { "esc" }, actions = { click = "back" } }),
			ui.button(form.go, { key = "go", variant = "primary", keys = { "enter" }, actions = { click = "form-go" } }),
		}))
		table.insert(sheets, ui.node("overlay", {
			key = "form",
			modal = true,
			size = "md",
			head = form.title,
			foot = "layer.form.foot",
			actions = { outside = "back" },
		}, children))
	elseif pick then
		local children: { Node } = {}
		if pick.note then
			table.insert(children, Kit.muted(pick.note, "note"))
		end
		if pick.loading then
			table.insert(children, ui.node("spinner", { key = "items", style = "dots", label = { ui.span(pick.loading, "muted") } }))
		elseif #pick.items == 0 then
			table.insert(children, Kit.muted(pick.empty or "Nothing to choose from.", "items"))
		else
			local items: { Node } = {}
			for _, choice in pick.items do
				table.insert(items, ui.node("item", { key = choice.id, label = choice.label, detail = choice.detail, icon = choice.icon }))
			end
			local current = pick.items[pick.at]
			table.insert(children, ui.node("list", {
				key = "items",
				selected = if current then "layer.pick.items." .. current.id else nil,
				max = { lines = 10 },
			}, items))
		end
		table.insert(children, ui.node("row", { key = "foot", gap = "sm", justify = "end" }, {
			ui.button("Cancel", { key = "cancel", variant = "quiet", keys = { "esc" }, actions = { click = "back" } }),
			ui.button("Choose", { key = "go", variant = "primary", keys = { "enter" }, disabled = #pick.items == 0, actions = { click = "pick-go" } }),
		}))
		table.insert(sheets, ui.node("overlay", {
			key = "pick",
			modal = true,
			size = "md",
			head = pick.title,
			foot = "layer.pick.foot",
			actions = { outside = "back" },
		}, children))
	end
	return ui.col(sheets)
end

return Page
