--!strict
-- From the helper's `State` to what the pane, the status segment and Carly's context line say. Pure:
-- no `tern`, time comes in as an argument (`now`, seconds since 1970), so lune can test every word.

local View = {}

export type Fault = { code: string, name: string, title: string, since: string?, count: number?, detail: string? }
export type Job = {
	kind: string,
	target: string,
	version: string,
	state: string,
	stage: string,
	done: number?,
	total: number?,
	note: string?,
	startedAt: string,
	finishedAt: string?,
	error: string?,
}
export type Event = { name: string, at: string, text: string }
export type Device = {
	id: string,
	label: string,
	aliases: { string },
	board: string?,
	createdAt: string,
	online: boolean,
	lastSeen: string?,
	info: { [string]: any }?,
	faults: { Fault },
	job: Job?,
	home: string?,
	port: string?,
	events: { Event },
}
export type Broker = { host: string, port: number, state: string, error: string? }
export type State = {
	rev: number,
	brokers: { Broker },
	signingKey: boolean,
	releasesDir: string?,
	homesDir: string,
	devices: { Device },
}

export type Row = {
	id: string,
	online: boolean,
	label: string,
	board: string,
	firmware: string,
	signal: string,
	-- The signal is weak enough to explain trouble.
	weak: boolean,
	seen: string,
	faults: string,
	job: string,
	job_state: string?,
}
export type Fact = { string }
export type Status = { text: string, tone: string? }

-- The actions of a box, named as the row menu shows them ("read-status" reads "Read status").
export type Action = {
	id: string,
	key: string,
	label: string,
	-- It talks to the board, so the box must be online.
	board: boolean,
}

View.ACTIONS = {
	{ id = "read-status", key = "s", label = "Status", board = true },
	{ id = "send-command", key = "c", label = "Command", board = true },
	{ id = "show-text-on-display", key = "d", label = "Display", board = true },
	{ id = "list-wifi", key = "w", label = "Wi-Fi", board = true },
	{ id = "scan-wifi", key = "W", label = "Scan", board = true },
	{ id = "use-wifi-network", key = "u", label = "Use network", board = true },
	{ id = "forget-wifi-network", key = "U", label = "Forget network", board = true },
	{ id = "take-photo", key = "p", label = "Photo", board = true },
	{ id = "update-firmware", key = "f", label = "Firmware", board = true },
	{ id = "cancel-firmware-update", key = "x", label = "Cancel update", board = false },
	{ id = "rename", key = "n", label = "Rename", board = false },
	{ id = "set-aliases", key = "a", label = "Aliases", board = false },
	{ id = "set-board", key = "b", label = "Board", board = false },
	{ id = "open-home-folder", key = "o", label = "Home", board = false },
	{ id = "copy-id", key = "y", label = "Copy id", board = false },
	{ id = "more-events", key = "e", label = "More events", board = false },
	{ id = "remove-box", key = "delete", label = "Remove", board = false },
} :: { Action }

View.BOARDS = { "lg", "mhi", "toshiba", "rf", "arm" }

-- The OLED: 8 rows of 21 ASCII characters; rows 0-1 are the board's own header.
View.DISPLAY_FIRST_ROW = 2
View.DISPLAY_ROWS = 8
View.DISPLAY_COLUMNS = 21

-- ESP-IDF's `esp_reset_reason_t`, the reasons a board reports most.
local IDF_RESET: { [number]: string } = {
	[1] = "power on",
	[2] = "reset pin",
	[3] = "software restart",
	[4] = "crash",
	[5] = "interrupt watchdog",
	[6] = "task watchdog",
	[7] = "watchdog",
	[8] = "deep sleep",
	[9] = "brownout",
	[11] = "USB",
}

-- Letters the OLED's font lacks, folded as the board's firmware expects them.
local FOLD: { [string]: string } = {
	["ı"] = "i",
	["İ"] = "I",
	["ş"] = "s",
	["Ş"] = "S",
	["ğ"] = "g",
	["Ğ"] = "G",
	["ü"] = "u",
	["Ü"] = "U",
	["ö"] = "o",
	["Ö"] = "O",
	["ç"] = "c",
	["Ç"] = "C",
}

---------------------------------------------------------------------------
-- Time

-- Days from 1970-01-01 to a civil date (proleptic Gregorian).
local function days_from_civil(y: number, m: number, d: number): number
	local yy = if m <= 2 then y - 1 else y
	local era = yy // 400
	local yoe = yy - era * 400
	local doy = (153 * (if m > 2 then m - 3 else m + 9) + 2) // 5 + d - 1
	local doe = yoe * 365 + yoe // 4 - yoe // 100 + doy
	return era * 146097 + doe - 719468
end

--- Seconds since 1970 of an ISO 8601 time (`2026-03-01T10:20:30.123Z`, or with a `+03:00` offset); nil for anything else.
function View.epoch(iso: string?): number?
	if type(iso) ~= "string" then
		return nil
	end
	local y, mo, d, h, mi, s, rest = string.match(iso, "^(%d%d%d%d)-(%d%d)-(%d%d)[T ](%d%d):(%d%d):(%d%d)(.*)$")
	if not y then
		return nil
	end
	local t = days_from_civil(tonumber(y) :: number, tonumber(mo) :: number, tonumber(d) :: number) * 86400
		+ (tonumber(h) :: number) * 3600
		+ (tonumber(mi) :: number) * 60
		+ (tonumber(s) :: number)
	local sign, oh, om = string.match(rest :: string, "([+-])(%d%d):?(%d%d)$")
	if sign then
		local offset = (tonumber(oh) :: number) * 3600 + (tonumber(om) :: number) * 60
		t -= if sign == "+" then offset else -offset
	end
	return t
end

--- A length of time in its two largest units: `42 s`, `4 min 10 s`, `5 h 12 min`, `3 d 4 h`.
function View.duration(seconds: number): string
	local s = math.max(0, math.floor(seconds))
	if s < 60 then
		return `{s} s`
	elseif s < 3600 then
		local rest = s % 60
		return if rest == 0 then `{s // 60} min` else `{s // 60} min {rest} s`
	elseif s < 86400 then
		local rest = (s % 3600) // 60
		return if rest == 0 then `{s // 3600} h` else `{s // 3600} h {rest} min`
	end
	local rest = (s % 86400) // 3600
	return if rest == 0 then `{s // 86400} d` else `{s // 86400} d {rest} h`
end

--- How long ago `iso` was: `now`, `42 s ago`, `3 h 5 min ago`; `never` without a time.
function View.ago(iso: string?, now: number): string
	local at = View.epoch(iso)
	if not at then
		return "never"
	end
	local gone = now - at
	if gone < 1 then
		return "now"
	end
	return View.duration(gone) .. " ago"
end

--- A time on the local clock: the hour today, the date too on another day.
function View.clock(iso: string?, now: number): string
	local at = View.epoch(iso)
	if not at then
		return "?"
	end
	if os.date("%Y-%m-%d", at) == os.date("%Y-%m-%d", now) then
		return os.date("%H:%M:%S", at)
	end
	return os.date("%Y-%m-%d %H:%M", at)
end

---------------------------------------------------------------------------
-- Words for one box

local function text_of(v: any): string?
	if type(v) == "string" and v ~= "" then
		return v
	elseif type(v) == "number" then
		return tostring(v)
	end
	return nil
end

--- Wi-Fi strength: the number and a word; empty when the board did not say.
function View.signal(rssi: any): string
	if type(rssi) ~= "number" then
		return ""
	end
	local word = if rssi >= -60 then "strong" elseif rssi >= -70 then "good" elseif rssi >= -80 then "weak" else "very weak"
	return `{rssi} dBm · {word}`
end

--- A fault in one line: `F01 The STM32 is silent`.
function View.fault_line(fault: Fault): string
	local title = if fault.title ~= "" then fault.title else fault.name
	return if title ~= "" then fault.code .. " " .. title else fault.code
end

--- The active faults of a box in a table cell: the first one, and how many more.
function View.fault_summary(device: Device): string
	local first = device.faults[1]
	if not first then
		return ""
	end
	local more = #device.faults - 1
	return if more > 0 then `{View.fault_line(first)} (+{more})` else View.fault_line(first)
end

--- How far a firmware job is, 0-1; nil when the stage does not count.
function View.job_fraction(job: Job): number?
	if type(job.done) == "number" and type(job.total) == "number" and job.total > 0 then
		return math.clamp(job.done / job.total, 0, 1)
	end
	return nil
end

--- A firmware job in one line: `esp 1.4.2 · upload 42%`, `stm 2.0.1 failed at flash: timeout`.
function View.job_text(job: Job): string
	local what = `{job.kind} {job.version}`
	if job.state == "running" then
		local fraction = View.job_fraction(job)
		local stage = if fraction then `{job.stage} {math.floor(fraction * 100 + 0.5)}%` else job.stage
		return `{what} · {stage}`
	elseif job.state == "failed" then
		return `{what} failed at {job.stage}` .. (if job.error and job.error ~= "" then ": " .. job.error else "")
	end
	return `{what} installed`
end

--- One table row per box, in the state's order (by label).
function View.rows(state: State, now: number): { Row }
	local rows: { Row } = {}
	for _, device in state.devices do
		local info: { [string]: any } = device.info or {}
		local rssi = info.rssi
		table.insert(rows, {
			id = device.id,
			online = device.online,
			label = device.label,
			board = device.board or "",
			firmware = text_of(info.firmware) or "",
			signal = if device.online and type(rssi) == "number" then `{rssi} dBm` else "",
			weak = device.online and type(rssi) == "number" and rssi < -80,
			seen = View.ago(device.lastSeen, now),
			faults = View.fault_summary(device),
			job = if device.job then View.job_text(device.job) else "",
			job_state = if device.job then device.job.state else nil,
		})
	end
	return rows
end

--- The box named `name`: by id, then label, then alias, ignoring case. Nil when none or several match.
function View.find(state: State?, name: string?): Device?
	if not state or not name or name == "" then
		return nil
	end
	local want = string.lower(name)
	for _, device in state.devices do
		if device.id == name then
			return device
		end
	end
	local found: Device? = nil
	for _, device in state.devices do
		local hit = string.lower(device.label) == want or string.lower(device.id) == want
		for _, alias in device.aliases do
			hit = hit or string.lower(alias) == want
		end
		if hit then
			if found then
				return nil
			end
			found = device
		end
	end
	return found
end

---------------------------------------------------------------------------
-- What a box allows now

local ACTION: { [string]: Action } = {}
for _, action in View.ACTIONS do
	ACTION[action.id] = action
end

function View.action(id: string): Action?
	return ACTION[id]
end

--- Why `action` cannot run on `device` now, in one sentence for the pane; nil when it can.
function View.refusal(device: Device, action: string, now: number): string?
	local a = ACTION[action]
	if not a then
		return `"{action}" is not an action of a box.`
	end
	local running = device.job ~= nil and device.job.state == "running"
	if action == "cancel-firmware-update" then
		return if running then nil else `No firmware update is running on {device.label}.`
	end
	if a.board and not device.online then
		local since = if device.lastSeen
			then `offline since {View.clock(device.lastSeen, now)} ({View.ago(device.lastSeen, now)})`
			else "offline and was never seen"
		return `{device.label} is {since}: "{a.label}" needs the board.`
	end
	if action == "update-firmware" and running then
		return `{device.label} is already updating ({View.job_text(device.job :: Job)}).`
	end
	if action == "take-photo" and device.board ~= nil and device.board ~= "arm" then
		return `{device.label} is a {device.board} box: only the arm box has a camera.`
	end
	if action == "show-text-on-display" and device.board == "arm" then
		return `{device.label} is the arm box: it has no display.`
	end
	if action == "open-home-folder" and not device.home then
		return `{device.label} has no home folder yet.`
	end
	return nil
end

--- Which actions the box allows now: action id → true.
function View.allowed(device: Device, now: number): { [string]: boolean }
	local out: { [string]: boolean } = {}
	for _, action in View.ACTIONS do
		out[action.id] = View.refusal(device, action.id, now) == nil
	end
	return out
end

---------------------------------------------------------------------------
-- A box's details

-- A value as the board sent it, in one short piece of text.
local function shown(v: any, depth: number): string
	if type(v) == "table" then
		if depth >= 2 then
			return "…"
		end
		local parts: { string } = {}
		if #v > 0 then
			-- A list keeps the order the board gave it.
			for _, item in ipairs(v) do
				table.insert(parts, shown(item, depth + 1))
			end
			return table.concat(parts, ", ")
		end
		local keys: { string } = {}
		for k in v do
			table.insert(keys, tostring(k))
		end
		table.sort(keys)
		for _, k in keys do
			table.insert(parts, `{k}={shown(v[k], depth + 1)}`)
		end
		return table.concat(parts, " ")
	end
	return tostring(v)
end

--- A record the board sent as sorted `{key, value}` pairs.
function View.pairs_of(record: any): { Fact }
	local out: { Fact } = {}
	if type(record) ~= "table" then
		return out
	end
	local keys: { string } = {}
	for k in record do
		table.insert(keys, tostring(k))
	end
	table.sort(keys)
	for _, k in keys do
		table.insert(out, { k, shown(record[k], 0) })
	end
	return out
end

--- The facts of a box: firmware, Wi-Fi, address, uptime, boots and reset reasons, and where it lives.
function View.facts(device: Device, now: number): { Fact }
	local info: { [string]: any } = device.info or {}
	local facts: { Fact } = {
		{ "Id", device.id },
		{
			"State",
			if device.online
				then "online, heard " .. View.ago(device.lastSeen, now)
				elseif device.lastSeen then "offline, last seen " .. View.ago(device.lastSeen, now)
				else "offline, never seen",
		},
	}
	if #device.aliases > 0 then
		table.insert(facts, { "Aliases", table.concat(device.aliases, ", ") })
	end
	table.insert(facts, { "Board", device.board or "not set" })
	local update = if text_of(info.rolledBack)
		then ` (rolled back from {info.rolledBack})`
		elseif info.pendingVerify == true then " (new image not confirmed yet)"
		else ""
	table.insert(facts, { "Firmware", (text_of(info.firmware) or "unknown") .. update })
	local wifi = text_of(info.ssid)
	local signal = View.signal(info.rssi)
	if wifi or signal ~= "" then
		table.insert(facts, { "Wi-Fi", (wifi or "?") .. (if signal ~= "" then " · " .. signal else "") })
	end
	if text_of(info.ip) then
		table.insert(facts, { "Address", info.ip })
	end
	if type(info.uptimeMs) == "number" then
		-- The board said its uptime when it was last heard; an online box has run on since.
		local seen = View.epoch(device.lastSeen)
		local since = if device.online and seen then math.max(0, now - seen) else 0
		table.insert(facts, { "Up for", View.duration(info.uptimeMs / 1000 + since) })
	end
	if type(info.bootCount) == "number" then
		table.insert(facts, { "Boots", tostring(info.bootCount) })
	end
	if type(info.idfReset) == "number" then
		local reason = IDF_RESET[info.idfReset] or `reason {info.idfReset}`
		table.insert(facts, { "Last reset", if type(info.romReset) == "number" then `{reason} (ROM {info.romReset})` else reason })
	end
	if type(info.usbHost) == "boolean" then
		table.insert(facts, { "USB", if info.usbHost then "a computer is connected" else "no computer" })
	end
	if device.port then
		table.insert(facts, { "Serial port", device.port })
	end
	if device.home then
		table.insert(facts, { "Home", device.home })
	end
	return facts
end

--- The ESP's own view of its STM32 in one line; nil when the firmware reports none.
function View.stm(device: Device): string?
	local stm = device.info and device.info.stm
	if type(stm) ~= "table" then
		return nil
	end
	local state: string
	if type(stm.bootloader) == "table" then
		local reason = text_of(stm.bootloader.reason) or text_of(stm.bootloader.state)
		state = if reason then `in its bootloader ({reason})` else "in its bootloader"
	elseif stm.alive == true then
		state = text_of(stm.version) or "answers"
	else
		state = "silent"
	end
	local parts = { state, "board " .. (text_of(stm.board) or "not set") }
	if text_of(stm.good_version) then
		table.insert(parts, "good copy " .. tostring(stm.good_version))
	end
	if stm.watch == false then
		table.insert(parts, "watch off")
	end
	if text_of(stm.reset_cause) then
		table.insert(parts, "last reset: " .. tostring(stm.reset_cause))
	end
	return table.concat(parts, " · ")
end

--- Each active fault: its line, and since when, how often and the board's detail.
function View.fault_rows(device: Device, now: number): { { line: string, note: string } }
	local out = {}
	for _, fault in device.faults do
		local notes: { string } = {}
		if fault.since then
			table.insert(notes, `since {View.clock(fault.since, now)} ({View.ago(fault.since, now)})`)
		end
		if type(fault.count) == "number" then
			table.insert(notes, `{fault.count}×`)
		end
		if fault.detail and fault.detail ~= "" then
			table.insert(notes, fault.detail)
		end
		table.insert(out, { line = View.fault_line(fault), note = table.concat(notes, " · ") })
	end
	return out
end

--- Events as `{time, text}` lines, in the order given (newest first).
function View.event_rows(events: { Event }, now: number): { Fact }
	local out: { Fact } = {}
	for _, event in events do
		table.insert(out, { View.clock(event.at, now), if event.text ~= "" then event.text else event.name })
	end
	return out
end

--- The last status read: when, and what the ESP and the STM32 answered.
function View.status_read(device: Device, now: number): { at: string, esp: { Fact }, stm: { Fact }, stm_error: string? }?
	local status = device.info and device.info.status
	if type(status) ~= "table" then
		return nil
	end
	return {
		at = `{View.clock(status.at, now)} ({View.ago(status.at, now)})`,
		esp = View.pairs_of(status.esp),
		stm = View.pairs_of(status.stm),
		stm_error = text_of(status.stmError),
	}
end

--- A reply of the board as lines for the pane: a record's pairs, a list's items, or the value itself.
function View.reply_lines(data: any): { string }
	local lines: { string } = {}
	if type(data) ~= "table" then
		if data ~= nil then
			table.insert(lines, tostring(data))
		end
		return lines
	end
	if #data > 0 then
		for _, item in data do
			table.insert(lines, shown(item, 0))
		end
		return lines
	end
	local keys: { string } = {}
	for k in data do
		table.insert(keys, tostring(k))
	end
	table.sort(keys)
	for _, k in keys do
		local value = data[k]
		if type(value) == "table" and type(value[1]) == "table" then
			-- A list of records (networks, releases): one line each under its name.
			table.insert(lines, k .. ":")
			for _, item in value do
				table.insert(lines, "  " .. shown(item, 0))
			end
		elseif type(value) == "table" and #value == 0 and next(value) ~= nil then
			table.insert(lines, k .. ":")
			for _, pair in View.pairs_of(value) do
				table.insert(lines, "  " .. pair[1] .. ": " .. pair[2])
			end
		else
			table.insert(lines, k .. ": " .. shown(value, 0))
		end
	end
	return lines
end

---------------------------------------------------------------------------
-- What will be sent

--- The rows the OLED will show for what was typed: `|` separates rows; each is folded to the OLED's
--- ASCII and cut to its 21 columns. At most the 6 rows under the board's own header.
function View.display_lines(typed: string): { string }
	local lines: { string } = {}
	for part in string.gmatch(typed .. "|", "([^|]*)|") do
		local folded = part
		for from, to in FOLD do
			folded = string.gsub(folded, from, to)
		end
		folded = string.gsub(folded, "[^\32-\126]", "")
		folded = string.match(folded, "^%s*(.-)%s*$") or ""
		table.insert(lines, string.sub(folded, 1, View.DISPLAY_COLUMNS))
	end
	-- Rows typed empty at the end show nothing; empty rows between others stay.
	while #lines > 0 and lines[#lines] == "" do
		table.remove(lines)
	end
	while #lines > View.DISPLAY_ROWS - View.DISPLAY_FIRST_ROW do
		table.remove(lines)
	end
	return lines
end

--- A size in bytes for a person.
function View.size(bytes: any): string
	if type(bytes) ~= "number" then
		return ""
	elseif bytes < 1024 then
		return `{bytes} B`
	elseif bytes < 1024 * 1024 then
		return string.format("%.1f KiB", bytes / 1024)
	end
	return string.format("%.2f MiB", bytes / (1024 * 1024))
end

---------------------------------------------------------------------------
-- The whole fleet in a line

function View.counts(state: State): { total: number, online: number, faults: number }
	local online, faults = 0, 0
	for _, device in state.devices do
		if device.online then
			online += 1
		end
		faults += #device.faults
	end
	return { total = #state.devices, online = online, faults = faults }
end

--- The status segment: `Boxes 2/4 · 1 fault`. `problem` is why the helper does not answer, when it does not.
function View.status(state: State?, problem: string?): Status
	if not state then
		return if problem then { text = "Boxes: helper down", tone = "error" } else { text = "Boxes …", tone = "muted" }
	end
	local c = View.counts(state)
	if c.total == 0 then
		return { text = "Boxes: none", tone = "muted" }
	end
	local text = `Boxes {c.online}/{c.total}`
	if c.faults > 0 then
		text ..= ` · {c.faults} {if c.faults == 1 then "fault" else "faults"}`
	end
	if problem then
		return { text = text .. " · helper down", tone = "error" }
	end
	return { text = text, tone = if c.faults > 0 then "error" elseif c.online < c.total then "warning" else nil }
end

--- Brokers in a line: `broker.example.net connected · other.example.net connecting`.
function View.brokers(state: State): { { text: string, tone: string } }
	local out = {}
	for _, broker in state.brokers do
		local tone = if broker.state == "connected" then "success" elseif broker.state == "connecting" then "pending" else "error"
		local text = `{broker.host} {broker.state}`
		if broker.state ~= "connected" and broker.error and broker.error ~= "" then
			text ..= ": " .. broker.error
		end
		table.insert(out, { text = text, tone = tone })
	end
	return out
end

-- Cuts at a character boundary and marks the cut.
local function clip(text: string, max: number): string
	if #text <= max then
		return text
	end
	local cut = max - 3
	while cut > 0 and bit32.band(string.byte(text, cut + 1), 0xC0) == 0x80 do
		cut -= 1
	end
	return string.sub(text, 1, cut) .. "…"
end

--- Carly's context line (under 400 characters): the boxes that are offline or have faults, by name.
function View.context(state: State?, problem: string?, now: number): string?
	if not state then
		return if problem then clip("Boxes: the helper is not running (" .. problem .. ").", 390) else nil
	end
	local c = View.counts(state)
	if c.total == 0 then
		return nil
	end
	local offline: { string } = {}
	local faulty: { string } = {}
	for _, device in state.devices do
		if not device.online then
			local at = View.epoch(device.lastSeen)
			table.insert(offline, if at then `{device.label} ({View.duration(now - at)})` else `{device.label} (never seen)`)
		end
		if #device.faults > 0 then
			local codes: { string } = {}
			for _, fault in device.faults do
				table.insert(codes, fault.code)
			end
			table.insert(faulty, `{device.label} {table.concat(codes, "+")} {device.faults[1].title}`)
		end
	end
	local line = `Boxes (ESP boards): {c.online} of {c.total} online.`
	if #offline > 0 then
		line ..= " Offline: " .. table.concat(offline, ", ") .. "."
	end
	if #faulty > 0 then
		line ..= " Faults: " .. table.concat(faulty, "; ") .. "."
	end
	if #offline == 0 and #faulty == 0 then
		line ..= " No faults."
	end
	if problem then
		line ..= " The helper is not answering now."
	end
	return clip(line, 390)
end

return View
