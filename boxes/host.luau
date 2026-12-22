--!strict
-- The `panel` block and the host half's link to the helper.
--
-- One `lib/client` follows the helper's state by long poll for as long as the plugin is loaded; every
-- open pane draws from that one state, and the window half asks through `cx.hosts:send`.
--
-- A pane takes text and asks for confirmation in itself: an `input` node the block edits from its `key`
-- handler, and a confirm card with Cancel (esc) and the action (enter). Both are part of the view, so
-- they work in every replica of the pane (another window, the web client, the phone), which Tern's
-- window pickers (`cx:prompt`, `cx:pick`) do not.
--
-- Anything that changes a board is shown first, exactly as it will be sent, and sent once after enter.
--
-- Keys: up/down select a box; the letters on the detail card's buttons act on it; esc backs out.

local Client = require("./lib/client")
local Line = require("./lib/line")
local View = require("./lib/view")

type Device = View.Device
type State = View.State

local ui = tern.ui

local TICK_MS = 1000
local EVENTS_STEP = 50
local EVENTS_MAX = 500

type Prompt = {
	act: string,
	box: string,
	title: string,
	hint: string,
	line: Line.Line,
}
type Confirm = {
	act: string,
	box: string,
	title: string,
	-- Exactly what will be sent, line by line.
	lines: { string },
	note: string?,
	go: string,
	stay: string,
	danger: boolean,
	op: string,
	args: { [string]: any },
	busy: string,
	timeout_ms: number?,
	done: (data: any) -> (),
}
type Choice = { label: string, detail: string?, value: any }
type Pick = { act: string, box: string, title: string, items: { Choice }, index: number }
type Notice = { level: "error" | "info", text: string }
type Result = { title: string, lines: { string } }

type Args = { [string]: any }
type Done = (data: any) -> ()
-- A change to a board, as the confirmation needs it.
type Change = {
	act: string,
	device: Device,
	title: string,
	lines: { string },
	note: string?,
	go: string,
	op: string,
	args: Args,
	busy: string,
	done: Done,
}

type Pane = {
	cx: BlockCx,
	selected: string?,
	-- A box to select once the state names it (a launch argument, `open(box)`).
	want: string?,
	prompt: Prompt?,
	confirm: Confirm?,
	pick: Pick?,
	-- The call this pane waits for.
	busy: string?,
	notice: Notice?,
	result: Result?,
	more: { box: string, events: { View.Event } }?,
}

local state: State? = nil
local panes: { [number]: Pane } = {}
local ticking = false

local function with(node: Node, props: { [string]: any }): Node
	local p: { [string]: any } = node.p or {}
	for k, v in props do
		p[k] = v
	end
	node.p = p
	return node
end

local function trim(text: string): string
	return string.match(text, "^%s*(.-)%s*$") or ""
end

---------------------------------------------------------------------------
-- The helper

-- Draws every open pane again; a pane whose block ended is forgotten.
local function render_all()
	local live: { [number]: boolean } = {}
	for _, pane in tern.pane.list() do
		live[pane.pane] = true
	end
	for id, pane in panes do
		if live[id] then
			pane.cx:render()
		else
			panes[id] = nil
		end
	end
end

local function settle_selection(pane: Pane)
	local s = state
	if not s then
		return
	end
	-- A wanted box is looked for in the first state that arrives, and not again: a name nothing
	-- answers to must not move the selection later.
	local wanted = View.find(s, pane.want)
	pane.want = nil
	if wanted then
		pane.selected = wanted.id
	end
	for _, device in s.devices do
		if device.id == pane.selected then
			return
		end
	end
	pane.selected = if s.devices[1] then s.devices[1].id else nil
end

local client = Client.new({
	run = function(argv, opts, cb)
		tern.process.run(argv, { cwd = opts.cwd, timeout_ms = opts.timeout_ms }, function(result)
			cb(result)
		end)
	end,
	fetch = function(url, opts, cb)
		tern.fetch(url, { method = opts.method, headers = opts.headers, body = opts.body, timeout_ms = opts.timeout_ms }, function(result)
			cb(result)
		end)
	end,
	timer = function(ms, fn)
		tern.timer(ms, function()
			fn()
		end)
	end,
	exists = tern.fs.exists,
	read = function(path)
		local ok, text = pcall(tern.fs.read, path, 64 * 1024)
		return if ok then text else nil
	end,
	getenv = tern.getenv,
	encode = function(value)
		return tern.json.encode(value)
	end,
	decode = tern.json.decode,
	now = tern.now,
	dir = tern.plugin.dir,
	data = tern.plugin.data,
	windows = tern.runtime.os == "windows",
	on_state = function(next_state)
		state = next_state
		for _, pane in panes do
			settle_selection(pane)
		end
		render_all()
	end,
	on_change = render_all,
})

-- Relative times keep counting while a pane is open.
local function tick()
	if next(panes) == nil then
		ticking = false
		return
	end
	render_all()
	tern.timer(TICK_MS, function()
		tick()
	end)
end

---------------------------------------------------------------------------
-- Acting on a box

local function device_of(id: string?): Device?
	if state and id then
		for _, device in state.devices do
			if device.id == id then
				return device
			end
		end
	end
	return nil
end

local function say(pane: Pane, level: "error" | "info", text: string)
	pane.notice = { level = level, text = text }
end

local function focus(pane: Pane, id: string?)
	pane.cx:frame({ { "focus", if id then id else tern.json.null } :: { any } })
end

local function close_layers(pane: Pane)
	if pane.prompt then
		focus(pane, nil)
	end
	pane.prompt, pane.confirm, pane.pick = nil, nil, nil
end

-- One call to the helper; its error, if any, lands in the pane.
local function call(pane: Pane, busy: string, op: string, args: Args, timeout_ms: number?, done: Done)
	pane.busy = busy
	pane.notice = nil
	client.rpc(op, args, function(data, err)
		pane.busy = nil
		if err then
			say(pane, "error", err)
		else
			done(data)
		end
		if panes[pane.cx.pane] == pane then
			pane.cx:render()
		end
	end, timeout_ms)
end

-- A call for action `act` on box `id`, refused here when the box does not allow it now (it may have
-- gone offline since the action was chosen).
local function box_call(pane: Pane, act: string, id: string, busy: string, op: string, args: Args, timeout_ms: number?, done: Done)
	local device = device_of(id)
	if not device then
		return say(pane, "error", "That box is no longer in the list.")
	end
	local refusal = View.refusal(device, act, os.time())
	if refusal then
		return say(pane, "error", refusal)
	end
	call(pane, busy, op, args, timeout_ms, done)
end

local function show(pane: Pane, title: string, data: any)
	local lines = View.reply_lines(data)
	pane.result = { title = title, lines = if #lines > 0 then lines else { "(the board sent no data)" } }
end

local function ask(pane: Pane, act: string, device: Device, title: string, hint: string, value: string?)
	pane.prompt = { act = act, box = device.id, title = title, hint = hint, line = Line.new(value) }
	focus(pane, "dock.prompt.line")
end

local function wifi_read(pane: Pane, act: string, device: Device, op: string, busy: string, title: string)
	box_call(pane, act, device.id, busy, "request", { box = device.id, message = { type = "wifi", op = op } }, 60000, function(data)
		show(pane, title, data)
	end)
end

-- What each action does once the box allows it.
local begin: { [string]: (pane: Pane, device: Device) -> () } = {
	["read-status"] = function(pane, device)
		box_call(pane, "read-status", device.id, `Reading the status of {device.label}…`, "status", { box = device.id }, 60000, function(data)
			local shown: { [string]: any } = {}
			if type(data) == "table" then
				shown = { ESP = data.esp, STM32 = if data.stmError then "did not answer: " .. tostring(data.stmError) else data.stm }
			end
			show(pane, `Status of {device.label}, read now`, shown)
		end)
	end,
	["send-command"] = function(pane, device)
		ask(pane, "send-command", device, `Command for {device.label}`, "STATUS · STM STATUS · GPIO LIST · PING 1 · STM RF STATUS …")
	end,
	["show-text-on-display"] = function(pane, device)
		local rows = View.DISPLAY_ROWS - View.DISPLAY_FIRST_ROW
		local hint = `up to {rows} rows of {View.DISPLAY_COLUMNS} characters, | between rows`
		ask(pane, "show-text-on-display", device, `Text for the display of {device.label}`, hint)
	end,
	["list-wifi"] = function(pane, device)
		wifi_read(pane, "list-wifi", device, "list", `Reading the saved networks of {device.label}…`, `Saved Wi-Fi networks of {device.label}`)
	end,
	["scan-wifi"] = function(pane, device)
		wifi_read(pane, "scan-wifi", device, "scan", `{device.label} is scanning for networks…`, `Wi-Fi networks {device.label} sees`)
	end,
	["use-wifi-network"] = function(pane, device)
		ask(pane, "use-wifi-network", device, `Saved network {device.label} switches to`, "its name (SSID)")
	end,
	["forget-wifi-network"] = function(pane, device)
		ask(pane, "forget-wifi-network", device, `Saved network {device.label} forgets`, "its name (SSID)")
	end,
	["take-photo"] = function(pane, device)
		box_call(pane, "take-photo", device.id, `{device.label} is taking a photo…`, "camera", { box = device.id }, 180000, function(data)
			if type(data) ~= "table" or type(data.path) ~= "string" then
				return say(pane, "error", "The helper saved no photo.")
			end
			pane.result = {
				title = `Photo from {device.label}`,
				lines = { data.path, `{data.width or "?"}×{data.height or "?"} · {View.size(data.size)}` },
			}
			pane.cx:open(data.path)
		end)
	end,
	["update-firmware"] = function(pane, device)
		if state and not state.signingKey then
			return say(pane, "error", `No firmware signing key is stored, so no update can be signed: give its PEM file in "Boxes: settings".`)
		end
		call(pane, `Reading the releases for {device.label}…`, "releases", { box = device.id }, nil, function(data)
			local releases = if type(data) == "table" and type(data.releases) == "table" then data.releases else {}
			if #releases == 0 then
				local where = if state and state.releasesDir
					then ` in {state.releasesDir}`
					else `: no releases folder is set (command "Boxes: settings")`
				return say(pane, "info", `No firmware release fits {device.label}{where}.`)
			end
			local items: { Choice } = {}
			for _, release in releases do
				table.insert(items, {
					label = `{release.kind} {release.target} {release.version}`,
					detail = `{View.size(release.size)} · {release.path}`,
					value = release,
				})
			end
			pane.pick = { act = "update-firmware", box = device.id, title = `Firmware for {device.label}`, items = items, index = 1 }
		end)
	end,
	["cancel-firmware-update"] = function(pane, device)
		pane.confirm = {
			act = "cancel-firmware-update",
			box = device.id,
			title = `Cancel the firmware update of {device.label}?`,
			lines = { if device.job then View.job_text(device.job) else "" },
			note = "The board keeps the firmware it ran before.",
			go = "Cancel the update",
			stay = "Keep updating",
			danger = true,
			op = "firmware_cancel",
			args = { box = device.id },
			busy = `Cancelling the update of {device.label}…`,
			done = function(data)
				local cancelled = type(data) == "table" and data.cancelled == true
				say(pane, "info", if cancelled then `The update of {device.label} was cancelled.` else `No update was running on {device.label}.`)
			end,
		}
	end,
	["rename"] = function(pane, device)
		ask(pane, "rename", device, `New name for {device.label}`, "a name", device.label)
	end,
	["set-aliases"] = function(pane, device)
		ask(pane, "set-aliases", device, `Other names for {device.label}`, "names separated by commas; empty for none", table.concat(device.aliases, ", "))
	end,
	["set-board"] = function(pane, device)
		local items: { Choice } = {}
		for _, board in View.BOARDS do
			table.insert(items, { label = board, value = board })
		end
		table.insert(items, { label = "not set", detail = "forget the board", value = tern.json.null })
		local index = (table.find(View.BOARDS, device.board or "") or #items) :: number
		pane.pick = { act = "set-board", box = device.id, title = `The board behind {device.label}`, items = items, index = index }
	end,
	["open-home-folder"] = function(pane, device)
		if device.home then
			pane.cx:open(device.home)
		end
	end,
	["copy-id"] = function(pane, device)
		pane.cx:copy(device.id)
		say(pane, "info", `Copied {device.id}.`)
	end,
	["remove-box"] = function(pane, device)
		pane.confirm = {
			act = "remove-box",
			box = device.id,
			title = `Remove {device.label} from Boxes?`,
			lines = { `{device.label} · {device.id}` },
			note = "Its key is deleted from the credential store: without the key it cannot be added again. "
				.. "Its home folder is kept.",
			go = "Remove",
			stay = "Keep it",
			danger = true,
			op = "remove",
			args = { box = device.id },
			busy = `Removing {device.label}…`,
			done = function()
				say(pane, "info", `{device.label} was removed.`)
			end,
		}
	end,
	["more-events"] = function(pane, device)
		local have = if pane.more and pane.more.box == device.id then #pane.more.events else 0
		local limit = math.min(have + EVENTS_STEP, EVENTS_MAX)
		call(pane, `Reading the events of {device.label}…`, "events", { box = device.id, limit = limit }, nil, function(data)
			local events = if type(data) == "table" and type(data.events) == "table" then data.events else {}
			pane.more = { box = device.id, events = events }
		end)
	end,
}

-- Starts action `act` on box `id`, or says in the pane why not.
local function start(pane: Pane, act: string, id: string?)
	local device = device_of(id)
	if not device then
		return say(pane, "error", if state and #state.devices > 0 then "Select a box first." else "There is no box to act on yet.")
	end
	if pane.busy then
		return say(pane, "info", "One thing at a time: " .. pane.busy)
	end
	close_layers(pane)
	local refusal = View.refusal(device, act, os.time())
	if refusal then
		return say(pane, "error", refusal)
	end
	pane.notice = nil
	begin[act](pane, device)
end

-- A change to a board: nothing is sent until `go`.
local function confirm_change(pane: Pane, c: Change)
	pane.confirm = {
		act = c.act,
		box = c.device.id,
		title = c.title,
		lines = c.lines,
		note = c.note,
		go = c.go,
		stay = "Cancel",
		danger = false,
		op = c.op,
		args = c.args,
		busy = c.busy,
		timeout_ms = 60000,
		done = c.done,
	}
end

local function send_command(pane: Pane, device: Device, cmd: string)
	box_call(pane, "send-command", device.id, `Sending "{cmd}" to {device.label}…`, "command", { box = device.id, cmd = cmd }, 60000, function(data)
		show(pane, `{device.label} answered "{cmd}"`, data)
	end)
end

-- What a typed line becomes, by the action that asked for it.
local submit: { [string]: (pane: Pane, device: Device, text: string) -> () } = {
	["send-command"] = function(pane, device, cmd)
		-- The helper knows the firmware's command list: which lines it accepts and which only read.
		call(pane, `Checking "{cmd}"…`, "classify", { cmd = cmd }, nil, function(data)
			if type(data) ~= "table" or data.allowed ~= true then
				return say(pane, "error", `The board does not accept "{cmd}".`)
			end
			if data.readOnly == true then
				return send_command(pane, device, cmd)
			end
			confirm_change(pane, {
				act = "send-command",
				device = device,
				title = `Send this command to {device.label}?`,
				lines = { cmd },
				note = "It changes something on the board.",
				go = "Send",
				op = "command",
				args = { box = device.id, cmd = cmd },
				busy = `Sending "{cmd}" to {device.label}…`,
				done = function(reply)
					show(pane, `{device.label} answered "{cmd}"`, reply)
				end,
			})
		end)
	end,
	["show-text-on-display"] = function(pane, device, text)
		local rows = View.display_lines(text)
		if #rows == 0 then
			return say(pane, "error", "Nothing to show: no printable character was typed.")
		end
		local lines: { string } = {}
		for i, row in rows do
			table.insert(lines, `row {View.DISPLAY_FIRST_ROW + i - 1}: "{row}"`)
		end
		confirm_change(pane, {
			act = "show-text-on-display",
			device = device,
			title = `Show this on the display of {device.label}?`,
			lines = lines,
			note = "The rows below the board's own header are cleared first.",
			go = "Show",
			op = "request",
			args = { box = device.id, message = { type = "display", lines = rows, start = View.DISPLAY_FIRST_ROW, clear = true } },
			busy = `Writing to the display of {device.label}…`,
			done = function()
				say(pane, "info", `{device.label} shows the text.`)
			end,
		})
	end,
	["use-wifi-network"] = function(pane, device, ssid)
		confirm_change(pane, {
			act = "use-wifi-network",
			device = device,
			title = `Switch {device.label} to another Wi-Fi network?`,
			lines = { `wifi use "{ssid}"` },
			note = "The box drops its link while it switches; it stays away if that network is out of reach.",
			go = "Switch",
			op = "request",
			args = { box = device.id, message = { type = "wifi", op = "use", ssid = ssid } },
			busy = `Switching {device.label} to "{ssid}"…`,
			done = function(reply)
				show(pane, `{device.label} answered`, reply)
			end,
		})
	end,
	["forget-wifi-network"] = function(pane, device, ssid)
		confirm_change(pane, {
			act = "forget-wifi-network",
			device = device,
			title = `Make {device.label} forget a Wi-Fi network?`,
			lines = { `wifi forget "{ssid}"` },
			note = "Its password is gone from the box with it.",
			go = "Forget",
			op = "request",
			args = { box = device.id, message = { type = "wifi", op = "forget", ssid = ssid } },
			busy = `{device.label} is forgetting "{ssid}"…`,
			done = function(reply)
				show(pane, `{device.label} answered`, reply)
			end,
		})
	end,
	["rename"] = function(pane, device, label)
		call(pane, `Renaming {device.label}…`, "rename", { box = device.id, label = label }, nil, function()
			say(pane, "info", `{device.label} is now called {label}.`)
		end)
	end,
}

local function submit_prompt(pane: Pane)
	local prompt = pane.prompt
	if not prompt then
		return
	end
	local text = trim(prompt.line.text)
	close_layers(pane)
	local device = device_of(prompt.box)
	if not device then
		return say(pane, "error", "That box is no longer in the list.")
	end
	if prompt.act == "set-aliases" then
		local aliases: { string } = {}
		for part in string.gmatch(text, "[^,]+") do
			local alias = trim(part)
			if alias ~= "" then
				table.insert(aliases, alias)
			end
		end
		return call(pane, `Saving the names of {device.label}…`, "rename", { box = device.id, aliases = tern.json.array(aliases) }, nil, function()
			local names = table.concat(aliases, ", ")
			say(pane, "info", if #aliases > 0 then `{device.label} also answers to {names}.` else `{device.label} has no other names now.`)
		end)
	end
	if text == "" then
		return
	end
	-- The box may have gone offline while the line was typed.
	local refusal = View.refusal(device, prompt.act, os.time())
	if refusal then
		return say(pane, "error", refusal)
	end
	submit[prompt.act](pane, device, text)
end

local function go(pane: Pane)
	local c = pane.confirm
	if not c then
		return
	end
	-- Cleared before the call, so a second enter sends nothing.
	pane.confirm = nil
	box_call(pane, c.act, c.box, c.busy, c.op, c.args, c.timeout_ms, c.done)
end

local function choose(pane: Pane, index: number)
	local pick = pane.pick
	local item = pick and pick.items[index]
	if not pick or not item then
		return
	end
	pane.pick = nil
	local device = device_of(pick.box)
	if not device then
		return say(pane, "error", "That box is no longer in the list.")
	end
	if pick.act == "set-board" then
		call(pane, `Saving the board of {device.label}…`, "rename", { box = device.id, board = item.value }, nil, function()
			say(pane, "info", `{device.label}: board {item.label}.`)
		end)
	elseif pick.act == "update-firmware" then
		local release = item.value
		confirm_change(pane, {
			act = "update-firmware",
			device = device,
			title = `Update the {release.kind} firmware of {device.label}?`,
			lines = { `{release.kind} {release.target} {release.version} ({View.size(release.size)})`, tostring(release.path) },
			note = "The box restarts into the new firmware; a failed update goes back to the last good one where the board can.",
			go = "Update",
			op = "firmware",
			args = { box = device.id, kind = release.kind, path = release.path, version = release.version },
			busy = `Starting the update of {device.label}…`,
			done = function()
				say(pane, "info", `The update of {device.label} started; its progress shows in the table.`)
			end,
		})
	end
end

local function move(pane: Pane, by: number)
	local s = state
	if not s or #s.devices == 0 then
		return
	end
	local at = 1
	for i, device in s.devices do
		if device.id == pane.selected then
			at = i
		end
	end
	pane.selected = s.devices[math.clamp(at + by, 1, #s.devices)].id
	if pane.more and pane.more.box ~= pane.selected then
		pane.more = nil
	end
end

---------------------------------------------------------------------------
-- The view

local KEY_OF: { [string]: string } = {}
local MENU: { string } = {}
for _, action in View.ACTIONS do
	KEY_OF[action.key] = action.id
	table.insert(MENU, action.id)
end

local COLS: { Col } = {
	{ id = "state", head = "State", priority = 8 },
	{ id = "label", head = "Box", grow = 1, priority = 9 },
	{ id = "board", head = "Board", priority = 2 },
	{ id = "firmware", head = "Firmware", mono = true, priority = 4 },
	{ id = "signal", head = "Signal", align = "end", priority = 3 },
	{ id = "seen", head = "Last seen", align = "end", priority = 7 },
	{ id = "faults", head = "Faults", priority = 6 },
	{ id = "job", head = "Update", priority = 5 },
}

local function head(): Node
	local s = state
	local title: { Span | string } = { ui.span("Boxes", "title") }
	local badges: { Node } = {}
	if s then
		local c = View.counts(s)
		local meta = if c.total == 0 then "  none yet" else `  {c.online} of {c.total} online`
		if c.faults > 0 then
			meta ..= ` · {c.faults} {if c.faults == 1 then "fault" else "faults"}`
		end
		table.insert(title, ui.span(meta, "muted"))
		for i, broker in View.brokers(s) do
			table.insert(badges, with(ui.badge(broker.text, broker.tone), { key = "broker" .. i }))
		end
		if #s.brokers == 0 then
			table.insert(badges, with(ui.badge("no broker", "error"), { key = "broker0" }))
		end
	end
	return ui.node("row", { key = "head", justify = "between", align = "center", wrap = true }, {
		with(ui.text(title), { key = "title" }),
		ui.node("row", { key = "brokers", gap = "xs", wrap = true }, badges),
	})
end

-- Why the helper does not answer, and when the next try is.
local function problem_card(problem: string): Node
	local retry = client.retry_at
	local wait = if retry then math.max(0, math.ceil((retry - tern.now()) / 1000)) else nil
	return ui.card("The helper is not answering", {
		ui.button("Retry now", { key = "end", icon = "repeat", keys = { "r" }, actions = { click = "retry" } }),
		with(ui.code(problem), { key = "why" }),
		with(
			ui.text({
				ui.span(if wait then `Next try in {wait} s. ` else "Trying now. ", "muted"),
				ui.span("bun helper/cli.ts doctor", "code"),
				ui.span(" in the plugin's folder checks the setup.", "muted"),
			}),
			{ key = "hint" }
		),
	}, { key = "problem", tone = "error", ["end"] = "main.problem.end" })
end

local function boxes_table(pane: Pane, s: State, now: number): Node
	local rows: { { Cell } | TableRow } = {}
	for _, row in View.rows(s, now) do
		local cells: { Cell } = {
			{ text = if row.online then "online" else "offline", dot = if row.online then "success" else "error" },
			row.label,
			{ ui.span(row.board, "muted") },
			row.firmware,
			{ ui.span(row.signal, if row.weak then "warning" else "") },
			{ ui.span(row.seen, if row.online then "muted" else "warning") },
			{ ui.span(row.faults, "error") },
			{ ui.span(row.job, if row.job_state == "failed" then "error" elseif row.job_state == "running" then "accent" else "muted") },
		}
		table.insert(rows, { id = row.id, cells = cells, menu = MENU })
	end
	return with(
		ui.table(COLS, rows, {
			selectable = true,
			selected = pane.selected,
			empty = "No boxes yet: run “Boxes: add a box” or “Boxes: import devices.json” from the command palette.",
		}),
		{ key = "boxes" }
	)
end

-- A key as a button shows it: keycaps upper-case a letter, so a shifted one says so.
local function keycaps(key: string): { string }
	if #key == 1 and key ~= string.lower(key) then
		return { "shift", string.lower(key) }
	end
	return { key }
end

local function fact_list(facts: { View.Fact }): Node
	local items: { { Spans } } = {}
	for _, fact in facts do
		table.insert(items, { fact[1], fact[2] })
	end
	return ui.kv(items)
end

local function detail_card(pane: Pane, device: Device, now: number): Node
	local allowed = View.allowed(device, now)
	local buttons: { Node } = {}
	for _, action in View.ACTIONS do
		table.insert(
			buttons,
			ui.button(action.label, {
				key = action.id,
				size = "sm",
				variant = if allowed[action.id] then "default" else "quiet",
				keys = keycaps(action.key),
				actions = { click = "do=" .. action.id },
			})
		)
	end
	local children: { Node } = {
		ui.node("row", { key = "actions", gap = "xs", wrap = true }, buttons),
		with(fact_list(View.facts(device, now)), { key = "facts" }),
	}
	local stm = View.stm(device)
	if stm then
		table.insert(children, with(ui.text({ ui.span("STM32  ", "muted"), ui.span(stm) }), { key = "stm" }))
	end

	local job = device.job
	if job then
		local label = View.job_text(job) .. (if job.note and job.note ~= "" then " · " .. job.note else "")
		if job.state == "running" then
			table.insert(children, with(ui.progress(View.job_fraction(job), label), { key = "job" }))
		else
			local when = if job.finishedAt then " · " .. View.ago(job.finishedAt, now) else ""
			table.insert(children, with(ui.text({ ui.span(label .. when, if job.state == "failed" then "error" else "success") }), { key = "job" }))
		end
	end

	local faults = View.fault_rows(device, now)
	if #faults > 0 then
		local lines: { Node } = {}
		for i, fault in faults do
			local note = if fault.note ~= "" then "  " .. fault.note else ""
			table.insert(lines, with(ui.text({ ui.span(fault.line, "error"), ui.span(note, "muted") }), { key = "f" .. i }))
		end
		table.insert(children, with(ui.section(`Active faults ({#faults})`, lines), { key = "faults" }))
	end

	local more = if pane.more and pane.more.box == device.id then pane.more.events else nil
	local events = View.event_rows(more or device.events, now)
	if #events > 0 then
		local lines: { Node } = {}
		for i, event in events do
			table.insert(lines, with(ui.text({ ui.span(event[1] .. "  ", "muted mono"), ui.span(event[2]) }), { key = "e" .. i }))
		end
		local title = if more then `Events (the newest {#events}, heartbeats left out)` else `Newest events ({#events})`
		table.insert(children, with(ui.section(title, { ui.lines(lines) }), { key = "events" }))
	end

	local read = View.status_read(device, now)
	if read then
		local parts: { Node } = {}
		if #read.esp > 0 then
			table.insert(parts, with(fact_list(read.esp), { key = "esp" }))
		end
		if read.stm_error then
			table.insert(parts, with(ui.text({ ui.span("STM32 did not answer: " .. read.stm_error, "warning") }), { key = "stm-error" }))
		elseif #read.stm > 0 then
			table.insert(parts, with(ui.rule("STM32"), { key = "stm-rule" }))
			table.insert(parts, with(fact_list(read.stm), { key = "stm" }))
		end
		table.insert(children, with(ui.section("Last status read · " .. read.at, parts), { key = "status", collapsible = true, collapsed = true }))
	end

	return ui.card({ ui.span(device.label, "strong") }, children, {
		key = "detail",
		meta = if device.online then "online" else "offline",
		tone = if #device.faults > 0 then "error" elseif device.online then nil else "warning",
	})
end

local function result_card(result: Result): Node
	return ui.card(result.title, {
		ui.button("Close", { key = "end", size = "sm", variant = "quiet", keys = { "esc" }, actions = { click = "dismiss" } }),
		with(ui.code(table.concat(result.lines, "\n")), { key = "reply" }),
	}, { key = "result", ["end"] = "main.result.end" })
end

local function prompt_card(prompt: Prompt): Node
	return ui.card(prompt.title, {
		ui.node("row", { key = "end", gap = "sm" }, {
			ui.button("Cancel", { key = "cancel", variant = "quiet", keys = { "esc" }, actions = { click = "back" } }),
			ui.button("Next", { key = "go", variant = "primary", keys = { "enter" }, actions = { click = "prompt-go" } }),
		}),
		ui.node("input", { key = "line", text = prompt.line.text, cursor = Line.caret(prompt.line), placeholder = prompt.hint }),
	}, { key = "prompt", tone = "accent", ["end"] = "dock.prompt.end" })
end

local function confirm_card(confirm: Confirm): Node
	local children: { Node } = {
		ui.node("row", { key = "end", gap = "sm" }, {
			ui.button(confirm.stay, { key = "cancel", variant = "quiet", keys = { "esc" }, actions = { click = "back" } }),
			ui.button(confirm.go, {
				key = "go",
				variant = if confirm.danger then "danger" else "primary",
				keys = { "enter" },
				actions = { click = "confirm-go" },
			}),
		}),
		with(ui.code(table.concat(confirm.lines, "\n")), { key = "sent" }),
	}
	if confirm.note then
		table.insert(children, with(ui.text({ ui.span(confirm.note, "muted") }), { key = "note" }))
	end
	return ui.card(confirm.title, children, { key = "confirm", tone = if confirm.danger then "error" else "accent", ["end"] = "dock.confirm.end" })
end

local function pick_card(pick: Pick): Node
	local items: { Item } = {}
	for _, choice in pick.items do
		table.insert(items, { label = choice.label, detail = choice.detail })
	end
	local list = ui.list(items)
	local rows: { Node } = list.c or {}
	for i, child in rows do
		with(child, { key = "i" .. i, actions = { click = "pick=" .. i } })
	end
	with(list, { key = "items", selected = "dock.pick.items.i" .. pick.index })
	return ui.card(pick.title, {
		ui.button("Cancel", { key = "end", variant = "quiet", keys = { "esc" }, actions = { click = "back" } }),
		list,
	}, { key = "pick", tone = "accent", ["end"] = "dock.pick.end" })
end

local function legend(pane: Pane): Node
	local spans: { Span | string } = {}
	local function add(keys: { string }, what: string)
		for _, k in keys do
			table.insert(spans, ui.span(k, "key"))
		end
		table.insert(spans, ui.span(" " .. what .. "   ", "muted"))
	end
	if pane.prompt then
		add({ "enter" }, "next")
		add({ "esc" }, "cancel")
	elseif pane.confirm then
		add({ "enter" }, "send")
		add({ "esc" }, "cancel")
	elseif pane.pick then
		add({ "up", "down" }, "choose")
		add({ "enter" }, "take it")
		add({ "esc" }, "cancel")
	else
		add({ "up", "down" }, "select a box")
		add({}, "the keys on the buttons act on it")
		add({ "esc" }, "close a reply")
	end
	return with(ui.text(spans), { key = "keys" })
end

local function view(pane: Pane, cx: BlockCx): BlockView
	local now = os.time()
	local s = state
	local main: { Node } = { head() }
	local problem = client.problem
	if problem then
		table.insert(main, problem_card(problem))
	end
	local health = client.health
	if type(health) == "table" and type(health.problems) == "table" then
		for i, text in health.problems do
			table.insert(main, with(ui.text({ ui.span("⚠ " .. tostring(text), "warning") }), { key = "health" .. i }))
		end
	end
	if s then
		local device = device_of(pane.selected)
		local list = ui.node("col", { key = "list", grow = 1, basis = 0 }, { boxes_table(pane, s, now) })
		if device and cx.cols >= 150 then
			-- Wide enough for the table and the selected box side by side.
			local detail = with(detail_card(pane, device, now), { min = { w = "56ch" }, max = { w = "76ch" } })
			table.insert(main, ui.node("row", { key = "body", gap = "lg", align = "start" }, { list, detail }))
		else
			local body: { Node } = { list }
			if device then
				table.insert(body, detail_card(pane, device, now))
			end
			table.insert(main, ui.node("col", { key = "body", gap = "md" }, body))
		end
		if pane.result then
			table.insert(main, result_card(pane.result))
		end
	elseif not problem then
		table.insert(main, ui.node("shimmer", { key = "body", text = "Starting the helper…" }))
	end

	local dock: { Node } = {}
	if pane.notice then
		local tone = if pane.notice.level == "error" then "error" else "success"
		table.insert(dock, with(ui.text({ ui.span(pane.notice.text, tone) }), { key = "notice" }))
	end
	if pane.busy then
		table.insert(dock, ui.node("shimmer", { key = "busy", text = pane.busy }))
	end
	if pane.prompt then
		table.insert(dock, prompt_card(pane.prompt))
	elseif pane.confirm then
		table.insert(dock, confirm_card(pane.confirm))
	elseif pane.pick then
		table.insert(dock, pick_card(pane.pick))
	end
	table.insert(dock, legend(pane))
	return { main = ui.col(main), dock = ui.col(dock) }
end

---------------------------------------------------------------------------
-- The block

-- Esc backs out one layer: a question first, then what the last action left on screen.
local function back(pane: Pane): boolean
	if pane.prompt or pane.confirm or pane.pick then
		close_layers(pane)
	elseif pane.notice or pane.result or pane.more then
		pane.notice, pane.result, pane.more = nil, nil, nil
	else
		return false
	end
	return true
end

tern.block.define("panel", {
	init = function(cx: BlockCx, args: { string }, saved: any): Pane
		-- `args` arrive again on every restart: what the person selected since then wins over them.
		local selected: string? = if type(saved) == "table" and type(saved.selected) == "string" then saved.selected else nil
		local pane: Pane = {
			cx = cx,
			selected = selected,
			want = if selected then nil else args[1],
		}
		panes[cx.pane] = pane
		settle_selection(pane)
		if not ticking then
			ticking = true
			tern.timer(TICK_MS, function()
				tick()
			end)
		end
		return pane
	end,

	unmount = function(pane: Pane, _cx: BlockCx)
		if panes[pane.cx.pane] == pane then
			panes[pane.cx.pane] = nil
		end
	end,

	title = function(_pane: Pane): string?
		return View.status(state, client.problem).text
	end,

	view = view,

	key = function(pane: Pane, key: Key, _cx: BlockCx): boolean?
		local prompt = pane.prompt
		if prompt then
			-- On Windows AltGr arrives as ctrl+alt: a Turkish keyboard types | @ # \ { [ with it.
			local typed = key.text
			local altgr = key.ctrl and key.alt and not key.meta and typed ~= nil and typed ~= "" and not string.find(typed, "%c")
			if key.name == "enter" then
				submit_prompt(pane)
			elseif key.name == "escape" then
				close_layers(pane)
			elseif altgr then
				Line.insert(prompt.line, typed :: string)
			elseif key.ctrl or key.alt or key.meta or not Line.key(prompt.line, key.name, key.text) then
				return false
			end
			return true
		end
		if key.ctrl or key.alt or key.meta or key.name == "paste" then
			return false
		end
		local k = key.text or key.name
		if key.name == "escape" then
			return back(pane)
		elseif pane.confirm then
			if key.name ~= "enter" then
				return false
			end
			go(pane)
		elseif pane.pick then
			local pick = pane.pick
			if key.name == "enter" then
				choose(pane, pick.index)
			elseif key.name == "up" or k == "k" then
				pick.index = math.max(1, pick.index - 1)
			elseif key.name == "down" or k == "j" then
				pick.index = math.min(#pick.items, pick.index + 1)
			else
				return false
			end
		elseif key.name == "up" or k == "k" then
			move(pane, -1)
		elseif key.name == "down" or k == "j" then
			move(pane, 1)
		elseif k == "r" and client.problem then
			client.retry()
		elseif KEY_OF[k] then
			start(pane, KEY_OF[k], pane.selected)
		else
			return false
		end
		return true
	end,

	event = function(pane: Pane, ev: UiEvent, _cx: BlockCx)
		if ev.ev == "select" and type(ev.item) == "string" then
			if device_of(ev.item) then
				pane.selected = ev.item
				if pane.more and pane.more.box ~= ev.item then
					pane.more = nil
				end
			end
		elseif ev.ev == "focus" then
			-- A click in the line: it already has the caret while it shows.
			if pane.prompt then
				focus(pane, "dock.prompt.line")
			end
		elseif ev.ev == "action" then
			local act = ev.act
			if act == "do" and type(ev.value) == "string" then
				start(pane, ev.value, pane.selected)
			elseif act == "back" then
				close_layers(pane)
			elseif act == "dismiss" then
				pane.notice, pane.result, pane.more = nil, nil, nil
			elseif act == "retry" then
				client.retry()
			elseif act == "prompt-go" then
				submit_prompt(pane)
			elseif act == "confirm-go" then
				go(pane)
			elseif act == "pick" then
				choose(pane, tonumber(ev.value) or 0)
			elseif type(act) == "string" and View.action(act) and type(ev.item) == "string" and device_of(ev.item) then
				-- A row's menu: the action is for that row.
				pane.selected = ev.item
				start(pane, act, ev.item)
			end
		end
	end,

	save = function(pane: Pane): any
		return { selected = pane.selected }
	end,
})

---------------------------------------------------------------------------
-- The window half asks through `cx.hosts:send`

local function summary(): { [string]: any }
	local status = View.status(state, client.problem)
	return {
		ok = true,
		text = status.text,
		tone = status.tone,
		context = View.context(state, client.problem, os.time()),
		problem = client.problem,
		homes = if state then state.homesDir else nil,
		releases = if state then state.releasesDir else nil,
		signingKey = if state then state.signingKey else nil,
	}
end

tern.on("message", function(ev: HostMessage, _cx: EffectCx): any
	local data = ev.data
	if type(data) ~= "table" then
		return { ok = false, error = "The message has no operation." }
	end
	if data.op == "summary" then
		return summary()
	elseif data.op == "rpc" and type(data.name) == "string" then
		client.rpc(data.name, if type(data.args) == "table" then data.args else nil, function(result, err)
			ev:reply(if err then { ok = false, error = err } else { ok = true, data = result })
		end, if type(data.timeout_ms) == "number" then data.timeout_ms else nil)
		return nil
	elseif data.op == "restart" then
		client.restart(function(err)
			ev:reply(if err then { ok = false, error = err } else { ok = true })
		end)
		return nil
	elseif data.op == "select" and type(data.pane) == "number" then
		-- The window names the pane it focused. A remote host's window packs its host tag above 2^44.
		local pane = panes[data.pane % 2 ^ 44]
		if not pane then
			return { ok = false, error = "That pane is not a Boxes pane on this host." }
		end
		pane.want = if type(data.box) == "string" then data.box else nil
		settle_selection(pane)
		pane.cx:render()
		return { ok = true }
	end
	return { ok = false, error = `The host half does not know "{tostring(data.op)}".` }
end)

client.start()
