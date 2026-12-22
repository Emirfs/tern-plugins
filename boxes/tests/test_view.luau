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

-- The table's rows
do
	local rows = View.rows(fixture.fleet(1), NOW)
	check.eq(#rows, 3, "one row per box")
	check.eq(rows[1].online, true, "Bench is online")
	check.eq(rows[1].seen, "12 s ago", "last seen")
	check.eq(rows[1].signal, "-58 dBm", "signal of an online box")
	check.eq(rows[2].faults, "F01 The STM32 is silent", "the fault with its title")
	check.eq(rows[3].online, false, "Roof is offline")
	check.eq(rows[3].seen, "2 h ago", "offline boxes say when they were last heard")
	check.eq(rows[3].signal, "", "an offline box's last signal is not shown as current")

	local busy = fixture.box("fa-1", "Bench", {
		job = { kind = "esp", target = "esp32s3", version = "0.9.0", state = "running", stage = "upload", done = 42, total = 100, startedAt = fixture.iso(30) },
		faults = { fixture.fault("F01", "The STM32 is silent", 60), fixture.fault("F11", "Weak Wi-Fi", 60) },
	})
	local row = View.rows(fixture.state(1, { busy }), NOW)[1]
	check.eq(row.job, "esp 0.9.0 · upload 42%", "a running firmware job's stage and progress")
	check.eq(row.faults, "F01 The STM32 is silent (+1)", "more faults are counted")
	check.eq(View.job_text({ kind = "stm", target = "lg", version = "2.2.0", state = "failed", stage = "flash", error = "timeout", startedAt = "" }), "stm 2.2.0 failed at flash: timeout", "a failed job says where and why")
end

-- What a box allows now
do
	local roof = fixture.offline("fa-3", "Roof", 7200)
	for _, act in { "read-status", "send-command", "show-text-on-display", "list-wifi", "scan-wifi", "take-photo", "update-firmware" } do
		local refusal = View.refusal(roof, act, NOW)
		check.truthy(has(refusal, "Roof is offline since"), act .. " needs the board: " .. tostring(refusal))
		check.truthy(has(refusal, "(2 h ago)"), act .. " says since when")
	end
	for _, act in { "rename", "set-aliases", "set-board", "open-home-folder", "copy-id", "more-events" } do
		check.eq(View.refusal(roof, act, NOW), nil, act .. " works on an offline box")
	end
	local spare = fixture.offline("fa-4", "Spare", 0)
	spare.lastSeen = nil
	check.truthy(has(View.refusal(spare, "read-status", NOW), "never seen"), "a box never heard")

	local bench = fixture.box("fa-1", "Bench")
	check.eq(View.refusal(bench, "read-status", NOW), nil, "an online box reads its status")
	check.truthy(has(View.refusal(bench, "cancel-firmware-update", NOW), "No firmware update is running"), "nothing to cancel")
	check.truthy(has(View.refusal(bench, "take-photo", NOW), "only the arm box has a camera"), "no camera on a bus box")
	check.eq(View.refusal(fixture.box("fa-5", "Arm", { board = "arm" }), "take-photo", NOW), nil, "the arm box takes photos")

	local updating = fixture.box("fa-1", "Bench", {
		job = { kind = "esp", target = "esp32s3", version = "0.9.0", state = "running", stage = "upload", startedAt = fixture.iso(30) },
	})
	check.truthy(has(View.refusal(updating, "update-firmware", NOW), "already updating"), "one update at a time")
	check.eq(View.refusal(updating, "cancel-firmware-update", NOW), nil, "a running update can be cancelled")
	check.eq(View.allowed(roof, NOW)["read-status"], false, "allowed mirrors refusal")
	check.eq(View.allowed(roof, NOW)["rename"], true, "allowed mirrors refusal")
end

-- A box's details
do
	local bench = fixture.box("fa-1", "Bench", { aliases = { "desk" } })
	local function facts_at(now: number): { [string]: string }
		local out: { [string]: string } = {}
		for _, fact in View.facts(bench, now) do
			out[fact[1]] = fact[2]
		end
		return out
	end
	local facts = facts_at(NOW)
	check.eq(facts["Wi-Fi"], "workshop · -58 dBm · strong", "Wi-Fi name and signal")
	check.eq(facts["Address"], "192.0.2.17", "address")
	check.eq(facts["Up for"], "1 h", "uptime as the box last said it")
	check.eq(facts_at(NOW + 120)["Up for"], "1 h 2 min", "uptime runs on while the box is online")
	check.eq(facts["Boots"], "14", "boots")
	check.eq(facts["Last reset"], "software restart (ROM 1)", "reset reasons in words")
	check.eq(facts["Aliases"], "desk", "aliases")
	check.eq(View.stm(bench), "2.1.0 · board lg · good copy 2.0.9", "the STM32's state")
	check.eq(View.stm(fixture.box("fa-2", "Old", { info = {} })), nil, "old firmware reports no STM32 state")

	local faulty = fixture.box("fa-2", "Kitchen", { faults = { fixture.fault("F01", "The STM32 is silent", 600) } })
	local fault = View.fault_rows(faulty, NOW)[1]
	check.eq(fault.line, "F01 The STM32 is silent", "code and title")
	check.truthy(has(fault.note, "(10 min ago)") and has(fault.note, "3×") and has(fault.note, "no frame for 40 s"), "since, count and detail: " .. fault.note)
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
