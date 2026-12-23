--!strict
-- The Control view of a box: its wire (events, what was sent, what came back, its serial port), a command
-- line, and the frequent actions as one toolbar and one menu.

local Kit = require("./kit")
local Line = require("../lib/line")
local Model = require("../lib/model")
local View = require("../lib/view")

local ui = tern.ui

local Control = {}

local LINES_SHOWN = 300

--- The rows of the view's menu, in order: what the keys move through.
function Control.menu(device: Model.Device, offline: string?): { any }
	local port = if device.port then false else "Link its serial port first (More › Link a serial port)."
	local items: { any } = {
		{ header = "Wi-Fi" },
		{ id = "do=wifi-list", label = "List saved networks", icon = "list", disabled = offline or false },
		{ id = "do=wifi-scan", label = "Scan for networks", icon = "broadcast", disabled = offline or false },
		{ id = "do=wifi-use", label = "Switch to a saved network…", icon = "swap", disabled = offline or false },
		{ id = "do=wifi-add", label = "Add a network…", icon = "plus", disabled = offline or false },
		{ id = "do=wifi-forget", label = "Forget a network…", icon = "minus", disabled = offline or false },
		"-",
	}
	if device.board == "arm" or device.board == nil then
		table.insert(items, { id = "do=photo", label = "Take a photo", icon = "image", disabled = offline or false })
	end
	table.insert(items, { id = "do=restart", label = "Restart through USB…", icon = "power", disabled = port })
	return items
end

local function toolbar(c: Kit.Ctx, device: Model.Device): Node
	local offline = View.offline_reason(device, c.now)
	local typing = c.pane.focus ~= nil
	-- Keys show on the buttons only while they act: not while a field takes the letters.
	local function keys(key: string): { string }?
		return if typing then nil else { key }
	end
	local menu = c.pane.menu
	local open = menu ~= nil and menu.id == "actions"
	local display = if device.board == "arm" then "The arm box has no display." else offline
	return Kit.row("bar", { justify = "between", wrap = true }, {
		Kit.row("acts", {}, {
			ui.node("buttons", { key = "often", label = "Board" }, {
				ui.button("Read status", { key = "status", icon = "activity", keys = keys("s"), disabled = offline or false, actions = { click = "do=read-status" } }),
				ui.button("Ping", { key = "ping", keys = keys("p"), disabled = offline or false, actions = { click = "do=ping" } }),
				ui.button("Display…", { key = "display", keys = keys("d"), disabled = display or false, actions = { click = "do=display" } }),
			}),
			ui.node("menu", {
				key = "actions",
				text = "Wi-Fi and more",
				caret = true,
				title = "Wi-Fi, photo, restart (w)",
				open = open,
				active = if open and menu then menu.active else nil,
				items = Control.menu(device, offline),
			}),
		}),
		Kit.row("tools", {}, {
			ui.node("input", {
				key = "find",
				text = c.pane.find.text,
				cursor = Line.caret(c.pane.find),
				placeholder = "Filter the wire",
				icon = "search",
				keys = { "/" },
				clear = true,
				min = { w = "24ch" },
			}),
			ui.button(if c.pane.paused then "Paused" else "Pause", {
				key = "pause",
				icon = "pause",
				on = c.pane.paused ~= nil,
				keys = keys("space"),
				actions = { click = "do=pause" },
			}),
		}),
	})
end

local function wire(c: Kit.Ctx, device: Model.Device, data: Model.BoxData, path: string): Node
	local loaded = data.wire
	local lines_h = math.max(8, c.rows - 20)
	local paused = c.pane.paused
	local all: { View.TrafficLine }
	if paused and paused.box == device.id then
		all = paused.lines
	elseif loaded.value then
		all = loaded.value.lines
	elseif loaded.error then
		return Kit.failed(path .. ".wire", "The wire could not be read", loaded.error)
	else
		return Kit.loading("wire", "text", 6)
	end
	local shown = View.traffic_shown(all, c.pane.find.text, LINES_SHOWN)
	local children: { Node } = {}
	local seen: { [string]: number } = {}
	for _, line in shown do
		local mark = View.TRAFFIC_MARK[line.kind] or { line.kind, "muted" }
		local id = line.at .. line.kind
		seen[id] = (seen[id] or 0) + 1
		table.insert(
			children,
			ui.node("text", {
				key = id .. "#" .. seen[id],
				spans = {
					ui.span(View.stamp(line.at, c.now) .. "  ", "mono dim"),
					ui.span(mark[1] .. "  ", if mark[2] == "" then "muted" else mark[2]),
					ui.span(line.text, if line.kind == "error" then "error" elseif line.kind == "event" or line.kind == "note" then "muted mono" else "mono"),
				},
			})
		)
	end
	if #children == 0 then
		local text = if #all == 0
			then "Nothing on the wire yet: events, commands and replies show here as they happen."
			else `No line holds “{c.pane.find.text}”.`
		table.insert(children, ui.node("empty", { key = "none", variant = "inline", icon = "activity", text = text }))
	end
	if paused and paused.box == device.id and loaded.value then
		local waiting = 0
		local last = paused.lines[#paused.lines]
		for _, line in loaded.value.lines do
			if not last or line.at > last.at then
				waiting += 1
			end
		end
		table.insert(children, ui.node("rule", {
			key = "paused",
			variant = "note",
			icon = "pause",
			label = if waiting > 0 then `Paused · {waiting} new {if waiting == 1 then "line waits" else "lines wait"}` else "Paused",
		}))
	end
	return ui.node("scroll", {
		key = "wire",
		stick = "end",
		noun = { "line", "lines" },
		max = { h = `{lines_h}lines` },
		role = "boxes.wire",
	}, children)
end

function Control.view(c: Kit.Ctx, device: Model.Device, data: Model.BoxData, path: string): Node
	local offline = View.offline_reason(device, c.now)
	local port = if data.wire.value and data.wire.value.port then data.wire.value.port else device.port
	local about = "Events and replies over MQTT"
		.. (if port then `, and what the board prints on {port}` else "; no serial port is linked")
	local children: { Node } = { toolbar(c, device), Kit.muted(about, "about") }
	table.insert(children, wire(c, device, data, path))
	table.insert(
		children,
		ui.node("input", {
			key = "line",
			text = c.pane.command.text,
			cursor = Line.caret(c.pane.command),
			placeholder = offline or "A command: STATUS · PING 1 · GPIO LIST · STM STATUS …",
			variant = "field",
			mono = true,
			icon = "terminal",
			-- An offline box takes no command: the field says why, and offers nothing to press.
			keys = if offline then nil else { "c" },
			readonly = offline ~= nil,
			buttons = if offline
				then nil
				else { { act = "send-command", text = "Send", variant = if c.pane.confirm then "default" else "primary", keys = { "enter" } } },
		})
	)
	return ui.node("col", { key = "control", gap = "md" }, children)
end

return Control
