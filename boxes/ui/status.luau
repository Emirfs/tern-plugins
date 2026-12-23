--!strict
-- The Status view of a box: is it alive, what runs on it, is anything wrong. The board drawn, its numbers,
-- its faults with where to look, its firmware and the newest events, grouped.

local Kit = require("./kit")
local Model = require("../lib/model")
local View = require("../lib/view")

local ui = tern.ui
local with = Kit.with

local EVENTS_SHOWN = 10
local BARS = { strong = 4, good = 3, weak = 2, ["very weak"] = 1 }
local SEVERITY_TONE: { [string]: string } = { critical = "error", warning = "warning", info = "info" }

-- The board as a small figure: its lamp, the ESP32, the wire to what is behind it, and the signal's bars.
local function board(device: Model.Device): Node
	local info: { [string]: any } = device.info or {}
	local mood = View.mood(device)
	local stm = info.stm
	local silent = false
	for _, fault in device.faults do
		silent = silent or fault.code == "F01" or fault.code == "F02" or fault.code == "F03"
	end
	if type(stm) == "table" and stm.alive == false then
		silent = true
	end
	local behind = if device.board == "arm" then "Camera · arm" elseif device.board then "STM32" else "No board set"
	local lit = if device.online then BARS[View.signal_word(info.rssi)] or 0 else 0
	local bars: { Node } = {}
	for i = 1, 4 do
		table.insert(bars, ui.el("span", { key = "b" .. i, class = if i <= lit then "bx-bar on" else "bx-bar" }))
	end
	return ui.el("div", {
		key = "board",
		class = if device.online then "bx-board" else "bx-board off",
		role = "boxes.board",
		title = (View.BOARD_NAMES[device.board or ""] or "Board not set") .. (if device.online then ", online" else ", offline"),
	}, {
		ui.el("span", { key = "lamp", class = "bx-lamp", tone = View.MOOD_TONE[mood] }),
		ui.el("span", { key = "esp", class = "bx-chip", text = "ESP32" }),
		ui.el("span", {
			key = "wire",
			class = if silent then "bx-wire dead" else "bx-wire",
			tone = if silent then "error" else nil,
		}),
		ui.el("span", { key = "stm", class = if silent or not device.board then "bx-chip dim" else "bx-chip", text = behind }),
		ui.el("span", { key = "bars", class = "bx-bars" }, bars),
	})
end

local function numbers(device: Model.Device, now: number): Node
	local info: { [string]: any } = device.info or {}
	local dash = "—"
	local signal: StatItem = { label = "Signal", value = dash, sub = if device.online then "not told yet" else "offline" }
	if device.online and type(info.rssi) == "number" then
		local wifi = if type(info.ssid) == "string" and info.ssid ~= "" then " · " .. info.ssid else ""
		signal = {
			label = "Signal",
			value = `{info.rssi} dBm`,
			sub = View.signal_word(info.rssi) .. wifi,
			tone = if info.rssi < -80 then "warning" else nil,
		}
	end
	local up = View.uptime(device, now)
	local boots: { string } = {}
	if type(info.bootCount) == "number" then
		table.insert(boots, `{info.bootCount} boots`)
	end
	local reset = View.reset_reason(device)
	if reset then
		table.insert(boots, "last reset: " .. reset)
	end
	local running = View.running(device)
	local seen: { string } = {}
	if device.lastSeen then
		table.insert(seen, View.clock(device.lastSeen, now))
	end
	if type(info.ip) == "string" and info.ip ~= "" then
		table.insert(seen, info.ip)
	end
	return ui.node("stats", {
		key = "numbers",
		grow = 1,
		items = {
			signal,
			{
				label = "Uptime",
				value = if device.online and up then up else dash,
				sub = if #boots > 0 then table.concat(boots, " · ") else nil,
			},
			{
				label = "Firmware",
				value = running.esp or dash,
				sub = if running.stm then "STM32 " .. running.stm elseif device.board == "arm" then "ESP32 only" else "STM32 not told",
			},
			{
				label = "Last seen",
				value = View.ago(device.lastSeen, now),
				sub = if #seen > 0 then table.concat(seen, " · ") else nil,
				tone = if device.online then nil else "warning",
			},
		} :: { StatItem },
	})
end

local function fault_cards(c: Kit.Ctx, device: Model.Device, path: string): { Node }
	local cards: { Node } = {}
	for _, fault in device.faults do
		local known = c.faults[fault.code]
		local body: { Node } = {}
		if fault.detail and fault.detail ~= "" then
			table.insert(body, ui.node("text", { key = "detail", spans = { ui.span(fault.detail) } }))
		end
		if known then
			table.insert(body, ui.node("text", { key = "hint", spans = { ui.span("Look at  ", "muted"), ui.span(known.hint) } }))
		end
		local key = "fault-" .. fault.code
		table.insert(
			cards,
			Kit.card(path .. "." .. key, { ui.span(fault.code .. "  ", "mono"), ui.span(if fault.title ~= "" then fault.title else fault.name) }, {
				key = key,
				icon = "warn",
				tone = SEVERITY_TONE[if known then known.severity else "critical"] or "error",
				meta = View.fault_meta(fault, c.now),
			}, nil, body)
		)
	end
	return cards
end

-- What the releases folder holds for this box, in a line, and whether an update waits.
local function releases_line(c: Kit.Ctx, device: Model.Device, data: Model.BoxData): ({ Span | string }, boolean)
	local s = c.state
	if not s or not s.releasesDir then
		return { ui.span("No releases folder is set (command “Boxes: settings”).", "muted") }, false
	end
	local folder = View.short_path(s.releasesDir, c.user_home)
	local releases = data.releases
	if releases.error then
		return { ui.span(releases.error, "error") }, false
	elseif not releases.value then
		return { ui.span(`Looking in {folder}…`, "muted") }, false
	end
	local newer = View.updates(device, releases.value)
	if #newer > 0 then
		local spans: { Span | string } = {}
		for i, release in newer do
			table.insert(spans, ui.span((if i > 1 then ", " else "") .. `{release.kind} {release.version}`, "mono accent"))
		end
		table.insert(spans, ui.span(if #newer == 1 then " is newer" else " are newer", "accent"))
		table.insert(spans, ui.span(`  in {folder}`, "muted"))
		return spans, true
	elseif #releases.value == 0 then
		return { ui.span(`No release in {folder} fits this box.`, "muted") }, false
	end
	return { ui.span(`Up to date with {folder}`, "muted") }, false
end

local function firmware(c: Kit.Ctx, device: Model.Device, data: Model.BoxData, path: string): Node
	local info: { [string]: any } = device.info or {}
	local running = View.running(device)
	local job = device.job
	local updating = job ~= nil and job.state == "running"
	local line, waits = releases_line(c, device, data)
	local esp: { Span | string } = { ui.span(running.esp or "unknown", "mono") }
	if type(info.rolledBack) == "string" and info.rolledBack ~= "" then
		table.insert(esp, ui.span(`  rolled back from {info.rolledBack}`, "warning"))
	elseif info.pendingVerify == true then
		table.insert(esp, ui.span("  new image not confirmed yet", "pending"))
	end
	local facts: { { any } } = { { "ESP32", esp } }
	local stm = View.stm(device)
	if stm then
		table.insert(facts, { "STM32" :: any, stm })
	end
	table.insert(facts, { "Releases" :: any, line })
	local body: { Node } = { with(ui.kv(facts), { key = "facts" }) }
	if job then
		local label = View.job_text(job) .. (if job.note and job.note ~= "" then " · " .. job.note else "")
		if updating then
			table.insert(body, with(ui.progress(View.job_fraction(job), label), { key = "job" }))
		else
			local when = if job.finishedAt then " · " .. View.ago(job.finishedAt, c.now) else ""
			table.insert(body, ui.node("text", { key = "job", spans = { ui.span(label .. when, if job.state == "failed" then "error" else "muted") } }))
		end
	end
	local tail: Node
	if updating then
		tail = ui.button("Cancel update", { size = "sm", variant = "danger", keys = { "x" }, actions = { click = "do=cancel-update" } })
	else
		local why: string? = View.offline_reason(device, c.now)
		if not why and c.state and not c.state.signingKey then
			why = "No firmware signing key is stored (command “Boxes: settings”)."
		end
		tail = ui.button("Update…", {
			size = "sm",
			variant = if waits and not why and not c.pane.confirm then "primary" else "default",
			keys = { "u" },
			disabled = why or false,
			actions = { click = "do=update" },
		})
	end
	return Kit.card(path .. ".firmware", "Firmware", {
		key = "firmware",
		icon = "cpu",
		grow = 1,
		basis = 0,
		min = { w = "46ch" },
	}, tail, body)
end

local function signal(data: Model.BoxData): Node
	local history = data.signal.value
	local children: { Node } = {}
	if history and #history.signal >= 2 then
		local values: { number } = {}
		for _, point in history.signal do
			table.insert(values, point.value)
		end
		local drops = if history.drops > 0 then ` · went offline {history.drops}×` else ""
		table.insert(children, ui.node("text", { key = "about", spans = { ui.span(`Signal, last {history.hours} hours{drops}`, "muted") } }))
		table.insert(
			children,
			ui.node("chart", {
				key = "chart",
				kind = "line",
				size = "sm",
				series = values,
				unit = "dBm",
				min = -95,
				max = -35,
				marks = { { value = -80, tone = "warning", title = "weak below -80 dBm" } },
			})
		)
	elseif data.signal.loading and not history then
		table.insert(children, Kit.muted("Signal", "about"))
		table.insert(children, ui.node("skeleton", { key = "chart", shape = "block" }))
	else
		table.insert(children, Kit.muted("Signal", "about"))
		table.insert(children, Kit.muted("No history yet: it is drawn from the heartbeats in the home's events folder.", "none"))
	end
	return ui.node("col", { key = "signal", gap = "sm", grow = 1, basis = 0, min = { w = "40ch" } }, children)
end

local function status_read(device: Model.Device, now: number): Node
	local read = View.status_read(device, now)
	local offline = View.offline_reason(device, now)
	local button = ui.button("Read status", {
		key = "now",
		size = "sm",
		icon = "repeat",
		keys = { "s" },
		disabled = offline or false,
		actions = { click = "do=read-status" },
	})
	if not read then
		return Kit.row("read", { justify = "between" }, {
			Kit.muted("Status was never read: the numbers above come from its heartbeats.", "about"),
			button,
		})
	end
	local parts: { Node } = {}
	if #read.esp > 0 then
		local items: { { any } } = {}
		for _, fact in read.esp do
			table.insert(items, { fact[1] :: any, { ui.span(fact[2], "mono") } })
		end
		table.insert(parts, with(ui.kv(items), { key = "esp" }))
	end
	if read.stm_error then
		table.insert(parts, ui.node("text", { key = "stm-error", spans = { ui.span("The STM32 did not answer: " .. read.stm_error, "warning") } }))
	elseif #read.stm > 0 then
		local items: { { any } } = {}
		for _, fact in read.stm do
			table.insert(items, { fact[1] :: any, { ui.span(fact[2], "mono") } })
		end
		table.insert(parts, with(ui.rule("STM32"), { key = "stm-rule" }))
		table.insert(parts, with(ui.kv(items), { key = "stm" }))
	end
	return ui.node("col", { key = "read", gap = "sm" }, {
		Kit.row("bar", { justify = "between" }, { Kit.muted("Last status read", "about"), button }),
		ui.node("section", { key = "answer", head = { ui.span(read.at) }, collapsible = true, collapsed = true }, parts),
	})
end

local EVENT_COLS: { Col } = {
	{ id = "when", head = "When", mono = true, priority = 8 },
	{ id = "event", head = "Event", grow = 1, priority = 9 },
	{ id = "count", head = "Times", align = "end", mono = true, priority = 5 },
}

local function events(c: Kit.Ctx, device: Model.Device): Node
	local more = if c.pane.more and c.pane.more.box == device.id then c.pane.more.events else nil
	local groups = View.group_events(more or device.events, device.label, if more then 60 else EVENTS_SHOWN)
	local rows: { { Cell } | TableRow } = {}
	for i, group in groups do
		local when = View.clock(group.at, c.now)
		local event: { Span | string } = { ui.span(group.title) }
		if group.detail ~= "" then
			table.insert(event, ui.span("  " .. group.detail, "muted"))
		end
		local times: Cell = ""
		if group.count > 1 then
			times = { ui.span(`{group.count}×`), ui.span(`  since {View.clock(group.first, c.now)}`, "muted") }
		end
		table.insert(rows, {
			id = "e" .. i,
			cells = { when, { text = event, dot = group.tone }, times },
		})
	end
	local about = if more then `Events, the newest {#more} (heartbeats left out)` else "Recent events"
	return ui.node("col", { key = "events", gap = "sm" }, {
		Kit.row("bar", { justify = "between" }, {
			Kit.muted(about, "about"),
			ui.button("Earlier events", { key = "more", size = "sm", variant = "quiet", keys = { "e" }, actions = { click = "do=more-events" } }),
		}),
		with(ui.table(EVENT_COLS, rows, { empty = "Nothing has happened on this box yet." }), { key = "table" }),
	})
end

return function(c: Kit.Ctx, device: Model.Device, data: Model.BoxData, path: string): Node
	local children: { Node } = {
		ui.node("row", { key = "top", gap = "lg", align = "center", wrap = true }, { board(device), numbers(device, c.now) }),
	}
	for _, card in fault_cards(c, device, path) do
		table.insert(children, card)
	end
	table.insert(children, ui.node("row", { key = "mid", gap = "lg", align = "start", wrap = true }, {
		firmware(c, device, data, path .. ".mid"),
		signal(data),
	}))
	table.insert(children, status_read(device, c.now))
	table.insert(children, events(c, device))
	return ui.node("col", { key = "status", gap = "lg" }, children)
end
