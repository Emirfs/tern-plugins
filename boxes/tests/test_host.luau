--!strict
-- The `panel` block end to end: host.luau under a stub runtime, with a fake helper behind it.
local check = require("./check")
local fixture = require("./fixture")
local stub = require("./stub")

local ROOT = "boxes"
local key = stub.key
local has = stub.has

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

local function press(h: stub.Host, pane: any, name: string, text: string?): any
	return h.blocks.panel.key(pane, key(name, text), h.cx)
end

local function type_line(h: stub.Host, pane: any, text: string)
	for char in string.gmatch(text, ".") do
		press(h, pane, if char == " " then "space" else string.lower(char), char)
	end
end

-- The row of box `id` in the table, as text.
local function row(h: stub.Host, pane: any, id: string): string
	for _, r in stub.node(view(h, pane), "boxes").p.rows do
		if r.id == id then
			return stub.text(r.cells)
		end
	end
	return ""
end

-- Answers the one `/rpc` request that waits.
local function reply(h: stub.Host, answer: any)
	local waiting = h.pending("/rpc")
	check.eq(#waiting, 1, "one call waits for the helper")
	h.answer(waiting[1], { data = answer })
end

-- Before the helper answers the pane says so; then it shows the boxes
do
	local h = host()
	local pane = open(h)
	check.truthy(has(shown(h, pane), "Starting the helper"), "a pane opened before the helper answered says what it waits for")
	check.eq(h.blocks.panel.title(pane), "Boxes …", "and its title does not invent a count")

	stub.boot(h, fixture.fleet(1))
	local text = shown(h, pane)
	check.truthy(has(text, "2 of 3 online · 1 fault"), "the head counts the boxes")
	check.truthy(has(text, "broker-a.example.net connected"), "a connected broker")
	check.truthy(has(text, "broker-b.example.net connecting: timed out"), "a broker that is not, with why")
	check.eq(h.blocks.panel.title(pane), "Boxes 2/3 · 1 fault", "the title is the status line")
	check.truthy(has(row(h, pane, "fa-0000aaaa"), "online\nBench\nlg\n0.8.2\n-58 dBm\n12 s ago"), "a row: " .. row(h, pane, "fa-0000aaaa"))
	check.truthy(has(row(h, pane, "fa-0000bbbb"), "F01 The STM32 is silent"), "a row's fault")
	check.eq(stub.node(view(h, pane), "boxes").p.selected, "fa-0000aaaa", "the first box is selected")

	-- Relative times keep counting without news from the helper.
	local renders = h.renders
	h.advance(3000)
	check.truthy(h.renders > renders, "the pane draws again as time passes")
	check.truthy(has(row(h, pane, "fa-0000aaaa"), "15 s ago"), "last seen counts on: " .. row(h, pane, "fa-0000aaaa"))
end

-- The long poll brings a new state: a box that went offline shows as offline
do
	local h = host()
	local pane = open(h)
	local poll = stub.boot(h, fixture.fleet(1))
	check.truthy(has(poll.url, "/state?wait=1&timeout=25000"), "the poll waits on the revision shown")
	check.truthy(has(row(h, pane, "fa-0000aaaa"), "online"), "Bench starts online")

	local renders = h.renders
	local next_state = fixture.fleet(2)
	next_state.devices[1] = fixture.offline("fa-0000aaaa", "Bench", 150, {
		events = { { name = "offline", at = fixture.iso(0), text = "Bench is offline: nothing from it for 150 s (power or internet may be down)." } },
	})
	h.answer(poll, { data = next_state })

	check.truthy(h.renders > renders, "the pane is drawn again")
	check.truthy(has(row(h, pane, "fa-0000aaaa"), "offline\nBench"), "the row turns offline: " .. row(h, pane, "fa-0000aaaa"))
	check.truthy(has(row(h, pane, "fa-0000aaaa"), "2 min 30 s ago"), "and says when it was last heard")
	check.truthy(has(shown(h, pane), "nothing from it for 150 s"), "the selected box's newest event shows")
	check.eq(h.blocks.panel.title(pane), "Boxes 1/3 · 1 fault", "the title follows")
	check.eq(#h.pending("/state?wait=2"), 1, "and the poll goes on from the new revision")
end

-- A failed poll: the pane says what is wrong, ensure runs after the pause, and the pane works again
do
	local h = host()
	local pane = open(h)
	local poll = stub.boot(h, fixture.fleet(1))
	h.answer(poll, { error = "io: connection refused" })

	local text = shown(h, pane)
	check.truthy(has(text, "The helper is not answering"), "the pane says the helper is down")
	check.truthy(has(text, "The helper stopped answering: io: connection refused"), "and why, in the pane")
	check.truthy(has(text, "Next try in 1 s"), "and when it tries again")
	check.truthy(has(text, "Bench"), "the last state stays on screen")
	check.eq(h.blocks.panel.title(pane), "Boxes 2/3 · 1 fault · helper down", "the title says the count is old")
	check.eq(#h.procs, 1, "ensure has not run again yet")

	h.advance(1000)
	check.eq(#h.procs, 2, "after the pause ensure runs")
	check.eq(h.procs[2].argv[3], "ensure", "it is ensure")
	h.finish(h.procs[2], { status = 1, stderr = "boxd: port 7431 is in use by another program" })
	check.truthy(has(shown(h, pane), "The helper did not start: boxd: port 7431 is in use by another program"), "the daemon's own last line")
	check.truthy(has(shown(h, pane), "Next try in 2 s"), "the pause doubles")

	h.advance(2000)
	check.eq(#h.procs, 3, "ensure again after two seconds")
	h.finish(h.procs[3], { data = stub.health() })
	local again = h.pending("/state")
	check.eq(#again, 1, "the state is followed again")
	local back = fixture.fleet(9)
	back.devices[3] = fixture.box("fa-0000cccc", "Roof")
	h.answer(again[1], { data = back })
	text = shown(h, pane)
	check.eq(has(text, "The helper is not answering"), false, "the problem is gone")
	check.eq(h.blocks.panel.title(pane), "Boxes 3/3 · 1 fault", "the pane shows the new state")

	-- Actions work again.
	press(h, pane, "s")
	check.eq(#h.rpcs("status"), 1, "a status read goes out")
end

-- While the helper is down, `r` tries at once and an action says why it cannot run
do
	local h = host()
	local pane = open(h)
	h.finish(h.procs[1], { status = 1, stderr = "boxd: cannot open the credential store" })
	check.truthy(has(shown(h, pane), "cannot open the credential store"), "a helper that never started says why")
	check.eq(h.blocks.panel.title(pane), "Boxes: helper down", "the title too")
	press(h, pane, "r")
	check.eq(#h.procs, 2, "r runs ensure now")
	h.finish(h.procs[2], { data = stub.health() })
	h.answer(h.pending("/state")[1], { data = fixture.fleet(1) })
	check.eq(h.blocks.panel.title(pane), "Boxes 2/3 · 1 fault", "and the pane works once the helper is up")
end

-- A command that changes the board is shown first and sent once after enter
do
	local h = host()
	local pane = open(h)
	stub.boot(h, fixture.fleet(1))

	check.eq(press(h, pane, "c"), true, "c asks for a command line")
	check.same(h.frames[#h.frames], { { "focus", "dock.prompt.line" } }, "the line gets the caret")
	type_line(h, pane, "GPIO WRITE 4 1")
	check.eq(stub.node(view(h, pane), "line").p.text, "GPIO WRITE 4 1", "the line shows what was typed")
	check.eq(#h.rpcs(), 0, "typing sends nothing")

	press(h, pane, "enter")
	check.same(h.rpcs(), { { op = "classify", cmd = "GPIO WRITE 4 1" } }, "the helper is asked what kind of command it is")
	reply(h, { ok = true, data = { allowed = true, readOnly = false } })

	check.eq(#h.rpcs("command"), 0, "a changing command is not sent before its confirmation")
	local confirm = stub.node(view(h, pane), "confirm")
	check.truthy(confirm, "a confirmation shows")
	check.eq(stub.node(confirm, "sent").p.text, "GPIO WRITE 4 1", "it shows exactly what will be sent")
	check.truthy(has(stub.text(confirm), "Send this command to Bench?"), "and to which box")

	-- Keys that are not an answer do nothing.
	check.eq(press(h, pane, "s"), false, "another action's key is ignored while it asks")
	check.eq(#h.rpcs("command"), 0, "still nothing sent")

	press(h, pane, "enter")
	check.same(h.rpcs("command"), { { op = "command", box = "fa-0000aaaa", cmd = "GPIO WRITE 4 1" } }, "enter sends it")
	check.eq(stub.node(view(h, pane), "confirm"), nil, "the confirmation is gone")
	press(h, pane, "enter")
	h.blocks.panel.event(pane, { ev = "action", act = "confirm-go" }, h.cx)
	check.eq(#h.rpcs("command"), 1, "a second enter or click does not send it again")

	reply(h, { ok = true, data = { pin = 4, value = 1 } })
	local text = shown(h, pane)
	check.truthy(has(text, 'Bench answered "GPIO WRITE 4 1"'), "the reply is titled")
	check.truthy(has(stub.node(view(h, pane), "reply").p.text, "pin: 4"), "the board's reply shows in the pane")
end

-- A command that only reads goes out without a question; one the board refuses never goes out
do
	local h = host()
	local pane = open(h)
	stub.boot(h, fixture.fleet(1))

	press(h, pane, "c")
	type_line(h, pane, "STM RF STATUS")
	press(h, pane, "enter")
	reply(h, { ok = true, data = { allowed = true, readOnly = true } })
	check.eq(stub.node(view(h, pane), "confirm"), nil, "a read asks nothing")
	check.same(h.rpcs("command"), { { op = "command", box = "fa-0000aaaa", cmd = "STM RF STATUS" } }, "and is sent at once")
	reply(h, { ok = true, data = { mode = "rx" } })

	press(h, pane, "c")
	type_line(h, pane, "REBOOT")
	press(h, pane, "enter")
	reply(h, { ok = true, data = { allowed = false, readOnly = false } })
	check.eq(#h.rpcs("command"), 1, "a line the firmware does not accept is not sent")
	check.truthy(has(shown(h, pane), 'The board does not accept "REBOOT".'), "and the pane says so")
end

-- Escape at the confirmation sends nothing; so does a box that went offline meanwhile
do
	local h = host()
	local pane = open(h)
	local poll = stub.boot(h, fixture.fleet(1))

	press(h, pane, "d")
	type_line(h, pane, "Call the office|Back at 3")
	press(h, pane, "enter")
	local confirm = stub.node(view(h, pane), "confirm")
	check.eq(stub.node(confirm, "sent").p.text, 'row 2: "Call the office"\nrow 3: "Back at 3"', "the display's rows as they will show")
	check.eq(press(h, pane, "escape"), true, "escape answers the question")
	check.eq(stub.node(view(h, pane), "confirm"), nil, "the question is gone")
	check.eq(#h.rpcs(), 0, "nothing was sent")

	press(h, pane, "d")
	type_line(h, pane, "Hello")
	press(h, pane, "enter")
	local next_state = fixture.fleet(2)
	next_state.devices[1] = fixture.offline("fa-0000aaaa", "Bench", 150)
	h.answer(poll, { data = next_state })
	press(h, pane, "enter")
	check.eq(#h.rpcs(), 0, "a box that went offline while the question stood gets nothing")
	check.truthy(has(shown(h, pane), "Bench is offline since"), "and the pane says why")
end

-- The display, confirmed: one request with the rows, from row 2, cleared first
do
	local h = host()
	local pane = open(h)
	stub.boot(h, fixture.fleet(1))
	press(h, pane, "d")
	type_line(h, pane, "Hello")
	press(h, pane, "enter")
	h.blocks.panel.event(pane, { ev = "action", act = "confirm-go" }, h.cx)
	check.same(h.rpcs(), {
		{ op = "request", box = "fa-0000aaaa", message = { type = "display", lines = { "Hello" }, start = 2, clear = true } },
	}, "the Show button sends the display request once")
end

-- An offline box: what needs the board is refused in the pane, without a call
do
	local h = host()
	local pane = open(h)
	stub.boot(h, fixture.fleet(1))
	press(h, pane, "down")
	press(h, pane, "down")
	check.eq(stub.node(view(h, pane), "boxes").p.selected, "fa-0000cccc", "Roof is selected")

	for _, name in { "s", "c", "d", "w", "W", "u", "p", "f" } do
		press(h, pane, string.lower(name), name)
		local notice = stub.text(stub.node(view(h, pane), "notice"))
		check.truthy(has(notice, "Roof is offline since") and has(notice, "(2 h ago)"), `"{name}" is refused with since when: {notice}`)
		check.eq(stub.node(view(h, pane), "prompt"), nil, `"{name}" asks for nothing`)
	end
	h.blocks.panel.event(pane, { ev = "action", id = "main.body.list.boxes", act = "read-status", item = "fa-0000cccc" }, h.cx)
	h.blocks.panel.event(pane, { ev = "action", act = "do", value = "take-photo" }, h.cx)
	check.eq(#h.rpcs(), 0, "no call was made for an offline box")

	-- What does not need the board still works.
	press(h, pane, "y")
	check.same(h.copied, { "fa-0000cccc" }, "its id is copied")
	press(h, pane, "o")
	check.same(h.opened, { "C:\\boxes\\Roof" }, "its home folder opens")
	press(h, pane, "e")
	check.same(h.rpcs(), { { op = "events", box = "fa-0000cccc", limit = 50 } }, "its events are read from its home")
end

-- The helper's refusal reaches the pane
do
	local h = host()
	local pane = open(h)
	stub.boot(h, fixture.fleet(1))
	press(h, pane, "s")
	check.truthy(has(shown(h, pane), "Reading the status of Bench"), "the pane says what it waits for")
	check.eq(press(h, pane, "w"), true, "another action while one runs")
	check.eq(#h.rpcs(), 1, "is not sent on top of it")
	reply(h, { ok = false, error = "Bench did not answer in 15 s." })
	local notice = stub.node(view(h, pane), "notice")
	check.eq(stub.text(notice), "Bench did not answer in 15 s.", "the helper's sentence is in the pane")
	check.eq(notice.p.spans[1].s, "error", "as an error")
	check.eq(has(shown(h, pane), "Reading the status of Bench"), false, "and the pane no longer waits")
end

-- The row menu acts on its row, whatever is selected
do
	local h = host()
	local pane = open(h)
	stub.boot(h, fixture.fleet(1))
	local rows = stub.node(view(h, pane), "boxes").p.rows
	check.truthy(table.find(rows[2].menu, "read-status") and table.find(rows[2].menu, "update-firmware"), "each row offers the actions")
	h.blocks.panel.event(pane, { ev = "action", id = "main.body.list.boxes", act = "read-status", item = "fa-0000bbbb" }, h.cx)
	check.same(h.rpcs(), { { op = "status", box = "fa-0000bbbb" } }, "the status of the row that was clicked")
	check.eq(stub.node(view(h, pane), "boxes").p.selected, "fa-0000bbbb", "which is selected now")
	reply(h, { ok = true, data = { at = fixture.iso(0), esp = { fw = "0.8.2" }, stmError = "timeout" } })
	local text = stub.node(view(h, pane), "reply").p.text
	check.truthy(has(text, "fw: 0.8.2") and has(text, "STM32: did not answer: timeout"), "the status read shows: " .. text)

	-- The selected box's details.
	local detail = stub.text(stub.node(view(h, pane), "detail"))
	check.truthy(has(detail, "F01 The STM32 is silent"), "its fault")
	check.truthy(has(detail, "(10 min ago)") and has(detail, "no frame for 40 s"), "with since and detail")
	check.truthy(has(detail, "workshop · -58 dBm · strong"), "its Wi-Fi")
	check.truthy(has(detail, "Kitchen is online: Wi-Fi workshop"), "its newest event")
end

-- Firmware: pick a release, confirm, start once; the job's progress shows; cancel asks too
do
	local h = host()
	local pane = open(h)
	local poll = stub.boot(h, fixture.fleet(1))
	press(h, pane, "f")
	check.same(h.rpcs(), { { op = "releases", box = "fa-0000aaaa" } }, "the releases that fit the box")
	reply(h, {
		ok = true,
		data = {
			releases = {
				{ kind = "esp", target = "esp32s3", version = "0.9.0", size = 1048576, path = "C:\\releases\\esp-0.9.0.bin" },
				{ kind = "stm", target = "lg", version = "2.2.0", size = 65536, path = "C:\\releases\\stm-lg-2.2.0.bin" },
			},
		},
	})
	check.truthy(has(stub.text(stub.node(view(h, pane), "pick")), "stm lg 2.2.0"), "the releases are listed")
	press(h, pane, "down")
	press(h, pane, "enter")
	local confirm = stub.node(view(h, pane), "confirm")
	check.eq(stub.node(confirm, "sent").p.text, "stm lg 2.2.0 (64.0 KiB)\nC:\\releases\\stm-lg-2.2.0.bin", "the image that will be flashed")
	check.eq(#h.rpcs("firmware"), 0, "nothing starts before the confirmation")
	press(h, pane, "enter")
	check.same(h.rpcs("firmware"), {
		{ op = "firmware", box = "fa-0000aaaa", kind = "stm", path = "C:\\releases\\stm-lg-2.2.0.bin", version = "2.2.0" },
	}, "the update starts once")
	reply(h, { ok = true, data = { started = true } })

	local running = fixture.fleet(2)
	running.devices[1].job = { kind = "stm", target = "lg", version = "2.2.0", state = "running", stage = "flash", done = 30, total = 120, startedAt = fixture.iso(5) }
	h.answer(poll, { data = running })
	check.truthy(has(row(h, pane, "fa-0000aaaa"), "stm 2.2.0 · flash 25%"), "the job's stage and progress in the table")
	check.eq(stub.node(view(h, pane), "job").p.value, 0.25, "and as a bar on the box")

	press(h, pane, "f")
	check.truthy(has(stub.text(stub.node(view(h, pane), "notice")), "already updating"), "no second update on top")
	press(h, pane, "x")
	check.eq(#h.rpcs("firmware_cancel"), 0, "cancelling asks first")
	press(h, pane, "enter")
	check.same(h.rpcs("firmware_cancel"), { { op = "firmware_cancel", box = "fa-0000aaaa" } }, "then cancels once")
end

-- Without a signing key no update can start: the pane says how to give one
do
	local h = host()
	local pane = open(h)
	local unsigned = fixture.fleet(1)
	unsigned.signingKey = false
	stub.boot(h, unsigned)
	press(h, pane, "f")
	check.eq(#h.rpcs(), 0, "no releases are read")
	check.truthy(has(stub.text(stub.node(view(h, pane), "notice")), "No firmware signing key is stored"), "the pane says what is missing")
end

-- Rename, aliases and board change the helper's list, not the board: no question
do
	local h = host()
	local pane = open(h)
	stub.boot(h, fixture.fleet(1))
	press(h, pane, "n")
	check.eq(stub.node(view(h, pane), "line").p.text, "Bench", "the name starts as it is")
	type_line(h, pane, " 2")
	press(h, pane, "enter")
	reply(h, { ok = true, data = {} })
	press(h, pane, "a")
	type_line(h, pane, "desk, lab one")
	press(h, pane, "enter")
	reply(h, { ok = true, data = {} })
	press(h, pane, "b")
	press(h, pane, "down")
	press(h, pane, "enter")
	check.same(h.rpcs("rename"), {
		{ op = "rename", box = "fa-0000aaaa", label = "Bench 2" },
		{ op = "rename", box = "fa-0000aaaa", aliases = { "desk", "lab one" } },
		{ op = "rename", box = "fa-0000aaaa", board = "mhi" },
	}, "label, aliases and board")
	reply(h, { ok = true, data = {} })

	press(h, pane, "b")
	for _ = 1, 9 do
		press(h, pane, "down")
	end
	press(h, pane, "enter")
	local body = h.pending("/rpc")[1].opts.body
	check.truthy(has(body, '"board":null'), "“not set” forgets the board with a null, not by leaving it out: " .. body)
end

-- Removing a box asks first: its key goes with it
do
	local h = host()
	local pane = open(h)
	stub.boot(h, fixture.fleet(1))
	press(h, pane, "delete")
	local confirm = stub.node(view(h, pane), "confirm")
	check.eq(stub.node(confirm, "sent").p.text, "Bench · fa-0000aaaa", "which box")
	check.truthy(has(stub.text(confirm), "Its key is deleted"), "and what goes with it")
	press(h, pane, "escape")
	check.eq(#h.rpcs(), 0, "escape keeps the box")
	press(h, pane, "delete")
	press(h, pane, "enter")
	press(h, pane, "enter")
	check.same(h.rpcs(), { { op = "remove", box = "fa-0000aaaa" } }, "enter removes it, once")
end

-- The selection survives a reload; a box named at launch is selected once the state has it
do
	local h = host()
	local pane = open(h)
	stub.boot(h, fixture.fleet(1))
	press(h, pane, "down")
	local saved = h.blocks.panel.save(pane)

	local h2 = host()
	local restored = h2.blocks.panel.init(h2.cx, {}, stub.decode(stub.encode(saved)))
	stub.boot(h2, fixture.fleet(1))
	check.eq(stub.node(view(h2, restored), "boxes").p.selected, "fa-0000bbbb", "the selected box is restored")

	local h3 = host()
	local named = h3.blocks.panel.init(h3.cx, { "roof" }, nil)
	stub.boot(h3, fixture.fleet(1))
	check.eq(stub.node(view(h3, named), "boxes").p.selected, "fa-0000cccc", "the box named at launch is selected")
end

-- The launch argument comes again on every restart: what was selected since then wins
do
	local h = host()
	local pane = h.blocks.panel.init(h.cx, { "roof" }, { selected = "fa-0000bbbb" })
	local poll = stub.boot(h, fixture.fleet(1))
	check.eq(stub.node(view(h, pane), "boxes").p.selected, "fa-0000bbbb", "the saved selection, not the launch argument")
	h.answer(poll, { data = fixture.fleet(2) })
	check.eq(stub.node(view(h, pane), "boxes").p.selected, "fa-0000bbbb", "also after the next state")
end

-- A launch argument no box answers to is forgotten: it does not move the selection later
do
	local h = host()
	local pane = h.blocks.panel.init(h.cx, { "attic" }, nil)
	local poll = stub.boot(h, fixture.fleet(1))
	check.eq(stub.node(view(h, pane), "boxes").p.selected, "fa-0000aaaa", "no such box: the first one")
	press(h, pane, "down")
	local grown = fixture.fleet(2)
	table.insert(grown.devices, 1, fixture.box("fa-0000dddd", "Attic"))
	h.answer(poll, { data = grown })
	check.eq(stub.node(view(h, pane), "boxes").p.selected, "fa-0000bbbb", "a box of that name added later does not take the selection")
end

-- AltGr on Windows is ctrl+alt: its characters can be typed; ctrl alone and alt alone stay refused
do
	local h = host()
	local pane = open(h)
	stub.boot(h, fixture.fleet(1))
	local function chord(name: string, text: string?, ctrl: boolean, alt: boolean): any
		return h.blocks.panel.key(pane, { name = name, text = text, ctrl = ctrl, alt = alt, meta = false, shift = false }, h.cx)
	end
	press(h, pane, "d")
	type_line(h, pane, "Hi")
	check.eq(chord("<", "|", true, true), true, "AltGr+< types | on a Turkish keyboard")
	check.eq(chord("q", "@", true, true), true, "AltGr+q types @")
	check.eq(stub.node(view(h, pane), "line").p.text, "Hi|@", "the characters are in the line")
	check.eq(chord("c", "c", true, false), false, "ctrl alone is not typing")
	check.eq(chord("d", "d", false, true), false, "alt alone is not typing")
	check.eq(chord("delete", nil, true, true), false, "ctrl+alt with a key that types nothing is not typing")
	check.eq(chord("m", "\r", true, true), false, "nor a control character")
	check.eq(stub.node(view(h, pane), "line").p.text, "Hi|@", "the line is as it was")
	type_line(h, pane, "there")
	press(h, pane, "enter")
	check.eq(stub.node(stub.node(view(h, pane), "confirm"), "sent").p.text, 'row 2: "Hi"\nrow 3: "@there"', "and | splits the rows as typed")
end

-- A closed pane is forgotten; the helper is still followed
do
	local h = host()
	open(h)
	local poll = stub.boot(h, fixture.fleet(1))
	h.live = {}
	local renders = h.renders
	h.answer(poll, { data = fixture.fleet(2) })
	check.eq(h.renders, renders, "a pane that closed is not drawn")
	check.eq(#h.pending("/state?wait=2"), 1, "the state is followed with no pane open")
end

-- The window half's messages
do
	local h = host()
	stub.boot(h, fixture.fleet(1))
	local message = h.handlers.message
	local function send(data: any): (any, { any })
		local replies: { any } = {}
		local ev = {
			data = data,
			reply = function(_self: any, value: any)
				table.insert(replies, value)
			end,
		}
		return message(ev, {}), replies
	end

	local summary = send({ op = "summary" })
	check.eq(summary.text, "Boxes 2/3 · 1 fault", "the status segment's text")
	check.eq(summary.tone, "error", "and tone")
	check.truthy(has(summary.context, "Offline: Roof (2 h)"), "Carly's line: " .. tostring(summary.context))
	check.eq(summary.homes, "C:\\boxes", "the homes folder, for the settings command")

	local now, later = send({ op = "rpc", name = "news", args = { cursor = "carly" } })
	check.eq(now, nil, "a helper call answers later")
	check.same(h.rpcs("news"), { { op = "news", cursor = "carly" } }, "it goes to the helper")
	reply(h, { ok = true, data = { lines = { "Roof: is offline (10:00)" } } })
	check.same(later, { { ok = true, data = { lines = { "Roof: is offline (10:00)" } } } }, "and its data comes back")

	local _, refused = send({ op = "rpc", name = "add", args = { id = "fa-1", label = "New", key = "00" } })
	reply(h, { ok = false, error = "A key is 64 hexadecimal characters." })
	check.same(refused, { { ok = false, error = "A key is 64 hexadecimal characters." } }, "the helper's refusal comes back as it is")

	local pane = open(h)
	local other_cx = table.clone(h.cx)
	other_cx.pane = 2
	h.live = { 1, 2 }
	local other = h.blocks.panel.init(other_cx, {}, nil)
	check.eq(send({ op = "select", box = "Roof", pane = 1 }).ok, true, "the pane the window focused")
	check.eq(stub.node(view(h, pane), "boxes").p.selected, "fa-0000cccc", "selects the box the window names")
	check.eq(stub.node(h.blocks.panel.view(other, other_cx), "boxes").p.selected, "fa-0000aaaa", "another Boxes pane keeps its own selection")
	check.eq(send({ op = "select", box = "Kitchen", pane = 2 ^ 44 * 3 + 2 }).ok, true, "a remote window's pane id carries its host tag")
	check.eq(stub.node(h.blocks.panel.view(other, other_cx), "boxes").p.selected, "fa-0000bbbb", "and names the pane behind it")
	check.eq(stub.node(view(h, pane), "boxes").p.selected, "fa-0000cccc", "the first pane is left alone")
	check.eq(send({ op = "select", box = "Bench", pane = 77 }).ok, false, "a pane that is not a Boxes pane selects nothing")
	check.eq(send({ op = "select", box = "Bench" }).ok, false, "nor does a message that names no pane")
	check.eq(stub.node(view(h, pane), "boxes").p.selected, "fa-0000cccc", "in the first pane")
	check.eq(stub.node(h.blocks.panel.view(other, other_cx), "boxes").p.selected, "fa-0000bbbb", "or the second")

	local _, restarted = send({ op = "restart" })
	check.eq(h.procs[#h.procs].argv[3], "stop", "restart stops the helper")
	h.finish(h.procs[#h.procs], {})
	check.eq(h.procs[#h.procs].argv[3], "ensure", "and starts it")
	h.finish(h.procs[#h.procs], { data = stub.health() })
	check.same(restarted, { { ok = true } }, "the window hears when it is back")
end
