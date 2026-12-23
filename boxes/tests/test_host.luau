--!strict
-- The `panel` block end to end: host.luau under a stub runtime, with a fake helper behind it.
local check = require("./check")
local fixture = require("./fixture")
local stub = require("./stub")
local Model = require("../lib/model")

local ROOT = "boxes"
local key = stub.key
-- A reason that is not there holds nothing.
local function has(text: any, part: string): boolean
	return type(text) == "string" and stub.has(text, part)
end

local BENCH, KITCHEN, ROOF = "fa-0000aaaa", "fa-0000bbbb", "fa-0000cccc"

-- The clock of the stub at the fixture's moment.
local function host(): stub.Host
	local h = stub.host(ROOT)
	h.clock = fixture.NOW
	return h
end

local function open(h: stub.Host, saved: any?): any
	return h.blocks.panel.init(h.cx, {}, saved)
end

local function view(h: stub.Host, pane: any): any
	return h.blocks.panel.view(pane, h.cx)
end

local function shown(h: stub.Host, pane: any): string
	return stub.text(view(h, pane))
end

local function press(h: stub.Host, pane: any, name: string, text: string?, shift: boolean?): any
	local k = key(name, text)
	k.shift = shift == true
	return h.blocks.panel.key(pane, k, h.cx)
end

local function type_line(h: stub.Host, pane: any, text: string)
	for char in string.gmatch(text, ".") do
		press(h, pane, if char == " " then "space" else string.lower(char), char)
	end
end

local function click(h: stub.Host, pane: any, act: string, id: string?)
	local name, value = string.match(act, "^([^=]+)=(.+)$")
	h.blocks.panel.event(pane, { ev = "action", id = id or "main.x", act = name or act, value = value }, h.cx)
end

local function Model_draft_text(pane: any, id: string): string
	return Model.draft(pane, id).text
end

-- The node that has the keys once the pane is drawn (a frame tells Tern when it changes).
local function focus(h: stub.Host, pane: any): string?
	view(h, pane)
	local frame = h.frames[#h.frames]
	local target = frame and frame[1][2]
	check.eq(if type(target) == "string" then target else nil, pane.focused, "the last focus frame names the node that has the keys")
	return pane.focused
end

local function node(h: stub.Host, pane: any, name: string): any
	return stub.node(view(h, pane), name)
end

-- What the fake helper answers each read of a view with.
local READS: { [string]: any } = {
	faults = fixture.FAULTS,
	history = fixture.signal(),
	releases = fixture.RELEASES,
	traffic = fixture.wire(),
	home = function(body: any): any
		return fixture.home(if body.box == BENCH then "Bench" elseif body.box == KITCHEN then "Kitchen" else "Roof")
	end,
	card = function(body: any): any
		return fixture.card(body.id, if body.id == "c0ffee01" then "Wired remote bus" else "Infrared remote", "Bench")
	end,
	journal = function(body: any): any
		return fixture.journal(body.day)
	end,
	document = function(body: any): any
		return { name = body.name, file = "C:\\boxes\\Bench\\" .. body.name, text = "# Bench\n\nPin 5 is the bus enable.\n", changedAt = fixture.iso(3600), truncated = false }
	end,
}

-- Draws the pane and answers what its view reads from the helper, until nothing more is asked.
local function settle(h: stub.Host, pane: any, over: { [string]: any }?)
	for _ = 1, 5 do
		view(h, pane)
		local answered = false
		for _, fetch in h.pending("/rpc") do
			local body = stub.decode(fetch.opts.body)
			local answer = if over and over[body.op] ~= nil then over[body.op] else READS[body.op]
			if answer ~= nil then
				if type(answer) == "function" then
					answer = answer(body)
				end
				h.answer(fetch, { data = { ok = true, data = answer } })
				answered = true
			end
		end
		if not answered then
			break
		end
	end
end

-- Answers the one call for `op` that waits.
local function reply(h: stub.Host, op: string, data: any, err: string?)
	for _, fetch in h.pending("/rpc") do
		if stub.decode(fetch.opts.body).op == op then
			h.answer(fetch, { data = if err then { ok = false, error = err } else { ok = true, data = data } })
			return
		end
	end
	error(`no "{op}" call waits for the helper`)
end

local function waits(h: stub.Host, op: string): number
	local n = 0
	for _, fetch in h.pending("/rpc") do
		if stub.decode(fetch.opts.body).op == op then
			n += 1
		end
	end
	return n
end

-- A pane over the three boxes of the fixture, its first view's reads answered.
local function fleet(saved: any?): (stub.Host, any, stub.Fetch)
	local h = host()
	local pane = open(h, saved)
	local poll = stub.boot(h, fixture.fleet(1))
	settle(h, pane)
	return h, pane, poll
end

-- A window reports its agents (and what it did); the host half's answer.
local function window(h: stub.Host, data: { [string]: any }?): any
	local message: { [string]: any } = { op = "agents", window = "w1", agents = {}, transcripts = {}, results = {} }
	for k, v in data or {} do
		message[k] = v
	end
	return h.handlers.message({ data = message, reply = function() end }, nil)
end

---------------------------------------------------------------------------
-- The page

-- Before the helper answers the pane says what it waits for; then it is the boxes
do
	local h = host()
	local pane = open(h)
	local text = shown(h, pane)
	check.truthy(has(text, "Starting the helper"), "a pane opened before the helper answered says what it waits for")
	check.eq(h.blocks.panel.title(pane), "Boxes …", "and its title does not invent a count")
	check.eq(node(h, pane, "add").p.disabled, "The helper is not answering yet.", "nothing can be added yet, and the button says why")

	stub.boot(h, fixture.fleet(1))
	settle(h, pane)
	text = shown(h, pane)
	check.truthy(has(text, "2 of 3 online · 1 fault"), "the head counts the boxes")
	check.truthy(has(text, "1 of 2 brokers") and has(text, "broker-b connecting"), "the brokers are badges")
	check.eq(h.blocks.panel.title(pane), "Boxes 2/3 · 1 fault", "the title is the status line")
	check.eq(pane.selected, BENCH, "the first box is selected")
	check.truthy(has(text, "Online") and has(text, "Software 0.8.2") and has(text, "Strong signal") and has(text, "No faults"), "the selected box's status in plain words")
	check.truthy(has(text, "C:\\boxes\\Bench"), "and its home folder")
end

-- A narrow pane folds the boxes into a select; a wide one lists them beside the selected box
do
	local h, pane = fleet()
	check.eq(node(h, pane, "side"), nil, "119 columns: no list beside the box")
	local pick = node(h, pane, "pick")
	check.eq(pick.k, "select", "a select picks the box instead")
	check.eq(pick.p.value, BENCH, "showing the selected one")
	check.eq(pick.p.options[3].detail, "Offline for 2 h", "each option says how its box is doing")
	h.blocks.panel.event(pane, { ev = "change", id = "main.body.box.top.end.pick", value = ROOF }, h.cx)
	check.eq(pane.selected, ROOF, "choosing an option selects that box")

	h.cx.cols = 240
	check.eq(node(h, pane, "pick"), nil, "243 columns: no select")
	local list = node(h, pane, "boxes")
	check.eq(list.p.selected, "main.body.side.boxes." .. ROOF, "the list marks the selected box")
	check.truthy((has(stub.text(list.c[1]), "Bench") and has(stub.text(list.c[1]), "Online · 0.8.2 · strong signal")), "a row: name and a line in plain words: " .. stub.text(list.c[1]))
	check.truthy((has(stub.text(list.c[2]), "F01 The STM32 is silent") and has(stub.text(list.c[2]), "F01")), "a box with a fault says so and wears its code")
	check.eq(stub.node(list.c[1], "mark").p.text, "LG", "the mark says which board it is")
	h.blocks.panel.event(pane, { ev = "select", id = "main.body.side.boxes", item = "main.body.side.boxes." .. KITCHEN }, h.cx)
	check.eq(pane.selected, KITCHEN, "a click on a row selects it")

	-- The filter narrows the list as it is typed, and the selection stays on a box that shows.
	press(h, pane, "/", "/")
	check.eq(focus(h, pane), "main.body.side.filter", "the filter takes the keys")
	type_line(h, pane, "roof")
	check.eq(#node(h, pane, "boxes").c, 1, "one box matches")
	check.eq(pane.selected, ROOF, "and is selected")
	press(h, pane, "escape")
	check.eq(#node(h, pane, "boxes").c, 3, "escape clears the filter")
	check.eq(focus(h, pane), nil, "and gives the keys back")
end

-- Up and down pick a box
do
	local h, pane = fleet()
	press(h, pane, "down")
	check.eq(pane.selected, KITCHEN, "down")
	press(h, pane, "down")
	press(h, pane, "down")
	check.eq(pane.selected, ROOF, "the last box is the end")
	press(h, pane, "up")
	check.eq(pane.selected, KITCHEN, "up")
end

-- The long poll brings a new state: a box that went offline shows as offline
do
	local h, pane, poll = fleet()
	check.truthy(has(poll.url, "/state?wait=1&timeout=25000"), "the poll waits on the revision shown")
	local renders = h.renders
	local next_state = fixture.fleet(2)
	next_state.devices[1] = fixture.offline(BENCH, "Bench", 150)
	h.answer(poll, { data = next_state })
	check.truthy(h.renders > renders, "the pane is drawn again")
	local text = shown(h, pane)
	check.truthy(has(text, "Offline, last seen 2 min 30 s ago"), "the selected box turns offline, with since when")
	check.eq(h.blocks.panel.title(pane), "Boxes 1/3 · 1 fault", "the title follows")
	check.eq(#h.pending("/state?wait=2"), 1, "and the poll goes on from the new revision")

	-- Relative times keep counting without news from the helper.
	renders = h.renders
	h.advance(3000)
	check.truthy(h.renders > renders, "the pane draws again as time passes")
	check.truthy(has(shown(h, pane), "Offline, last seen 2 min 33 s ago"), "last seen counts on")
end

-- The helper stops answering: the pane says why and when it tries again; r tries now
do
	local h, pane, poll = fleet()
	h.answer(poll, { error = "io: connection refused" })
	local text = shown(h, pane)
	check.truthy(has(text, "The helper is not answering"), "the pane says the helper is down")
	check.truthy(has(text, "The helper stopped answering: io: connection refused"), "and why")
	check.truthy(has(text, "Next try in 1 s"), "and when it tries again")
	check.truthy(has(text, "Bench") and has(text, "Helper down"), "the last state stays on screen, marked in the head")
	check.eq(h.blocks.panel.title(pane), "Boxes 2/3 · 1 fault · helper down", "the title says the count is old")
	check.eq(#h.procs, 1, "ensure has not run again yet")

	press(h, pane, "r", "r")
	check.eq(#h.procs, 2, "r runs ensure now")
	h.finish(h.procs[2], { status = 1, stderr = "boxd did not start on port 7431; see boxd.log." })
	check.truthy(has(shown(h, pane), "The helper did not start: boxd did not start on port 7431; see boxd.log."), "the helper's own last line")
	click(h, pane, "refresh")
	check.eq(#h.procs, 3, "Retry now does the same")
	h.finish(h.procs[3], { data = stub.health() })
	h.answer(h.pending("/state")[1], { data = fixture.fleet(9) })
	check.eq(has(shown(h, pane), "The helper is not answering"), false, "the problem is gone")
end

-- A helper that never started: the error, and no boxes to show
do
	local h = host()
	local pane = open(h)
	h.finish(h.procs[1], { status = 1, stderr = "Port 7431 is used by another program." })
	local text = shown(h, pane)
	check.truthy(has(text, "The helper did not start: Port 7431 is used by another program."), "why it did not start")
	check.truthy(has(text, "Retry now") and has(text, "bun helper/cli.ts doctor"), "what to do about it")
	check.eq(has(text, "Starting the helper"), false, "it no longer says it is starting")
end

-- No boxes: what a box is, and how to add one
do
	local h = host()
	local pane = open(h)
	stub.boot(h, fixture.state(1, {}))
	local text = shown(h, pane)
	check.truthy(has(text, "No boxes yet") and has(text, "A box is one of your ESP boards"), "the empty state says what a box is")
	check.truthy(has(text, "Import a devices.json…") and has(text, "New box…"), "and offers to add one")
	press(h, pane, "i", "i")
	check.eq(pane.form.title, "Import a devices.json", "i opens the import form")
	type_line(h, pane, "~/project/devices.json")
	press(h, pane, "enter")
	check.same(h.rpcs("import")[1], { op = "import", path = "~/project/devices.json" }, "the path goes to the helper")
	reply(h, "import", { ids = { "fa-1", "fa-2" } })
	check.eq(h.toasts[#h.toasts], "Imported 2 boxes", "and the pane says how many came")
end

---------------------------------------------------------------------------
-- Status

-- The board, its numbers, the faults with where to look, the firmware, the events grouped
do
	local h, pane = fleet()
	local text = shown(h, pane)
	check.truthy((has(text, "Signal") and has(text, "-58 dBm") and has(text, "strong · workshop")), "the signal with a word for it: " .. text)
	check.truthy((has(text, "Uptime") and has(text, "1 h") and has(text, "14 boots · last reset: software restart")), "uptime, boots and the last reset")
	check.truthy((has(text, "Firmware") and has(text, "0.8.2") and has(text, "STM32 2.1.0")), "both firmware versions")
	check.truthy((has(text, "Last seen") and has(text, "12 s ago")), "last seen")
	check.eq(node(h, pane, "board").p.title, "Wired bus adapter, online", "the drawn board says which board it is and that it is on")
	check.truthy(has(text, "Signal, last 6 hours · went offline 2×"), "the signal's history has a caption")
	check.eq(#node(h, pane, "chart").p.series, 12, "and a point per reading")
	check.same(h.rpcs("history")[1], { op = "history", box = BENCH, hours = 6 }, "read from the helper for this box")

	-- A newer release in the releases folder: Update is the screen's primary action.
	check.truthy(has(text, "esp 0.9.0") and has(text, " is newer"), "a newer release is named")
	local update = stub.node(node(h, pane, "firmware"), "end")
	check.eq(update.p.variant, "primary", "Update is the primary action then")
	check.eq(update.p.disabled, false, "and can be pressed")

	press(h, pane, "down")
	settle(h, pane)
	text = shown(h, pane)
	check.truthy((has(text, "F01") and has(text, "The STM32 is silent")), "an active fault has a card of its own")
	check.truthy((has(text, "Look at") and has(text, "Its supply and the UART wires.")), "with where to look, from the helper's list of faults")
	check.truthy(has(text, "no frame for 40 s"), "and what the board said")
	check.eq(node(h, pane, "fault-F01").p.tone, "error", "a critical fault is the one thing on the view in red")

	press(h, pane, "down")
	settle(h, pane)
	update = stub.node(node(h, pane, "firmware"), "end")
	check.truthy(has(update.p.disabled, "Roof is offline since"), "an offline box cannot be updated, and the button says why")
	check.truthy(has(stub.node(node(h, pane, "read"), "now").p.disabled, "this needs the board"), "nor read")
	check.truthy((has(shown(h, pane), "Signal") and has(shown(h, pane), "—") and has(shown(h, pane), "offline")), "its last signal is not shown as current")
end

-- Forty events that read the same are one line
do
	local h = host()
	local pane = open(h)
	local state = fixture.fleet(1)
	local events = {}
	for i = 1, 20 do
		table.insert(events, { name = "online", at = fixture.iso(i * 60), text = "Bench is online: Wi-Fi workshop (RSSI -58 dBm), firmware 0.8.2." })
	end
	state.devices[1].events = events
	stub.boot(h, state)
	settle(h, pane)
	local rows = node(h, pane, "table").p.rows
	check.eq(#rows, 1, "twenty times online is one row")
	check.truthy(has(stub.text(rows[1].cells), "Came online") and has(stub.text(rows[1].cells), "20×"), "with a count: " .. stub.text(rows[1].cells))

	-- Earlier events are read from the home on request.
	press(h, pane, "e", "e")
	check.same(h.rpcs("events")[1], { op = "events", box = BENCH, limit = 50 }, "e asks for fifty")
	reply(h, "events", { events = { { name = "offline", at = fixture.iso(9000), text = "Bench is offline: nothing from it for 150 s." } } })
	check.truthy(has(shown(h, pane), "Went offline"), "and they show")
	press(h, pane, "escape")
	check.eq(has(shown(h, pane), "Went offline"), false, "escape goes back to the newest")
end

-- Reading the status and updating the firmware
do
	local h, pane = fleet()
	press(h, pane, "s", "s")
	check.same(h.rpcs("status")[1], { op = "status", box = BENCH }, "s reads the status")
	check.truthy(has(shown(h, pane), "Reading the status of Bench…"), "the pane says what it waits for")
	press(h, pane, "s", "s")
	check.eq(#h.rpcs("status"), 1, "a second s while the first runs sends nothing")
	reply(h, "status", { at = fixture.iso(0), esp = { version = "0.8.2" } })
	check.eq(h.toasts[#h.toasts], "Status of Bench read", "and that it arrived")

	-- u offers the releases that fit; the chosen one asks first.
	press(h, pane, "u", "u")
	check.eq(pane.pick.loading, "Reading the releases…", "u reads the releases")
	reply(h, "releases", fixture.RELEASES)
	local text = shown(h, pane)
	check.truthy((has(text, "esp esp32-lg 0.9.0") and has(text, "newer · 958.0 KiB")), "each release with whether it is newer: " .. text)
	check.truthy((has(text, "esp esp32-lg 0.8.2") and has(text, "running now")), "or what runs now")
	press(h, pane, "enter")
	check.eq(pane.confirm.title, "Update the esp firmware of Bench?", "the first one, after a question")
	check.eq(#h.rpcs("firmware"), 0, "nothing is sent before the answer")
	press(h, pane, "enter")
	check.same(h.rpcs("firmware")[1], { op = "firmware", box = BENCH, kind = "esp", path = "C:\\releases\\esp32-lg-0.9.0.bin", version = "0.9.0" }, "enter starts it")
	reply(h, "firmware", { started = true })

	-- While it runs: its progress, and Cancel instead of Update.
	local state = fixture.fleet(2)
	state.devices[1].job = { kind = "esp", target = "esp32-lg", version = "0.9.0", state = "running", stage = "upload", done = 42, total = 100, startedAt = fixture.iso(30) }
	h.answer(h.pending("/state")[1], { data = state })
	text = shown(h, pane)
	check.truthy(has(text, "esp 0.9.0 · upload 42%") and has(text, "Cancel update"), "progress and Cancel")
	press(h, pane, "x", "x")
	check.eq(pane.confirm.danger, true, "cancelling asks, as a destructive thing")
	press(h, pane, "escape")
	check.eq(pane.confirm, nil, "escape keeps updating")
	check.eq(#h.rpcs("firmware_cancel"), 0, "and sends nothing")
end

---------------------------------------------------------------------------
-- Views

-- Tab, shift+Tab, [ and ] switch views; a click on a tab does too; each view reads what it shows
do
	local h, pane = fleet()
	check.eq(node(h, pane, "nav").p.active, "status", "a pane opens on Status")
	check.eq(node(h, pane, "nav").p.items[4].badge, "2", "the Protocols tab counts the cards")
	press(h, pane, "tab")
	check.eq(pane.view, "chat", "tab")
	check.eq(focus(h, pane), "main.body.box.chat.draft", "the chat's composer takes the keys as its view opens")
	press(h, pane, "tab")
	check.eq(pane.view, "control", "tab works from the composer too")
	check.eq(focus(h, pane), nil, "leaving the chat gives the keys back")
	press(h, pane, "]", "]")
	check.eq(pane.view, "protocols", "]")
	press(h, pane, "[", "[")
	press(h, pane, "tab", nil, true)
	check.eq(pane.view, "chat", "[ and shift+tab go back")
	h.blocks.panel.event(pane, { ev = "select", id = "main.body.box.nav", item = "files" }, h.cx)
	check.eq(pane.view, "files", "a click on a tab")
	press(h, pane, "tab")
	check.eq(pane.view, "status", "after the last view comes the first")
end

---------------------------------------------------------------------------
-- Control

-- The wire, the command line, and a command that changes the board
do
	local h, pane = fleet()
	press(h, pane, "tab")
	press(h, pane, "tab")
	settle(h, pane)
	check.same(h.rpcs("traffic")[1], { op = "traffic", box = BENCH, limit = 300 }, "the Control view reads the box's wire")
	local wire = node(h, pane, "wire")
	check.eq(wire.p.stick, "end", "the wire stays at its end")
	check.eq(#wire.c, 4, "one line each")
	check.truthy((has(stub.text(wire.c[2]), "sent") and has(stub.text(wire.c[2]), "GPIO READ 5")), "what was sent: " .. stub.text(wire.c[2]))
	check.truthy((has(stub.text(wire.c[4]), "usb") and has(stub.text(wire.c[4]), "I (812) wifi: connected")), "and what the board printed on its serial port")
	check.truthy(has(shown(h, pane), "and what the board prints on COM7"), "the view says which port")

	-- The wire is read again every two seconds while the view shows.
	local reads = #h.rpcs("traffic")
	h.advance(2100)
	view(h, pane)
	check.eq(#h.rpcs("traffic"), reads + 1, "and again after two seconds")
	settle(h, pane)

	-- A read-only command goes out at once.
	press(h, pane, "c", "c")
	check.eq(focus(h, pane), "main.body.box.control.line", "c puts the keys in the command line")
	type_line(h, pane, "GPIO READ 5")
	check.eq(node(h, pane, "line").p.text, "GPIO READ 5", "the line shows what was typed")
	press(h, pane, "enter")
	check.same(h.rpcs("classify")[1], { op = "classify", cmd = "GPIO READ 5" }, "the helper says what kind of command it is")
	reply(h, "classify", { allowed = true, readOnly = true })
	check.same(h.rpcs("command")[1], { op = "command", box = BENCH, cmd = "GPIO READ 5" }, "a read goes out without a question")
	check.eq(node(h, pane, "line").p.text, "", "and the line is empty again")
	reads = #h.rpcs("traffic")
	reply(h, "command", { pin = 5, level = 1 })
	view(h, pane)
	check.eq(#h.rpcs("traffic"), reads + 1, "the wire is read again for the reply")
	settle(h, pane)

	-- One that changes the board is shown first, and sent once.
	type_line(h, pane, "GPIO WRITE 5 1")
	press(h, pane, "enter")
	reply(h, "classify", { allowed = true, readOnly = false })
	check.eq(#h.rpcs("command"), 1, "nothing is sent yet")
	local text = shown(h, pane)
	check.truthy(has(text, "Send this command to Bench?") and has(text, "It changes something on the board."), "the pane asks")
	check.eq(stub.node(node(h, pane, "confirm"), "sent").p.text, "GPIO WRITE 5 1", "showing exactly what will be sent")
	press(h, pane, "enter")
	check.same(h.rpcs("command")[2], { op = "command", box = BENCH, cmd = "GPIO WRITE 5 1" }, "enter sends it")
	press(h, pane, "enter")
	check.eq(#h.rpcs("command"), 2, "once")
	reply(h, "command", { ok = true })

	-- Up brings back what was sent.
	press(h, pane, "up")
	check.eq(pane.command.text, "GPIO WRITE 5 1", "up: the last command")
	press(h, pane, "up")
	check.eq(pane.command.text, "GPIO READ 5", "up again: the one before")
	press(h, pane, "down")
	press(h, pane, "down")
	check.eq(pane.command.text, "", "down past the newest: an empty line")

	-- A line the firmware does not have is refused in the helper's words; escape cancels a question.
	type_line(h, pane, "REBOOT")
	press(h, pane, "enter")
	reply(h, "classify", { allowed = false, readOnly = false })
	check.truthy(has(shown(h, pane), 'The board does not accept "REBOOT".'), "a refused line says so")
	check.eq(#h.rpcs("command"), 2, "and is not sent")
end

-- The toolbar and its menu; pause; the filter
do
	local h, pane = fleet()
	press(h, pane, "tab")
	press(h, pane, "tab")
	settle(h, pane)
	press(h, pane, "p", "p")
	check.truthy(has(h.rpcs("command")[1].cmd, "PING "), "p pings the board")
	reply(h, "command", { pong = "1" })

	-- Space freezes the wire as it is; the lines that arrive meanwhile are counted.
	press(h, pane, "space", " ")
	check.eq(node(h, pane, "pause").p.on, true, "space pauses")
	local grown = fixture.wire()
	table.insert(grown.lines, { at = fixture.iso(-5), kind = "event", text = "heartbeat rssi=-60" })
	h.advance(2100)
	settle(h, pane, { traffic = grown })
	check.eq(#node(h, pane, "wire").c, 5, "the wire keeps its four lines, and a note under them")
	check.truthy(has(shown(h, pane), "Paused · 1 new line waits"), "the note counts what waits")
	press(h, pane, "space", " ")
	check.truthy(has(shown(h, pane), "heartbeat rssi=-60"), "space again shows it")

	-- / filters the wire.
	press(h, pane, "/", "/")
	check.eq(focus(h, pane), "main.body.box.control.bar.tools.find", "/ puts the keys in the wire's filter")
	type_line(h, pane, "gpio")
	check.eq(#node(h, pane, "wire").c, 1, "only the lines that hold it")
	press(h, pane, "escape")
	check.eq(#node(h, pane, "wire").c, 5, "escape clears it")

	-- w opens the menu; the keys move through its rows.
	press(h, pane, "w", "w")
	check.eq(node(h, pane, "actions").p.open, true, "w opens Wi-Fi and more")
	check.eq(pane.menu.active, "do=wifi-list", "on its first row")
	press(h, pane, "enter")
	check.same(h.rpcs("request")[1], { op = "request", box = BENCH, message = { type = "wifi", op = "list" } }, "a read goes out at once")
	reply(h, "request", { networks = {} })
	press(h, pane, "w", "w")
	for _ = 1, 3 do
		press(h, pane, "down")
	end
	check.eq(pane.menu.active, "do=wifi-add", "down moves to the next row that can be chosen")
	press(h, pane, "enter")
	check.eq(#pane.form.fields, 2, "adding a network asks for its name and password")
	type_line(h, pane, "workshop")
	press(h, pane, "tab")
	check.eq(focus(h, pane), "layer.form.pass.in", "tab moves to the password")
	type_line(h, pane, "hunter2")
	check.eq(stub.node(node(h, pane, "pass"), "in").p.secret, true, "which is drawn as dots")
	press(h, pane, "enter")
	check.same(pane.confirm.lines, { 'wifi add "workshop" with the password as typed' }, "the question names the network, never the password")
	press(h, pane, "enter")
	check.same(h.rpcs("request")[2].message, { type = "wifi", op = "add", ssid = "workshop", pass = "hunter2" }, "enter sends both to the helper")
	reply(h, "request", { ok = true })

	-- Restart needs a serial port; the menu's row says so.
	local restart = nil
	for _, item in node(h, pane, "actions").p.items do
		if type(item) == "table" and item.id == "do=restart" then
			restart = item
		end
	end
	check.truthy(has((restart :: any).disabled, "Link its serial port first"), "restart is off without a serial port, with the reason")
end

-- Text for the display: a form, then the rows exactly as they will be sent
do
	local h, pane = fleet()
	press(h, pane, "tab")
	press(h, pane, "tab")
	settle(h, pane)
	press(h, pane, "d", "d")
	check.eq(pane.form.title, "Text for the display of Bench", "d asks for the text")
	check.eq(node(h, pane, "form").p.modal, true, "in a sheet over the pane")
	type_line(h, pane, "Call the office | Işık açık")
	press(h, pane, "enter")
	check.same(pane.confirm.lines, { 'row 2: "Call the office"', 'row 3: "Isik acik"' }, "the rows as the OLED will show them")
	press(h, pane, "enter")
	check.same(h.rpcs("request")[1].message, { type = "display", lines = { "Call the office", "Isik acik" }, start = 2, clear = true }, "the typed request")
	reply(h, "request", { ok = true })
	check.truthy(has(shown(h, pane), "Bench shows the text."), "and the pane says it is done")
end

-- An offline box: its wire still reads, nothing that needs the board leaves the pane
do
	local h, pane = fleet()
	press(h, pane, "down")
	press(h, pane, "down")
	press(h, pane, "tab")
	press(h, pane, "tab")
	settle(h, pane)
	check.eq(pane.selected, ROOF, "Roof is offline")
	check.eq(#node(h, pane, "wire").c, 4, "its wire still shows what was there")
	check.truthy(has(node(h, pane, "line").p.placeholder, "Roof is offline since"), "the command line says why it takes nothing")
	check.eq(node(h, pane, "line").p.readonly, true, "and takes nothing")
	check.truthy(has(stub.node(node(h, pane, "often"), "status").p.disabled, "this needs the board"), "the buttons are off, with the reason")
	local calls = #h.rpcs()
	press(h, pane, "p", "p")
	check.truthy(has(shown(h, pane), "Roof is offline since"), "a key says the same")
	check.eq(#h.rpcs(), calls, "and no call leaves the pane")
end

---------------------------------------------------------------------------
-- The box's own commands

-- More: rename, other names, board type, serial port, copy id, remove
do
	local h, pane = fleet()
	press(h, pane, "m", "m")
	check.eq(node(h, pane, "more").p.open, true, "m opens More")
	press(h, pane, "enter")
	check.eq(pane.form.fields[1].line.text, "Bench", "Rename starts from the name it has")
	type_line(h, pane, " 2")
	press(h, pane, "enter")
	check.same(h.rpcs("rename")[1], { op = "rename", box = BENCH, label = "Bench 2" }, "enter renames")
	reply(h, "rename", {})

	click(h, pane, "do=aliases")
	type_line(h, pane, "desk, lab ,")
	press(h, pane, "enter")
	check.same(h.rpcs("rename")[2].aliases, { "desk", "lab" }, "other names, trimmed")
	reply(h, "rename", {})

	click(h, pane, "do=board")
	check.eq(pane.pick.items[pane.pick.at].id, "lg", "the board it has is marked")
	press(h, pane, "down")
	press(h, pane, "enter")
	check.same(h.rpcs("rename")[3], { op = "rename", box = BENCH, board = "mhi" }, "another board")
	reply(h, "rename", {})

	click(h, pane, "do=link")
	reply(h, "ports", { ports = { { port = "COM7", description = "USB serial", esp = true, open = false }, { port = "COM3", esp = false, open = false } } })
	check.truthy((has(shown(h, pane), "COM7") and has(shown(h, pane), "USB serial · an ESP board")), "the serial ports of this computer")
	press(h, pane, "enter")
	check.same(h.rpcs("link")[1], { op = "link", box = BENCH, port = "COM7" }, "the chosen one is linked")
	reply(h, "link", { port = "COM7" })

	click(h, pane, "do=copy-id")
	check.eq(h.copied[#h.copied], BENCH, "copy id")

	press(h, pane, "delete")
	check.eq(pane.confirm.danger, true, "removing asks, as a destructive thing")
	check.truthy(has(shown(h, pane), "Its key is deleted from the credential store"), "and says what is lost")
	press(h, pane, "enter")
	check.same(h.rpcs("remove")[1], { op = "remove", box = BENCH }, "enter removes it")
end

-- A new box: its key is shown once and stays until it is copied or closed on purpose
do
	local h, pane = fleet()
	press(h, pane, "a", "a")
	check.eq(node(h, pane, "add").p.open, true, "a opens Add box")
	press(h, pane, "down")
	press(h, pane, "enter")
	check.eq(pane.form.title, "New box", "the second row makes a new box")
	type_line(h, pane, "Shed")
	press(h, pane, "enter")
	check.same(h.rpcs("generate")[1], { op = "generate", label = "Shed" }, "the helper makes its id and key")
	reply(h, "generate", { id = "fa-0000dddd", key = string.rep("ab", 32) })
	check.truthy(has(shown(h, pane), "The key of Shed") and has(shown(h, pane), string.rep("ab", 32)), "the key is on screen")
	check.eq(press(h, pane, "escape"), false, "escape does not lose it")
	check.truthy(pane.secret ~= nil, "it stays")
	press(h, pane, "enter")
	check.eq(h.copied[#h.copied], string.rep("ab", 32), "enter copies it")
	check.eq(pane.secret, nil, "and then it is gone for good")

	-- A box that has its key: a key that is not one never leaves the pane.
	click(h, pane, "do=add-known")
	type_line(h, pane, "Attic")
	press(h, pane, "tab")
	type_line(h, pane, "fa-12345678")
	press(h, pane, "tab")
	type_line(h, pane, "not a key")
	press(h, pane, "enter")
	check.truthy(has(shown(h, pane), "A key is 64 hexadecimal characters."), "a wrong key is refused")
	check.eq(#h.rpcs("add"), 0, "before anything is sent")
end

---------------------------------------------------------------------------
-- Chat

-- Sending starts the box's agent through a window, in the box's home, with the briefing
do
	local h, pane = fleet()
	press(h, pane, "tab")
	local text = shown(h, pane)
	check.truthy(has(text, "Bench has no agent yet") and has(text, "Not started"), "no agent yet: the view says what one is")
	check.truthy(has(text, "What is this box doing right now?"), "and offers a few things to start from")
	check.truthy((has(text, "works in") and has(text, "C:\\boxes\\Bench")), "and where it will work")

	-- No window has reported: there is nobody to start it.
	type_line(h, pane, "Hello")
	press(h, pane, "enter")
	check.truthy(has(shown(h, pane), "No Tern window answers"), "without a window the pane says so")
	check.eq(Model_draft_text(pane, BENCH), "Hello", "and keeps the text")

	local answer = window(h)
	check.eq(answer.chatting, true, "a window learns that a Chat view shows")
	check.eq(answer.homes, "C:\\boxes", "and where the homes are")
	press(h, pane, "enter")
	check.truthy(has(shown(h, pane), "Handing your message to its pane…"), "now the message is on its way")
	answer = window(h)
	local job = answer.jobs[1]
	check.eq(job.kind, "start", "the window is asked to start an agent")
	check.eq(job.cwd, "C:\\boxes\\Bench", "in the box's home folder")
	check.eq(job.name, "Bench", "in a tab named after the box")
	check.truthy(has(job.prompt, "You are the agent of the ESP box Bench") and has(job.prompt, "--- The owner writes ---\nHello"), "with the briefing and the owner's words")
	check.eq(job.command, nil, "as the agent Tern's settings name")
	check.eq(#window(h).jobs, 0, "a job is handed out once")

	-- The window says it started: the draft is gone, the pane is remembered.
	window(h, { results = { { id = job.id, pane = 41 } }, agents = { { pane = 41, state = "working", cwd = "C:\\boxes\\Bench", command = "omp", session = "C:\\sessions\\bench.jsonl" } } })
	check.eq(Model_draft_text(pane, BENCH), "", "the draft is cleared once the message went")
	text = shown(h, pane)
	check.truthy(has(text, "Bench's agent started in the Boxes session with your message."), "the pane says what happened")
	check.truthy(has(text, "Working") and has(text, "Stop") and has(text, "Open its pane"), "the agent works: Stop and Open its pane")
	check.same(h.kv.agents[BENCH], { pane = 41, session = "C:\\sessions\\bench.jsonl", command = "omp" }, "the box's agent is remembered")
	check.same(window(h, { agents = { { pane = 41, state = "working", cwd = "C:\\boxes\\Bench", command = "omp" } } }).watch, { 41 }, "its conversation is asked for while the view shows")
	check.truthy(has(shown(h, pane), "Reading its conversation…"), "until a window read it the view says it is being read")
	window(h, { agents = { { pane = 41, state = "working", cwd = "C:\\boxes\\Bench", command = "omp" } }, transcripts = { ["41"] = false } })
	check.truthy(has(shown(h, pane), "Nothing was said in this conversation yet."), "a conversation with nothing to read says so")

	-- The conversation as the window reports it.
	window(h, {
		agents = { { pane = 41, state = "idle", cwd = "C:\\boxes\\Bench", command = "omp" } },
		transcripts = { ["41"] = {
			{ role = "user", text = job.prompt, tools = {} },
			{ role = "assistant", text = "It is **idle**.", tools = { "device_status Bench" } },
		} },
	})
	local log = node(h, pane, "log")
	check.eq(#log.c, 2, "two messages")
	check.eq(log.c[1].p.side, "end", "the owner's at the end side")
	check.eq(stub.node(log.c[1], "text").p.text, "Hello", "without the briefing in front")
	check.eq(log.c[1].p.status, "sent with the briefing", "which is said in a word")
	check.truthy(has(stub.text(log.c[2]), "device_status Bench") and has(stub.text(log.c[2]), "It is **idle**."), "the agent's, its tool calls a line each")
	check.truthy(has(shown(h, pane), "Idle"), "its state")

	-- A second message goes into the running agent; a busy pane keeps the text.
	type_line(h, pane, "And now?")
	press(h, pane, "enter")
	local ask = window(h, { agents = { { pane = 41, state = "idle", cwd = "C:\\boxes\\Bench" } } }).jobs[1]
	check.same({ ask.kind, ask.pane, ask.text }, { "ask", 41, "And now?" }, "handed to its pane")
	window(h, { results = { { id = ask.id, status = "busy" } }, agents = { { pane = 41, state = "idle", cwd = "C:\\boxes\\Bench" } } })
	check.truthy(has(shown(h, pane), "Not sent: its pane still holds a message"), "busy is said honestly")
	check.eq(Model_draft_text(pane, BENCH), "And now?", "and the text is kept")
	press(h, pane, "enter")
	ask = window(h, { agents = { { pane = 41, state = "idle", cwd = "C:\\boxes\\Bench" } } }).jobs[1]
	window(h, { results = { { id = ask.id, status = "accepted" } }, agents = { { pane = 41, state = "working", cwd = "C:\\boxes\\Bench" } } })
	check.truthy(has(shown(h, pane), "Sent."), "accepted")

	-- Stop and Open its pane are the window's to do.
	press(h, pane, "escape")
	press(h, pane, "x", "x")
	press(h, pane, "g", "g")
	local jobs = window(h, { agents = { { pane = 41, state = "working", cwd = "C:\\boxes\\Bench" } } }).jobs
	check.same({ jobs[1].kind, jobs[1].pane, jobs[2].kind, jobs[2].pane }, { "interrupt", 41, "focus", 41 }, "x stops its turn, g shows its pane")

	-- It waits for the owner: the tab and the view say so.
	window(h, { agents = { { pane = 41, state = "waiting_input", cwd = "C:\\boxes\\Bench" } } })
	check.eq(node(h, pane, "nav").p.items[2].badge, "asks you", "the Chat tab says it asks")
	check.truthy(has(shown(h, pane), "It waits for your answer"), "and the view")
end

-- An agent that ended: its omp conversation is taken up again; a message nobody took is said
do
	local h, pane = fleet()
	h.kv.agents = nil
	h.files["C:\\sessions\\bench.jsonl"] = "{}"
	press(h, pane, "tab")
	-- An agent in the box's home is the box's, also when this pane never started it.
	window(h, { agents = { { pane = 9, state = "exited", cwd = "c:/boxes/bench", command = "omp --model big", session = "C:\\sessions\\bench.jsonl" } } })
	check.truthy(has(shown(h, pane), "Ended"), "the agent that worked in the home is found, ended")
	type_line(h, pane, "Go on")
	press(h, pane, "enter")
	local job = window(h, { agents = { { pane = 9, state = "exited", cwd = "c:/boxes/bench" } } }).jobs[1]
	check.eq(job.kind, "start", "a new one is started")
	check.eq(job.command, "omp --model big --resume C:/sessions/bench.jsonl", "resuming omp's conversation")
	check.eq(job.prompt, "Go on", "which has the briefing already")

	-- The window never says what it did.
	h.advance(25000)
	check.truthy(has(shown(h, pane), "Not sent: no Tern window took the message."), "a lost message is said")

	-- Suggestions fill the composer.
	press(h, pane, "down")
	h.blocks.panel.event(pane, { ev = "activate", id = "main.body.box.chat.ideas", item = "2" }, h.cx)
	check.eq(Model_draft_text(pane, KITCHEN), "Work out the bus protocol and keep a protocol card", "a suggestion becomes the draft, to send or change")
end

---------------------------------------------------------------------------
-- The home: Protocols, Work, Files

do
	local h, pane = fleet()
	h.blocks.panel.event(pane, { ev = "select", id = "main.body.box.nav", item = "protocols" }, h.cx)
	settle(h, pane)
	local list = node(h, pane, "cards")
	check.eq(#list.c, 2, "the protocol cards of the home")
	check.truthy((has(stub.text(list.c[1]), "Wired remote bus") and has(stub.text(list.c[1]), "bus · 2 of 4 commands verified · 2 fields") and has(stub.text(list.c[1]), "partial")), "name, how much is known, confidence: " .. stub.text(list.c[1]))
	check.eq(list.p.selected, "main.body.box.protocols.cards.c0ffee01", "the newest is shown")
	check.same(h.rpcs("card")[1], { op = "card", box = BENCH, id = "c0ffee01" }, "and read")
	check.eq(stub.node(node(h, pane, "report"), "text").p.text, "# Wired remote bus\n\nProtocol card of Bench.\n", "as its report")
	press(h, pane, "j", "j")
	settle(h, pane)
	check.eq(h.rpcs("card")[2].id, "c0ffee02", "j picks the next card and reads it")
	press(h, pane, "o", "o")
	check.eq(h.opened[#h.opened], "C:\\boxes\\Bench\\protocols\\c0ffee02.md", "o opens its report in Tern")

	-- No cards: what one is and how one comes to be.
	local bare = fixture.home("Bench")
	bare.cards = {}
	press(h, pane, "r", "r")
	settle(h, pane, { home = bare })
	local text = shown(h, pane)
	check.truthy(has(text, "No protocol cards yet") and has(text, "An agent writes one with the protocol_card tool"), "the empty state explains")
	press(h, pane, "enter")
	check.eq(pane.view, "chat", "Ask its agent goes to the chat")
	check.eq(Model_draft_text(pane, BENCH), "Work out the bus protocol and keep a protocol card", "with the request written")
end

do
	local h, pane = fleet()
	h.blocks.panel.event(pane, { ev = "select", id = "main.body.box.nav", item = "work" }, h.cx)
	settle(h, pane)
	local today = os.date("%Y-%m-%d", fixture.NOW)
	check.same(h.rpcs("journal")[1], { op = "journal", box = BENCH, day = today }, "the Work view reads the newest day of the journal")
	local text = shown(h, pane)
	check.truthy((has(text, "Message") and has(text, "09:12:40")) and has(text, "Why did the bus go quiet?"), "an entry: what started it and what was asked: " .. text)
	check.truthy(has(text, "device_command") and has(text, "failed: Bench did not answer within 8 s (offline?)."), "its steps, a failed one said")
	check.truthy((has(text, "from Roof") and has(text, "I see the same frames here.")), "a message from another agent")
	check.truthy(has(text, "The outdoor unit is off: no frame since 08:40."), "and its answer")
	check.eq(node(h, pane, "day").p.value, today, "a narrow pane picks the day in a select")
	press(h, pane, "j", "j")
	settle(h, pane)
	check.eq(h.rpcs("journal")[2].day, "2027-01-12", "j goes a day back")
	press(h, pane, "o", "o")
	check.eq(h.opened[#h.opened], "C:\\boxes\\Bench\\journal\\2027-01-12.md", "o opens the day's file")

	press(h, pane, "right")
	settle(h, pane)
	check.same(h.rpcs("document")[1], { op = "document", box = BENCH, name = "NOTES.md" }, "right: the notebook")
	check.truthy(has(shown(h, pane), "Pin 5 is the bus enable."), "as a document")
	press(h, pane, "right")
	settle(h, pane, { document = { name = "MEMORY.md", file = "C:\\boxes\\Bench\\MEMORY.md", text = "", truncated = false } })
	check.truthy(has(shown(h, pane), "MEMORY.md is empty"), "an empty memory says what it is for")
	h.blocks.panel.event(pane, { ev = "select", id = "main.body.box.work.bar.which", item = "journal" }, h.cx)
	check.eq(pane.work, "journal", "a click on a segment")
end

do
	local h, pane = fleet()
	h.files["C:\\boxes\\Bench\\camera\\unit-on.png"] = "PNG"
	h.blocks.panel.event(pane, { ev = "select", id = "main.body.box.nav", item = "files" }, h.cx)
	settle(h, pane)
	local tree = node(h, pane, "tree")
	check.eq(#tree.p.nodes, 3, "the home's files as a tree")
	check.eq(tree.p.nodes[3].label[1].href, "file:///C:/boxes/Bench/NOTES.md", "a file's name opens it")
	check.truthy(has(stub.text(tree.p.nodes[2].children), "… 12 more"), "a long folder says what it leaves out")
	check.eq(node(h, pane, "shots").c[1].p.blob, "blob:3", "the photos of its camera folder as pictures")

	press(h, pane, "j", "j")
	check.eq(pane.file[BENCH], "camera", "j moves through the files")
	press(h, pane, "enter")
	check.eq(node(h, pane, "tree").p.nodes[1].open, true, "enter opens a folder")
	press(h, pane, "j", "j")
	press(h, pane, "enter")
	check.eq(h.opened[#h.opened], "C:\\boxes\\Bench\\camera\\unit-on.png", "and a file in Tern")
	h.blocks.panel.event(pane, { ev = "toggle", id = "main.body.box.files.body.contents.tree", key = "camera", collapsed = true }, h.cx)
	check.eq(node(h, pane, "tree").p.nodes[1].open, false, "a click on a chevron is remembered")

	press(h, pane, "y", "y")
	check.eq(h.copied[#h.copied], "C:\\boxes\\Bench", "y copies the path")
	press(h, pane, "o", "o")
	check.same(h.procs[#h.procs].argv, { "explorer.exe", "C:\\boxes\\Bench" }, "o opens the folder in the file manager")
	window(h)
	press(h, pane, "t", "t")
	local job = window(h).jobs[1]
	check.same({ job.kind, job.cwd }, { "terminal", "C:\\boxes\\Bench" }, "t asks a window for a terminal there")
end

---------------------------------------------------------------------------
-- What survives, and what the window half asks

do
	local h, pane = fleet()
	press(h, pane, "down")
	press(h, pane, "tab")
	press(h, pane, "tab")
	check.same(h.blocks.panel.save(pane), { selected = KITCHEN, view = "control", work = "journal" }, "a pane saves its box and its view")
	local h2, again = fleet({ selected = ROOF, view = "work", work = "notes" })
	check.same({ again.selected, again.view, again.work }, { ROOF, "work", "notes" }, "and comes back to them")
	check.truthy(h2 ~= nil, "in a host half of its own")
	local _, gone = fleet({ selected = "fa-gone", view = "nowhere" })
	check.same({ gone.selected, gone.view }, { BENCH, "status" }, "a box or a view that is no more falls back to the first")
end

do
	local h, pane = fleet()
	local summary = h.handlers.message({ data = { op = "summary" } }, nil)
	check.eq(summary.text, "Boxes 2/3 · 1 fault", "the summary the status segment shows")
	check.eq(summary.homes, "C:\\boxes", "with the folders the settings command starts from")

	local replied: any = nil
	h.handlers.message({ data = { op = "rpc", name = "list" }, reply = function(_self: any, value: any)
		replied = value
	end }, nil)
	reply(h, "list", { 1, 2 })
	check.same(replied, { ok = true, data = { 1, 2 } }, "a helper call for the window half")

	check.eq(h.handlers.message({ data = { op = "select", pane = 1, box = "roof" } }, nil).ok, true, "open(box) selects the box in the pane")
	check.eq(pane.selected, ROOF, "by its name")
	check.eq(h.handlers.message({ data = { op = "select", pane = 99 } }, nil).ok, false, "a pane that is not a Boxes pane is refused")
	check.eq(h.handlers.message({ data = { op = "dance" } }, nil).ok, false, "an unknown operation is refused")
end
