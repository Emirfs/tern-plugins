--!strict
-- The `panel` block end to end: host.luau under a stub runtime, with a fake helper behind it.
local check = require("./check")
local fixture = require("./fixture")
local stub = require("./stub")
local Bot = require("../lib/bot")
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

local function decode_text(text: string): any
	return stub.decode(text)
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

-- The Bots plugin's data folder, as the stub's files: the folder `bots` beside this plugin's data.
local BOTS = "C:\\data\\bots"

local function bot(over: { [string]: any }?): any
	local entry: { [string]: any } = {
		handle = "bench",
		name = "Bench",
		role = "Looks after the box Bench",
		enabled = true,
		paused = false,
		state = "idle",
		waiting = 0,
		-- The box's home, C:\boxes\Bench, written another way.
		folder = "c:/BOXES/bench/",
	}
	for k, v in over or {} do
		entry[k] = v
	end
	return entry
end

-- Writes the directory and lets the pane's next draw read it.
local function crew(h: stub.Host, bots: { any })
	h.files[BOTS .. "\\bots.json"] = stub.encode({ v = 1, bots = bots })
	h.advance(1100)
end

local function jsonl(entries: { any }): string
	local lines = {}
	for _, entry in entries do
		table.insert(lines, stub.encode(entry))
	end
	return table.concat(lines, "\n") .. "\n"
end

-- The files Boxes wrote into a folder of the Bots plugin's data, by their name without `.json`.
local function written(h: stub.Host, folder: string): { [string]: string }
	local out: { [string]: string } = {}
	local prefix = BOTS .. "\\" .. folder .. "\\"
	for path, text in h.files do
		if string.sub(path, 1, #prefix) == prefix then
			out[string.sub(path, #prefix + 1, -6)] = text
		end
	end
	return out
end

local function only(files: { [string]: string }): (string, string)
	local id, text = next(files)
	check.truthy(id ~= nil and next(files, id) == nil, "exactly one file was written")
	return id :: string, text :: string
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
	crew(h, { bot() })
	press(h, pane, "tab")
	check.eq(pane.view, "chat", "tab")
	check.eq(focus(h, pane), "main.body.box.draft", "the chat's composer takes the keys as its view opens")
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
-- Chat: the box's bot

-- Without the Bots plugin the view says what is missing; everything else works
do
	local h, pane = fleet()
	press(h, pane, "tab")
	local text = shown(h, pane)
	check.truthy(has(text, "Chat is the box's bot") and has(text, "The Bots plugin is not installed here"), "no directory: the view says what a bot is and what is missing")
	check.truthy(has(text, "tern plugin install github.com/Emirfs/tern-plugins/bots"), "and how to get it")
	check.eq(node(h, pane, "draft"), nil, "there is nobody to write to")
	check.eq(focus(h, pane), nil, "so no field takes the keys")
	check.eq(press(h, pane, "enter"), false, "and enter does nothing")
	press(h, pane, "y", "y")
	check.eq(h.copied[#h.copied], "tern plugin install github.com/Emirfs/tern-plugins/bots", "y copies the install line")
	check.eq(next(written(h, "wake")), nil, "nothing is written into a folder that is not there")
	check.eq(next(written(h, "requests")), nil, "nor asked of a plugin that is not there")
	press(h, pane, "tab")
	check.eq(pane.view, "control", "the other views are a tab away")
end

-- Bots is there but no bot works in this home: Give it a bot asks Bots to make one
do
	local h, pane = fleet()
	crew(h, { bot({ handle = "planner", name = "Planner", folder = "C:\\work\\plan" }), bot({ handle = "bench2", folder = "C:\\boxes\\Bench2" }) })
	press(h, pane, "tab")
	local text = shown(h, pane)
	check.truthy(has(text, "No bot looks after Bench yet"), "a bot elsewhere, or in a folder that only starts the same, is not this box's")
	check.truthy(has(text, "becomes this box's bot when you pick it here, or when its folder is set to this home in Bots > Setup"), "an existing bot can be given the box")
	check.eq(node(h, pane, "give").p.variant, "primary", "Give it a bot is the one thing to do")
	check.eq(node(h, pane, "draft"), nil, "there is no composer yet")

	press(h, pane, "enter")
	local id, request = only(written(h, "requests"))
	check.truthy(string.match(id, "^boxes%-[%x%-]+$") ~= nil, "the request has a name Bots takes: " .. id)
	check.eq(request, Bot.create_text({ id = BENCH, label = "Bench", aliases = {}, board = "lg" }, "C:\\boxes\\Bench", nil), "the request, byte for byte")
	check.truthy(has(shown(h, pane), "Asking the Bots plugin to make it…"), "the view says it waits")
	press(h, pane, "enter")
	only(written(h, "requests"))

	-- Bots says no: its words are shown in place, and the request can be made again.
	h.files[BOTS .. "\\requests\\" .. id .. ".json"] = nil
	h.files[BOTS .. "\\answers\\" .. id .. ".json"] = stub.encode({ v = 1, request = id, ok = false, error = "Its folder C:\\boxes\\Bench does not exist." })
	h.advance(1100)
	text = shown(h, pane)
	check.truthy(has(text, "Its folder C:\\boxes\\Bench does not exist."), "the answer's error as it is")
	check.truthy(has(text, "Give it a bot"), "and the button again")
	check.eq(next(written(h, "answers")), nil, "the answer is taken away once read")

	-- Bots says yes: the directory has the bot, and the view is its chat.
	press(h, pane, "enter")
	id = only(written(h, "requests"))
	h.files[BOTS .. "\\requests\\" .. id .. ".json"] = nil
	h.files[BOTS .. "\\answers\\" .. id .. ".json"] = stub.encode({ v = 1, request = id, ok = true, handle = "bench" })
	crew(h, { bot() })
	text = shown(h, pane)
	check.truthy(has(text, "Bench") and has(text, "@bench") and has(text, "Looks after the box Bench"), "the box has its bot: name, handle, role")
	check.truthy(node(h, pane, "draft") ~= nil, "and a composer")

	-- Bots never answers: said after 20 seconds, and the request is taken back.
	press(h, pane, "escape")
	press(h, pane, "down")
	press(h, pane, "enter")
	id = only(written(h, "requests"))
	check.truthy(has(decode_text(written(h, "requests")[id]).cwd, "C:\\boxes\\Kitchen"), "another box, its own home")
	h.advance(21000)
	check.truthy(has(shown(h, pane), "The Bots plugin did not answer within 20 seconds, so no bot was made."), "no answer is said")
	check.eq(next(written(h, "requests")), nil, "and the request does not wait for ever")
end

-- A bot that needs fixing is still the home's bot: never a second one
do
	local h, pane = fleet()
	crew(h, { { handle = "bench", name = "bench", state = "off", problem = "bot.json has no job.", folder = "C:\\boxes\\Bench" } })
	press(h, pane, "tab")
	local text = shown(h, pane)
	check.truthy(has(text, "Needs fixing: bot.json has no job."), "what is wrong with it")
	check.eq(has(text, "Give it a bot"), false, "no second bot is offered for the home")
	check.eq(node(h, pane, "nav").p.items[2].badge, "needs fixing", "the Chat tab says so")
	press(h, pane, "escape")
	press(h, pane, "b", "b")
	check.eq(h.opened[#h.opened], "tern-bots:bot/bench", "Open in Bots is where it is fixed")
end

-- The conversation, the bot's state and what is done about it
do
	local h, pane = fleet()
	local chat = {
		{ at = fixture.NOW - 3600, kind = "owner", text = "Why did it drop off Wi-Fi?" },
		{ at = fixture.NOW - 3500, kind = "bot", via = "tell", text = "The access point **restarted**." },
		{ at = fixture.NOW - 3400, kind = "ask", id = "q0", text = "Send the swing command?", choices = { "Yes", "No" } },
		{ at = fixture.NOW - 3300, kind = "answer", ask = "q0", text = "No" },
		{ at = fixture.NOW - 1800, kind = "wake", trigger = "schedule", text = "Check the box" },
		{ at = fixture.NOW - 1700, kind = "wake", trigger = "message", from = "@planner", text = "Is the bench free?" },
		{ at = fixture.NOW - 1600, kind = "routine", op = "paused", by = "owner", text = "Every morning at 08:00" },
	}
	h.files[BOTS .. "\\bots\\bench\\chat.jsonl"] = jsonl(chat)
	crew(h, { bot({ handle = "planner", folder = "C:\\work" }), bot() })
	press(h, pane, "tab")
	check.eq(focus(h, pane), "main.body.box.draft", "the composer has the keys")
	local text = shown(h, pane)
	check.truthy(has(text, "Bench") and has(text, "@bench") and has(text, "Looks after the box Bench") and has(text, "Idle"), "the head: name, handle, role, state")
	local function said(i: number): any
		return node(h, pane, "m" .. i)
	end
	check.eq(node(h, pane, "log").c[1].k, "rule", "a day of the conversation starts with its rule")
	check.truthy(said(1).p.side == "end" and has(stub.text(said(1)), "Why did it drop off Wi-Fi?"), "what you wrote, on your side")
	check.same({ said(2).p.side, said(2).p.author, stub.node(said(2), "text").p.text }, { "start", "Bench", "The access point **restarted**." }, "what the bot said, as Markdown")
	check.truthy(has(said(3).p.status, "asked you"), "a question it asked before")
	check.truthy(has(said(4).p.status, "your answer") and said(4).p.side == "end", "and your answer to it")
	check.truthy(has(stub.text(said(5)), "A routine woke it: Check the box"), "a routine's wake that nothing followed is a marker")
	check.same({ said(6).p.side, said(6).p.author, stub.node(said(6), "text").p.text }, { "start", "@planner", "Is the bench free?" }, "another agent's message is one of that agent's")
	check.truthy(has(stub.text(said(7)), "Routine paused by you: Every morning at 08:00"), "and what became of a routine")
	check.eq(node(h, pane, "stop"), nil, "an idle bot has nothing to stop")
	check.eq(node(h, pane, "pane"), nil, "and without a pane none to open")

	-- What the bot says next shows without the directory changing.
	table.insert(chat, { at = fixture.NOW, kind = "bot", via = "turn", text = "Nothing changed since yesterday." })
	h.files[BOTS .. "\\bots\\bench\\chat.jsonl"] = jsonl(chat)
	h.advance(2100)
	check.truthy(has(shown(h, pane), "Nothing changed since yesterday."), "the conversation is read again while it shows")

	-- What a routine's wake brought: one message, that says in its head what woke the bot.
	table.insert(chat, { at = fixture.NOW + 1, kind = "wake", trigger = "check", text = "When `bun news` reports something (looked at every minute): Acts on what it printed." })
	table.insert(chat, { at = fixture.NOW + 2, kind = "bot", via = "turn", text = "It is back." })
	h.files[BOTS .. "\\bots\\bench\\chat.jsonl"] = jsonl(chat)
	h.advance(2100)
	check.truthy(has(said(10).p.time, "its check found something"), "the message says that a check brought it")
	check.eq(node(h, pane, "m9"), nil, "and the wake has no line of its own")
	check.eq(has(shown(h, pane), "bun news"), false, "nor its command line")

	-- Working, in a pane: Stop and Open its pane are the Bots plugin's links.
	crew(h, { bot({ state = "working", working_since = fixture.iso(120), pane = 41 }) })
	text = shown(h, pane)
	check.truthy(has(text, "Working since ") and has(text, "Stop") and has(text, "Open its pane"), "working, since when, with Stop and Open its pane")
	check.eq(node(h, pane, "nav").p.items[2].badge, "working", "the Chat tab says it works")
	press(h, pane, "escape")
	press(h, pane, "x", "x")
	check.eq(h.opened[#h.opened], "tern-bots:stop/41", "x ends its turn through Bots")
	press(h, pane, "g", "g")
	check.eq(h.opened[#h.opened], "tern-bots:pane/41", "g shows its pane")
	press(h, pane, "b", "b")
	check.eq(h.opened[#h.opened], "tern-bots:bot/bench", "b opens it in Bots")

	-- Paused: the message will wait, and the view says so.
	crew(h, { bot({ state = "paused", paused = true }) })
	check.truthy(has(shown(h, pane), "It is paused: a message waits until it is resumed in Bots."), "a paused bot")
	check.eq(node(h, pane, "stop"), nil, "has nothing to stop")
end

-- Writing to the bot: a wake file; taken when it is gone, not taken when it stays
do
	local h, pane = fleet()
	h.files[BOTS .. "\\bots\\bench\\chat.jsonl"] = ""
	crew(h, { bot() })
	press(h, pane, "tab")
	local text = shown(h, pane)
	check.truthy(has(text, "Nothing was said yet") and has(text, "Work out the bus protocol and keep a protocol card"), "an empty conversation offers a few things to start from")
	h.blocks.panel.event(pane, { ev = "activate", id = "main.body.box.chat.log.ideas", item = "1" }, h.cx)
	check.eq(Model_draft_text(pane, BENCH), "What is this box doing right now?", "a suggestion becomes the draft, to send or change")
	type_line(h, pane, " Now")
	press(h, pane, "enter")
	local id, wake = only(written(h, "wake"))
	check.eq(wake, Bot.wake_text(id, "bench", "What is this box doing right now? Now", nil), "the wake file, byte for byte: the owner's words for the bot")
	check.eq(Model_draft_text(pane, BENCH), "", "the composer is empty again")
	local log = node(h, pane, "log")
	check.same({ #log.c, log.c[1].p.side, log.c[1].p.status }, { 1, "end", "sending…" }, "the message shows as being sent")

	-- Bots took it: the file is gone and the conversation has it.
	h.files[BOTS .. "\\wake\\" .. id .. ".json"] = nil
	h.files[BOTS .. "\\bots\\bench\\chat.jsonl"] = jsonl({ { at = fixture.NOW, kind = "owner", text = "What is this box doing right now? Now" } })
	h.advance(1100)
	log = node(h, pane, "log")
	check.eq(#log.c, 2, "one message under its day, not two")
	check.truthy(log.c[2].p.status ~= "sending…", "and it is no longer being sent")

	-- Nobody takes the next one.
	type_line(h, pane, "Still there?")
	press(h, pane, "enter")
	h.advance(9000)
	check.eq(has(shown(h, pane), "Not taken"), false, "nine seconds is not yet long")
	h.advance(1500)
	text = shown(h, pane)
	check.truthy(has(text, "Not taken: the Bots plugin may be off or not installed."), "after ten the bubble says it was not taken")
	local waiting = written(h, "wake")
	local lost = next(waiting) :: string
	check.truthy(lost ~= nil and lost ~= id, "the file still waits, should Bots come back")
	click(h, pane, "unsend=" .. lost)
	check.eq(next(written(h, "wake")), nil, "Take it back removes the file")
	check.eq(Model_draft_text(pane, BENCH), "Still there?", "and the text is the draft again")
end

-- An open question: answered here by a choice or by writing
do
	local h, pane = fleet()
	local ask = { id = "q7", text = "Pulse its reset line?", choices = { "Pulse it", "Leave it", "Ask me tomorrow" }, at = fixture.iso(600) }
	h.files[BOTS .. "\\bots\\bench\\chat.jsonl"] = jsonl({
		{ at = fixture.NOW - 900, kind = "owner", text = "What is it doing?" },
		{ at = fixture.NOW - 600, kind = "ask", id = "q7", text = ask.text, choices = ask.choices },
	})
	-- A bot that asked is idle; that it waits on you is its `ask`.
	crew(h, { bot({ ask = ask }) })
	check.eq(node(h, pane, "nav").p.items[2].badge, "asks you", "the Chat tab says it asks")
	press(h, pane, "tab")
	local text = shown(h, pane)
	check.truthy(has(text, "Waiting on you") and has(text, "Bench asks you") and has(text, "Pulse its reset line?"), "the question, and the state in words")
	check.eq(#node(h, pane, "log").c, 3, "the open question is asked once, at the end")
	check.eq(#node(h, pane, "choices").p.items, 3, "with its choices")
	check.eq(node(h, pane, "draft").p.placeholder, "Answer Bench…", "the composer answers too")

	-- A digit typed into the composer is text; outside it, it is the choice.
	press(h, pane, "2", "2")
	check.eq(Model_draft_text(pane, BENCH), "2", "in the composer a digit is a digit")
	press(h, pane, "backspace")
	press(h, pane, "escape")
	press(h, pane, "2", "2")
	local id, wake = only(written(h, "wake"))
	check.eq(wake, Bot.wake_text(id, "bench", "Leave it", "q7"), "2 answers with the second choice, naming the question")
	press(h, pane, "1", "1")
	h.blocks.panel.event(pane, { ev = "activate", id = "main.body.box.chat.log.ask.choices", item = "3" }, h.cx)
	only(written(h, "wake"))
	check.truthy(has(shown(h, pane), "Your answer is on its way."), "a question is answered once")

	-- Writing answers it as well.
	local h2, pane2 = fleet()
	crew(h2, { bot({ ask = ask }) })
	press(h2, pane2, "tab")
	type_line(h2, pane2, "Not before Friday")
	press(h2, pane2, "enter")
	local id2, wake2 = only(written(h2, "wake"))
	check.eq(wake2, Bot.wake_text(id2, "bench", "Not before Friday", "q7"), "what is written while a question is open is its answer")
end

-- A bot picked for the box comes first; only without a pick is it the bot that works in the box's home
do
	local h, pane = fleet()
	local recorder = bot({ handle = "recorder", name = "Recorder", role = "Records the bench bus", folder = "D:\\recordings" })
	local kitchen = bot({ handle = "kitchen", name = "Kitchen", folder = "C:\\boxes\\Kitchen" })
	crew(h, { bot(), recorder, kitchen })
	press(h, pane, "tab")
	local text = shown(h, pane)
	check.truthy(has(text, "@bench") and not has(text, "works in"), "without a pick: the bot in the box's home")
	check.eq(has(text, "not in this box's home"), false, "which is the home")
	check.eq(#node(h, pane, "bot").p.items, 1, "its menu offers another bot; there is nothing to let go")

	-- u opens the menu; its first row lists the bots of the directory.
	press(h, pane, "escape")
	press(h, pane, "u", "u")
	check.eq(node(h, pane, "bot").p.open, true, "u opens the bot's menu")
	press(h, pane, "enter")
	check.eq(pane.pick.title, "The bot that looks after Bench", "Use another bot lists the bots")
	check.eq(#pane.pick.items, 3, "all of them")
	check.eq(pane.pick.items[pane.pick.at].id, "bench", "the one it has is marked")
	check.truthy(has(pane.pick.items[2].detail, "@recorder") and has(pane.pick.items[2].detail, "D:\\recordings"), "each with its handle and folder")
	check.eq(pane.pick.items[3].detail, "@kitchen · looks after Kitchen · …/boxes/Kitchen", "a long folder by its last two parts")
	check.truthy(has(pane.pick.items[3].detail, "looks after Kitchen"), "a bot that is another box's is marked, not hidden")
	press(h, pane, "down")
	press(h, pane, "enter")
	check.eq(h.kv.bots[BENCH], "recorder", "the pick is kept in the plugin's store")
	text = shown(h, pane)
	check.truthy(has(text, "@recorder") and has(text, "Records the bench bus"), "the picked bot is the box's bot, over the one in its home")
	check.truthy(has(text, "works in") and has(text, ", not in this box's home"), "and the head says that it works elsewhere")
	check.eq(#node(h, pane, "bot").p.items, 2, "a picked bot can be let go")

	-- What is written goes to the picked bot.
	press(h, pane, "enter")
	type_line(h, pane, "Hello")
	press(h, pane, "enter")
	local id, wake = only(written(h, "wake"))
	check.eq(wake, Bot.wake_text(id, "recorder", "Hello", nil), "a message goes to the picked bot")

	-- A pick whose bot is gone counts as no pick, and is not forgotten for it.
	crew(h, { bot(), kitchen })
	check.truthy(has(shown(h, pane), "@bench"), "a stale pick falls back to the bot in the home")
	h.files[BOTS .. "\\bots.json"] = nil
	h.advance(1100)
	check.truthy(has(shown(h, pane), "Chat is the box's bot"), "a directory that is gone is said")
	check.eq(h.kv.bots[BENCH], "recorder", "neither forgets the pick")
	crew(h, { bot(), recorder, kitchen })
	check.truthy(has(shown(h, pane), "@recorder"), "it is the box's bot again once it is back")

	-- It survives a reload: another host half over the same store.
	local h2 = host()
	h2.kv.bots = { [BENCH] = "recorder" }
	local pane2 = open(h2)
	stub.boot(h2, fixture.fleet(1))
	settle(h2, pane2)
	crew(h2, { bot(), recorder })
	press(h2, pane2, "tab")
	check.truthy(has(shown(h2, pane2), "@recorder"), "a pick outlives the host half that made it")

	-- Letting it go: back to the folder rule.
	press(h, pane, "escape")
	click(h, pane, "do=bot-release")
	check.eq(h.kv.bots[BENCH], nil, "Let it go forgets the pick")
	check.truthy(has(shown(h, pane), "@bench"), "and the bot in the home is the box's again")

	-- A box without a bot: Use one of my bots lists them at once.
	press(h, pane, "down")
	press(h, pane, "down")
	check.truthy(has(shown(h, pane), "No bot looks after Roof yet") and has(shown(h, pane), "Use one of my bots"), "the second thing to do without a bot")
	press(h, pane, "u", "u")
	check.eq(pane.pick.title, "The bot that looks after Roof", "u lists the bots to pick from")
	press(h, pane, "enter")
	check.eq(h.kv.bots[ROOF], "bench", "and enter takes one")
	check.truthy(has(shown(h, pane), "@bench") and has(shown(h, pane), ", not in this box's home"), "which is then Roof's bot too")
end

-- An offline box still has its chat
do
	local h, pane = fleet()
	crew(h, { bot({ handle = "roof", name = "Roof", folder = "C:\\boxes\\Roof" }) })
	press(h, pane, "down")
	press(h, pane, "down")
	press(h, pane, "tab")
	check.eq(pane.selected, ROOF, "Roof is offline")
	check.truthy(has(shown(h, pane), "@roof") and node(h, pane, "draft") ~= nil, "its bot is there to write to all the same")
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
	check.truthy(has(text, "No protocol cards yet") and has(text, "writes one with the protocol_card tool"), "the empty state explains")
	crew(h, { bot() })
	press(h, pane, "enter")
	check.eq(pane.view, "chat", "Ask its bot goes to the chat")
	check.eq(Model_draft_text(pane, BENCH), "Work out the bus protocol and keep a protocol card", "with the request written")
end

do
	local h, pane = fleet()
	h.blocks.panel.event(pane, { ev = "select", id = "main.body.box.nav", item = "work" }, h.cx)
	settle(h, pane)
	-- Without a bot the Activity part points to Chat.
	check.eq(pane.work, "activity", "the Work view opens on what the bot did")
	check.truthy(has(shown(h, pane), "What the box's bot does is listed here. That needs the Bots plugin."), "no Bots plugin: one line")
	crew(h, { bot({ handle = "planner", folder = "C:\\work" }) })
	check.truthy(has(shown(h, pane), "Bench has no bot yet"), "no bot for this home: one line")
	click(h, pane, "do=to-chat")
	check.eq(pane.view, "chat", "See Chat goes there")
	h.blocks.panel.event(pane, { ev = "select", id = "main.body.box.nav", item = "work" }, h.cx)

	-- With one: what it did, newest first.
	h.files[BOTS .. "\\bots\\bench\\activity.jsonl"] = jsonl({
		{ at = fixture.NOW - 600, kind = "wake", text = "You wrote to it.", detail = "Why did it drop off Wi-Fi?" },
		{ at = fixture.NOW - 300, kind = "failure", text = "A tool call failed.", detail = "device_command STATUS" },
		{ at = fixture.NOW - 60, kind = "turn", text = "Its turn took 9 min." },
	})
	crew(h, { bot() })
	local rows = node(h, pane, "table").p.rows
	check.eq(#rows, 3, "a row for each thing it did")
	check.truthy(has(stub.text(rows[1].cells), "Finished") and has(stub.text(rows[1].cells), "Its turn took 9 min."), "the newest first: " .. stub.text(rows[1].cells))
	check.eq(rows[2].cells[2].dot, "error", "a failure in red")
	check.truthy(has(stub.text(rows[3].cells), "Woken") and has(stub.text(rows[3].cells), "Why did it drop off Wi-Fi?"), "with its detail")
	check.eq(#h.rpcs("journal") + #h.rpcs("document"), 0, "none of it is asked of the helper")
	press(h, pane, "b", "b")
	check.eq(h.opened[#h.opened], "tern-bots:bot/bench/activity", "All of it in Bots opens the bot's whole record there")

	-- The notebook, then the journal from before the box had a bot.
	local parts = node(h, pane, "which").p.items
	check.same({ #parts, parts[1].label, parts[2].label, parts[3].label }, { 3, "Activity", "Notebook", "Journal" }, "three parts; no memory of an agent's own")
	press(h, pane, "right")
	settle(h, pane)
	check.same(h.rpcs("document")[1], { op = "document", box = BENCH, name = "NOTES.md" }, "right: the notebook")
	check.truthy(has(shown(h, pane), "Pin 5 is the bus enable."), "as a document")
	press(h, pane, "o", "o")
	check.eq(h.opened[#h.opened], "C:\\boxes\\Bench\\NOTES.md", "o opens its file")
	press(h, pane, "right")
	settle(h, pane)
	local today = os.date("%Y-%m-%d", fixture.NOW)
	check.same(h.rpcs("journal")[1], { op = "journal", box = BENCH, day = today }, "right again: the newest day of the journal")
	local text = shown(h, pane)
	check.truthy(has(text, "The record from before this box had a bot. Nothing writes it any more"), "introduced as what it is")
	check.truthy(has(text, "Why did the bus go quiet?") and has(text, "failed: Bench did not answer within 8 s (offline?)."), "an entry with its steps")
	check.truthy(has(text, "The outdoor unit is off: no frame since 08:40."), "and its answer")
	check.eq(node(h, pane, "day").p.value, today, "a narrow pane picks the day in a select")
	press(h, pane, "j", "j")
	settle(h, pane)
	check.eq(h.rpcs("journal")[2].day, "2027-01-12", "j goes a day back")
	press(h, pane, "o", "o")
	check.eq(h.opened[#h.opened], "C:\\boxes\\Bench\\journal\\2027-01-12.md", "o opens the day's file")
	press(h, pane, "right")
	check.eq(pane.work, "journal", "the journal is the last part")

	-- A home without journal days has no Journal part.
	local bare = fixture.home("Bench")
	bare.journal = {}
	press(h, pane, "r", "r")
	settle(h, pane, { home = bare })
	check.eq(#node(h, pane, "which").p.items, 2, "no journal, no Journal part")
	check.eq(pane.work, "activity", "and the view falls back to Activity")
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
	press(h, pane, "t", "t")
	check.eq(h.opened[#h.opened], "tern-boxes:terminal/C%3A%5Cboxes%5CBench", "t opens the link the window half makes a terminal of")
end

---------------------------------------------------------------------------
-- What survives, and what the window half asks

do
	local h, pane = fleet()
	press(h, pane, "down")
	press(h, pane, "tab")
	press(h, pane, "tab")
	check.same(h.blocks.panel.save(pane), { selected = KITCHEN, view = "control", work = "activity" }, "a pane saves its box and its view")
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
