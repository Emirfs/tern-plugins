--!strict
-- lib/view: from the helper's state to the words the pane, the status segment and Carly read.
local check = require("./check")
local fixture = require("./fixture")
local View = require("../lib/view")

local NOW = fixture.NOW

local function has(text: string?, part: string): boolean
	return text ~= nil and string.find(text, part, 1, true) ~= nil
end

-- Times: the helper's ISO times, with or without a fraction or an offset
do
	check.eq(View.epoch("1970-01-01T00:00:00Z"), 0, "the epoch")
	check.eq(View.epoch("2027-01-15T10:00:00.250Z"), NOW, "a fraction of a second is dropped")
	check.eq(View.epoch("2027-01-15T13:00:00+03:00"), NOW, "an offset is applied")
	check.eq(View.epoch("2024-02-29T00:00:00Z"), 1709164800, "a leap day")
	check.eq(View.epoch("yesterday"), nil, "anything else is no time")
end

-- Relative times keep counting: the same moment reads older as `now` moves
do
	local seen = fixture.iso(12)
	check.eq(View.ago(seen, NOW), "12 s ago", "seconds")
	check.eq(View.ago(seen, NOW + 1), "13 s ago", "one second later")
	check.eq(View.ago(seen, NOW + 60), "1 min 12 s ago", "a minute later")
	check.eq(View.ago(fixture.iso(7200), NOW), "2 h ago", "whole hours carry no zero minutes")
	check.eq(View.ago(fixture.iso(86400 * 3 + 3600 * 4), NOW), "3 d 4 h ago", "days and hours")
	check.eq(View.ago(fixture.iso(-30), NOW), "now", "a board clock ahead of ours is not a negative time")
	check.eq(View.ago(nil, NOW), "never", "a box never heard")
end

-- The status segment: all online, some offline, faults
do
	local well = fixture.state(1, { fixture.box("fa-1", "Bench"), fixture.box("fa-2", "Kitchen") })
	check.same(View.status(well, nil), { text = "Boxes 2/2" }, "all online: no tone")

	local some = fixture.state(1, { fixture.box("fa-1", "Bench"), fixture.offline("fa-2", "Roof", 7200) })
	check.same(View.status(some, nil), { text = "Boxes 1/2", tone = "warning" }, "some offline")

	check.same(View.status(fixture.fleet(1), nil), { text = "Boxes 2/3 · 1 fault", tone = "error" }, "one fault")

	local two = fixture.state(1, {
		fixture.box("fa-1", "Bench", { faults = { fixture.fault("F01", "The STM32 is silent", 60), fixture.fault("F11", "Weak Wi-Fi", 60) } }),
	})
	check.eq(View.status(two, nil).text, "Boxes 1/1 · 2 faults", "faults are counted, not boxes with faults")

	check.same(View.status(fixture.state(1, {}), nil), { text = "Boxes: none", tone = "muted" }, "no boxes")
	check.same(View.status(nil, "Bun was not found"), { text = "Boxes: helper down", tone = "error" }, "no state and a problem")
	check.eq(View.status(fixture.fleet(1), "stopped").text, "Boxes 2/3 · 1 fault · helper down", "an old state says the helper is down")
end

-- A box in plain words: its mood, its status line, its line in the list
do
	local bench = fixture.box("fa-1", "Bench")
	local kitchen = fixture.box("fa-2", "Kitchen", { faults = { fixture.fault("F01", "The STM32 is silent", 600) } })
	local roof = fixture.offline("fa-3", "Roof", 7200, { faults = { fixture.fault("F01", "The STM32 is silent", 9000) } })
	local busy = fixture.box("fa-4", "Lab", {
		job = { kind = "esp", target = "esp32s3", version = "0.9.0", state = "running", stage = "upload", done = 42, total = 100, startedAt = fixture.iso(30) },
	})
	check.eq(View.mood(bench), "on", "online and well")
	check.eq(View.mood(kitchen), "fault", "a fault")
	check.eq(View.mood(busy), "work", "a firmware update runs")
	check.eq(View.mood(roof), "off", "offline whatever else is true")
	check.eq(View.mood(fixture.box("fa-5", "Deaf", { info = { status = { at = fixture.iso(5), esp = {}, stmError = "timeout" } } })), "fault", "an STM32 that did not answer the last read")

	local function line(device: any): string
		local parts = {}
		for _, part in View.status_line(device, NOW) do
			table.insert(parts, part.text .. (if part.tone ~= "" then "[" .. part.tone .. "]" else ""))
		end
		return table.concat(parts, " · ")
	end
	check.eq(line(bench), "Online[success] · Software 0.8.2 · Strong signal · No faults", "online: software, signal, no faults")
	check.eq(line(kitchen), "Online[success] · Software 0.8.2 · Strong signal · F01 The STM32 is silent[error]", "one fault is named")
	check.eq(line(roof), "Offline, last seen 2 h ago[warning] · Software 0.8.2 · F01 The STM32 is silent[error]", "offline: since when, and no signal that is not current")
	local weak = fixture.box("fa-6", "Shed", { faults = { fixture.fault("F01", "a", 1), fixture.fault("F11", "b", 1) } })
	weak.info.rssi = -84
	check.eq(line(weak), "Online[success] · Software 0.8.2 · Very weak signal[warning] · 2 faults[error]", "a weak signal warns, several faults are counted")
	local spare = fixture.offline("fa-7", "Spare", 0)
	spare.lastSeen, spare.info = nil, nil
	check.eq(line(spare), "Offline, never seen[warning] · No faults", "a box never heard")

	check.eq(View.status_sentence(bench, NOW), "Online · 0.8.2 · strong signal", "the list's line of a box that is well")
	check.eq(View.status_sentence(kitchen, NOW), "F01 The STM32 is silent", "its fault says more than that it is online")
	check.eq(View.status_sentence(busy, NOW), "Updating esp 0.9.0 · upload 42%", "an update's progress")
	check.eq(View.status_sentence(roof, NOW), "Offline for 2 h", "offline, and for how long")
	check.eq(View.status_sentence(spare, NOW), "Offline, never seen", "never heard")

	check.eq(View.uptime(bench, NOW), "1 h", "uptime as the box last said it")
	check.eq(View.uptime(bench, NOW + 120), "1 h 2 min", "uptime runs on while the box is online")
	check.eq(View.uptime(roof, NOW + 120), "1 h", "and stands still while it is offline")
	check.eq(View.reset_reason(bench), "software restart", "the last reset in words")
	check.eq(View.stm(bench), "2.1.0 · board lg · good copy 2.0.9", "the STM32's state")
	check.eq(View.stm(fixture.box("fa-2", "Old", { info = {} })), nil, "old firmware reports no STM32 state")
	check.eq(View.fault_meta(kitchen.faults[1], NOW), `since {View.clock(fixture.iso(600), NOW)} (10 min ago) · 3×`, "a fault's own facts")
	check.eq(View.job_text({ kind = "stm", target = "lg", version = "2.2.0", state = "failed", stage = "flash", error = "timeout", startedAt = "" }), "stm 2.2.0 failed at flash: timeout", "a failed job says where and why")
	check.eq(View.board_mark("toshiba"), "TO", "a board's two letters")
	check.eq(View.board_mark(nil), "?", "no board set")

	check.truthy(has(View.offline_reason(roof, NOW), "Roof is offline since"), "why the board cannot be reached")
	check.truthy(has(View.offline_reason(roof, NOW), "(2 h ago)"), "and since when")
	check.truthy(has(View.offline_reason(spare, NOW), "never seen"), "a box never heard")
	check.eq(View.offline_reason(bench, NOW), nil, "an online box has no reason")
end

-- Events: the ones that read the same are one line with a count
do
	local events = {}
	for i = 1, 40 do
		table.insert(events, { name = "online", at = fixture.iso(i * 600), text = `Bench is online: Wi-Fi workshop (RSSI -{50 + i % 9} dBm), firmware 0.8.2.` })
		table.insert(events, { name = "offline", at = fixture.iso(i * 600 + 150), text = "Bench is offline: nothing from it for 150 s (power or internet may be down)." })
	end
	table.insert(events, 3, { name = "fault", at = fixture.iso(1300), text = "Bench: fault F01 The STM32 does not answer." })
	table.insert(events, { name = "stm_restarted", at = fixture.iso(90000), text = "stm_restarted" })
	local groups = View.group_events(events, "Bench", 10)
	check.eq(#groups, 4, "eighty-two events read as four lines")
	check.same(
		{ groups[1].title, groups[1].count, groups[1].at, groups[1].first, groups[1].tone },
		{ "Came online", 40, fixture.iso(600), fixture.iso(24000), "success" },
		"forty times online: the newest, the oldest and how often"
	)
	check.eq(groups[1].detail, "Wi-Fi workshop (RSSI -51 dBm), firmware 0.8.2.", "with the newest one's words, the box's name left out")
	check.same({ groups[2].title, groups[2].count, groups[2].tone }, { "Went offline", 40, "warning" }, "and forty times offline, though the two alternate")
	check.same({ groups[3].title, groups[3].detail, groups[3].count }, { "Fault", "F01 The STM32 does not answer.", 1 }, "a fault in its place, its word said once")
	check.same({ groups[4].title, groups[4].detail }, { "The STM32 restarted", "" }, "an event without words of its own has its title only")
	check.eq(#View.group_events(events, "Bench", 2), 2, "at most as many lines as asked for")
	check.eq(View.group_events({ { name = "cam_ready", at = fixture.iso(1), text = "cam_ready" } }, "Bench", 5)[1].title, "Cam ready", "an event this version has no words for reads as its name")
end

-- Firmware: which release is newer than what runs
do
	check.eq(View.newer("0.9.0", "0.8.2"), true, "a newer minor")
	check.eq(View.newer("0.8.10", "0.8.9"), true, "numbers, not letters")
	check.eq(View.newer("0.8.2", "0.8.2"), false, "the same")
	check.eq(View.newer("0.8", "0.8.0"), false, "a missing part is zero")
	check.eq(View.newer("v1.0.0-rc1", "0.9.9"), true, "a leading v and a suffix do not count")
	check.eq(View.newer("0.9.0", nil), true, "anything is newer than unknown")
	check.eq(View.newer("nightly", "0.1.0"), false, "a version without numbers is never newer")

	local bench = fixture.box("fa-1", "Bench")
	check.same(View.running(bench), { esp = "0.8.2", stm = "2.1.0" }, "what the box runs")
	local releases = {
		{ kind = "esp", target = "esp32-lg", version = "0.8.2", size = 1, path = "a" },
		{ kind = "esp", target = "esp32-lg", version = "0.9.0", size = 1, path = "b" },
		{ kind = "esp", target = "esp32-lg", version = "0.8.9", size = 1, path = "c" },
		{ kind = "stm", target = "lg-stm32", version = "2.1.0", size = 1, path = "d" },
		{ kind = "stm-boot", target = "lg-stm32", version = "9.9.9", size = 1, path = "e" },
	}
	local newer = View.updates(bench, releases)
	check.eq(#newer, 1, "one firmware has a newer release")
	check.eq(newer[1].path, "b", "the newest of them; a bootloader is never offered as an update")
end

-- Homes: paths, days, cards
do
	check.eq(View.short_path("C:\\Users\\sam\\Documents\\Boxes\\bench", "C:\\Users\\sam"), "~\\Documents\\Boxes\\bench", "the home folder reads as ~")
	check.eq(View.short_path("c:\\users\\SAM\\x", "C:\\Users\\sam"), "~\\x", "whatever case Windows spells it in")
	check.eq(View.short_path("C:\\Users\\samantha\\x", "C:\\Users\\sam"), "C:\\Users\\samantha\\x", "another folder that starts the same is left alone")
	check.eq(View.short_path("/srv/boxes/bench", nil), "/srv/boxes/bench", "no home known")
	check.eq(View.file_url("C:\\Boxes\\the bench\\NOTES.md"), "file:///C:/Boxes/the%20bench/NOTES.md", "a Windows path as a link")
	check.eq(View.file_url("/home/sam/Boxes/çatı/NOTES.md"), "file:///home/sam/Boxes/%C3%A7at%C4%B1/NOTES.md", "a Unix path with letters a link has to escape")

	local today = os.date("%Y-%m-%d", NOW)
	check.eq(View.day_label(today, NOW), "Today", "today")
	check.eq(View.day_label(os.date("%Y-%m-%d", NOW - 86400), NOW), "Yesterday", "yesterday")
	check.eq(View.day_label("2026-03-01", NOW), "Sun 01 Mar 2026", "another day with its weekday")
	check.eq(View.day_label("soon", NOW), "soon", "anything else as it is")

	local card = { id = "ab12", title = "Bus", medium = "bus", confidence = "partial", commands = 6, verified = 4, fields = 1, examples = 2, updatedAt = fixture.iso(60) }
	check.eq(View.card_line(card), "bus · 4 of 6 commands verified · 1 field", "how much of a card is known")
	card.commands, card.verified, card.fields, card.medium = 0, 0, 0, nil
	check.eq(View.card_line(card), "no commands yet", "a card that was just opened")
end

-- The wire and the boxes: filters
do
	local lines = {
		{ at = fixture.iso(30), kind = "event", text = "heartbeat rssi=-58" },
		{ at = fixture.iso(20), kind = "tx", text = "GPIO READ 5" },
		{ at = fixture.iso(19), kind = "rx", text = '{"pin":5,"level":1}' },
		{ at = fixture.iso(10), kind = "event", text = "heartbeat rssi=-57" },
	}
	check.eq(#View.traffic_shown(lines, "", 300), 4, "no filter: everything")
	check.same(View.traffic_shown(lines, " gpio ", 300), { lines[2] }, "a filter finds text, whatever its case")
	check.same(View.traffic_shown(lines, "event", 300), { lines[1], lines[4] }, "or a kind of line")
	check.same(View.traffic_shown(lines, "", 2), { lines[3], lines[4] }, "at most the newest")
	check.eq(View.stamp(fixture.iso(30), NOW), os.date("%H:%M:%S", NOW - 30), "a line's time today")

	local state = fixture.state(1, {
		fixture.box("fa-0000aaaa", "Bench", { aliases = { "desk" } }),
		fixture.box("fa-0000bbbb", "Kitchen", { board = "rf" }),
	})
	check.eq(#View.filter(state.devices, ""), 2, "no filter: every box")
	check.eq(View.filter(state.devices, "DESK")[1].label, "Bench", "by alias")
	check.eq(View.filter(state.devices, "bbbb")[1].label, "Kitchen", "by id")
	check.eq(View.filter(state.devices, "rf")[1].label, "Kitchen", "by board")
	check.eq(#View.filter(state.devices, "attic"), 0, "none")
end

-- The brokers as the head's badges
do
	local state = fixture.fleet(1)
	local badges = View.brokers(state)
	check.same({ badges[1].text, badges[1].tone }, { "1 of 2 brokers", "success" }, "how many are connected")
	check.same({ badges[2].text, badges[2].tone }, { "broker-b connecting", "pending" }, "the one that is not, by its short name")
	check.eq(badges[2].title, "broker-b.example.net:8883 connecting: timed out", "with why, for the tooltip")
	state.brokers[2].state = "closed"
	check.same({ View.brokers(state)[2].text, View.brokers(state)[2].tone }, { "broker-b down", "warning" }, "a broker that is down warns")
	state.brokers[2].state = "connected"
	check.eq(View.brokers(state)[1].text, "2 brokers connected", "all well: one badge")
	check.eq(#View.brokers(state), 1, "and no other")
	state.brokers = {}
	check.eq(#View.brokers(state), 0, "no brokers, no badge")
end

-- The display: what was typed becomes the rows the OLED can show
do
	check.same(View.display_lines("Call the office | Işık açık"), { "Call the office", "Isik acik" }, "rows split at |, Turkish letters folded")
	check.same(View.display_lines("0123456789012345678901234"), { "012345678901234567890" }, "cut to 21 columns")
	check.same(View.display_lines("a|b|c|d|e|f|g|h"), { "a", "b", "c", "d", "e", "f" }, "six rows under the board's header")
	check.same(View.display_lines("a||b|"), { "a", "", "b" }, "an empty row between others stays, one at the end goes")
	check.same(View.display_lines(" ☺ "), {}, "nothing printable is nothing to show")
end

-- Carly's context line
do
	local line = View.context(fixture.fleet(1), nil, NOW) :: string
	check.truthy(has(line, "2 of 3 online"), "counts: " .. line)
	check.truthy(has(line, "Offline: Roof (2 h)"), "names the offline box: " .. line)
	check.truthy(has(line, "Faults: Kitchen F01 The STM32 is silent"), "names the faulty box: " .. line)
	check.eq(has(line, "Bench"), false, "a box that is well is not named")

	local many = {}
	for i = 1, 60 do
		table.insert(many, fixture.offline(`fa-{i}`, `Greenhouse sensor box number {i}`, 3600 * i))
	end
	local long = View.context(fixture.state(1, many), nil, NOW) :: string
	check.truthy(#long < 400, `stays under 400 characters ({#long})`)
	check.truthy(has(long, "0 of 60 online"), "the cut keeps the start")

	check.eq(View.context(fixture.state(1, {}), nil, NOW), nil, "no boxes: nothing to say")
	check.truthy(has(View.context(fixture.state(1, { fixture.box("fa-1", "Bench") }), nil, NOW), "No faults."), "all well")
	check.truthy(has(View.context(nil, "Bun was not found", NOW), "helper is not running"), "the helper's problem")
end

-- Naming a box
do
	local state = fixture.state(1, {
		fixture.box("fa-1", "Bench", { aliases = { "desk" } }),
		fixture.box("fa-2", "Kitchen", { aliases = { "Desk" } }),
	})
	check.eq((View.find(state, "fa-2") :: any).label, "Kitchen", "by id")
	check.eq((View.find(state, "bench") :: any).id, "fa-1", "by label, any case")
	check.eq(View.find(state, "desk"), nil, "a name two boxes answer to names none")
	check.eq(View.find(state, "attic"), nil, "unknown")
end

-- Replies of the board as lines
do
	check.same(View.reply_lines({ ok = true, pin = 4, value = 1 }), { "ok: true", "pin: 4", "value: 1" }, "a record, keys sorted")
	check.same(View.reply_lines({ { ssid = "workshop", rssi = -58 }, { ssid = "guest", rssi = -80 } }), { "rssi=-58 ssid=workshop", "rssi=-80 ssid=guest" }, "a list, one line each")
	check.same(View.reply_lines({ networks = { { ssid = "workshop" }, { ssid = "guest" } } }), { "networks:", "  ssid=workshop", "  ssid=guest" }, "a list inside a record")
	check.same(View.reply_lines({ ESP = { fw = "0.8.2", heap = 91000 }, STM32 = "did not answer: timeout" }), { "ESP:", "  fw: 0.8.2", "  heap: 91000", "STM32: did not answer: timeout" }, "records inside a record")
	check.same(View.reply_lines(nil), {}, "nothing")

	-- A list keeps its order, also past nine items (where sorted keys would put 10 before 2).
	local frame = { 16, 2, 255, 0, 7, 9, 1, 3, 5, 8, 11, 4 }
	check.same(View.reply_lines({ frame = frame }), { "frame: 16, 2, 255, 0, 7, 9, 1, 3, 5, 8, 11, 4" }, "a long list in the board's order")
	check.same(View.pairs_of({ pins = { "PA9", "PA10", "PB3", "PB4", "PB5", "PB6", "PB7", "PB8", "PB9", "PC13", "PC14" } }), {
		{ "pins", "PA9, PA10, PB3, PB4, PB5, PB6, PB7, PB8, PB9, PC13, PC14" },
	}, "in a status record too")
	check.same(View.reply_lines({ { rx = { 3, 2, 1 }, seq = 12 } }), { "rx=3, 2, 1 seq=12" }, "a list inside a record inside a list")
end
