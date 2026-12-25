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

export type Fact = { string }
export type Status = { text: string, tone: string? }
export type Part = { text: string, tone: string }

View.BOARDS = { "lg", "mhi", "toshiba", "rf", "vmi", "arm" }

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
-- A box in plain words

-- What each board kind is, in the words its home's README uses.
View.BOARD_NAMES = {
	lg = "Wired bus adapter",
	mhi = "VRF bus adapter A",
	toshiba = "VRF bus adapter B",
	rf = "RF board",
	vmi = "VRF gateway (XYE)",
	arm = "Arm and camera",
} :: { [string]: string }

--- The board in two letters, for a box's mark.
function View.board_mark(board: string?): string
	if not board then
		return "?"
	end
	return string.upper(string.sub(board, 1, 2))
end

--- What a box is doing: `off` (offline, whatever else is true), `fault`, `work` (a firmware update runs), `on`.
function View.mood(device: Device): string
	if not device.online then
		return "off"
	end
	local status = device.info and device.info.status
	if #device.faults > 0 or (type(status) == "table" and text_of(status.stmError) ~= nil) then
		return "fault"
	end
	if device.job and device.job.state == "running" then
		return "work"
	end
	return "on"
end

View.MOOD_TONE = { off = "muted", fault = "error", work = "accent", on = "success" } :: { [string]: string }

--- Wi-Fi strength in a word; "unknown" when the board did not say.
function View.signal_word(rssi: any): string
	if type(rssi) ~= "number" then
		return "unknown"
	end
	return if rssi >= -60 then "strong" elseif rssi >= -70 then "good" elseif rssi >= -80 then "weak" else "very weak"
end

--- The status line under a box's name, part by part: online or since when not, its software, its signal
--- while online, and its faults. `tone` is `success`, `error`, `warning` or `` (plain).
function View.status_line(device: Device, now: number): { Part }
	local info: { [string]: any } = device.info or {}
	local parts: { Part } = {}
	if device.online then
		table.insert(parts, { text = "Online", tone = "success" })
	elseif device.lastSeen then
		table.insert(parts, { text = "Offline, last seen " .. View.ago(device.lastSeen, now), tone = "warning" })
	else
		table.insert(parts, { text = "Offline, never seen", tone = "warning" })
	end
	if text_of(info.firmware) then
		table.insert(parts, { text = "Software " .. tostring(info.firmware), tone = "" })
	end
	if device.online and type(info.rssi) == "number" then
		local word = View.signal_word(info.rssi)
		table.insert(parts, { text = string.upper(string.sub(word, 1, 1)) .. string.sub(word, 2) .. " signal", tone = if info.rssi < -80 then "warning" else "" })
	end
	local first = device.faults[1]
	if not first then
		table.insert(parts, { text = "No faults", tone = "" })
	elseif #device.faults == 1 then
		table.insert(parts, { text = View.fault_line(first), tone = "error" })
	else
		table.insert(parts, { text = `{#device.faults} faults`, tone = "error" })
	end
	return parts
end

--- A box in one short line, for its row in the list.
function View.status_sentence(device: Device, now: number): string
	local info: { [string]: any } = device.info or {}
	if not device.online then
		local at = View.epoch(device.lastSeen)
		return if at then "Offline for " .. View.duration(now - at) else "Offline, never seen"
	end
	local job = device.job
	if job and job.state == "running" then
		return "Updating " .. View.job_text(job)
	end
	local first = device.faults[1]
	if first then
		return if #device.faults == 1 then View.fault_line(first) else `{#device.faults} faults`
	end
	local parts = { "Online" }
	if text_of(info.firmware) then
		table.insert(parts, tostring(info.firmware))
	end
	if type(info.rssi) == "number" then
		table.insert(parts, View.signal_word(info.rssi) .. " signal")
	end
	return table.concat(parts, " · ")
end

--- How long the box has been up: what it said when last heard, and the time since while it is online.
function View.uptime(device: Device, now: number): string?
	local info: { [string]: any } = device.info or {}
	if type(info.uptimeMs) ~= "number" then
		return nil
	end
	local seen = View.epoch(device.lastSeen)
	local since = if device.online and seen then math.max(0, now - seen) else 0
	return View.duration(info.uptimeMs / 1000 + since)
end

--- Why the board last reset, in words; nil when it did not say.
function View.reset_reason(device: Device): string?
	local info: { [string]: any } = device.info or {}
	if type(info.idfReset) ~= "number" then
		return nil
	end
	return IDF_RESET[info.idfReset] or `reason {info.idfReset}`
end

--- A fault's own line of facts: since when, how often, and what the board said about it.
function View.fault_meta(fault: Fault, now: number): string
	local notes: { string } = {}
	if fault.since then
		table.insert(notes, `since {View.clock(fault.since, now)} ({View.ago(fault.since, now)})`)
	end
	if type(fault.count) == "number" and fault.count > 1 then
		table.insert(notes, `{fault.count}×`)
	end
	return table.concat(notes, " · ")
end

---------------------------------------------------------------------------
-- Events

export type EventGroup = {
	name: string,
	title: string,
	detail: string,
	-- How many of the events read the same.
	count: number,
	-- The newest of them, and the oldest when there are several.
	at: string,
	first: string?,
	tone: string,
}

local EVENT_TITLES: { [string]: string } = {
	online = "Came online",
	offline = "Went offline",
	fault = "Fault",
	firmware = "Firmware update",
	restart = "The board restarted",
	stm_restarted = "The STM32 restarted",
	stm_recovery = "The STM32 app was put back",
	usb_host = "USB",
	label = "A key was labelled",
}
local EVENT_TONES: { [string]: string } = { online = "success", offline = "warning", fault = "error" }

-- An event's sentence without the box's name in front and what its title already says.
local function event_detail(event: Event, label: string): string
	local text = event.text
	if string.sub(text, 1, #label + 1) == label .. " " then
		text = string.sub(text, #label + 2)
	elseif string.sub(text, 1, #label + 2) == label .. ": " then
		text = string.sub(text, #label + 3)
	end
	for _, lead in { "is online: ", "is online.", "is offline: ", "is offline.", "fault ", "Fault " } do
		if string.sub(text, 1, #lead) == lead then
			text = string.sub(text, #lead + 1)
			break
		end
	end
	if text == event.name then
		return ""
	end
	return (string.gsub(text, "^%l", string.upper))
end

--- The newest events of a box as at most `max` lines, newest first: events that read the same are one
--- line with a count, so forty "is online" lines are one, also when "is offline" lines sit between them.
function View.group_events(events: { Event }, label: string, max: number): { EventGroup }
	local groups: { EventGroup } = {}
	local by_key: { [string]: EventGroup } = {}
	for _, event in events do
		local detail = event_detail(event, label)
		-- Coming and going repeat with other numbers each time; anything else repeats only word for word.
		local key = if event.name == "online" or event.name == "offline" then event.name else event.name .. "\0" .. detail
		local known = by_key[key]
		if known then
			known.count += 1
			known.first = event.at
		elseif #groups < max then
			local title = EVENT_TITLES[event.name]
			if not title then
				local words = string.gsub(event.name, "_", " ")
				title = string.gsub(words, "^%l", string.upper)
			end
			local group: EventGroup = {
				name = event.name,
				title = title,
				detail = detail,
				count = 1,
				at = event.at,
				tone = EVENT_TONES[event.name] or "muted",
			}
			by_key[key] = group
			table.insert(groups, group)
		end
	end
	return groups
end

---------------------------------------------------------------------------
-- Firmware

-- A version's numbers: `0.8.2` → {0, 8, 2}; what follows them (`-rc1`) does not count.
local function numbers(version: string): { number }
	local out: { number } = {}
	for part in string.gmatch(string.match(version, "^[vV]?([%d%.]+)") or "", "%d+") do
		table.insert(out, tonumber(part) :: number)
	end
	return out
end

--- Whether version `a` is newer than `b`. A version without numbers is never newer.
function View.newer(a: string?, b: string?): boolean
	local left, right = numbers(a or ""), numbers(b or "")
	if #left == 0 then
		return false
	elseif #right == 0 then
		return true
	end
	for i = 1, math.max(#left, #right) do
		local l, r = left[i] or 0, right[i] or 0
		if l ~= r then
			return l > r
		end
	end
	return false
end

export type Release = { kind: string, target: string, version: string, size: number, path: string }

--- The version of each firmware the box runs: `esp`, and `stm` when it has an STM32 that answers.
function View.running(device: Device): { [string]: string }
	local info: { [string]: any } = device.info or {}
	local out: { [string]: string } = {}
	if text_of(info.firmware) then
		out.esp = tostring(info.firmware)
	end
	local stm = info.stm
	local status = info.status
	if type(stm) == "table" and text_of(stm.version) then
		out.stm = tostring(stm.version)
	elseif type(status) == "table" and type(status.stm) == "table" and text_of(status.stm.version) then
		out.stm = tostring(status.stm.version)
	end
	return out
end

--- The releases that are newer than what the box runs, the newest of each kind first.
function View.updates(device: Device, releases: { Release }): { Release }
	local running = View.running(device)
	local best: { [string]: Release } = {}
	for _, release in releases do
		local now = running[release.kind]
		if (release.kind == "esp" or release.kind == "stm") and View.newer(release.version, now) then
			local known = best[release.kind]
			if not known or View.newer(release.version, known.version) then
				best[release.kind] = release
			end
		end
	end
	local out: { Release } = {}
	for _, kind in { "esp", "stm" } do
		if best[kind] then
			table.insert(out, best[kind])
		end
	end
	return out
end

---------------------------------------------------------------------------
-- Homes

--- A path with the user's home folder written `~`.
function View.short_path(path: string, home: string?): string
	if home and home ~= "" and #path > #home and string.lower(string.sub(path, 1, #home)) == string.lower(home) then
		local rest = string.sub(path, #home + 1)
		if string.find(rest, "^[/\\]") then
			return "~" .. rest
		end
	end
	return path
end

--- A file's `file://` address, for a link that opens it.
function View.file_url(path: string): string
	local slashed = string.gsub(path, "\\", "/")
	local encoded = string.gsub(slashed, "[^%w%-%._~/:]", function(char: string): string
		return string.format("%%%02X", string.byte(char))
	end)
	return if string.sub(encoded, 1, 1) == "/" then "file://" .. encoded else "file:///" .. encoded
end

--- A journal day (`2026-03-01`) for a person: Today, Yesterday, else the weekday and date.
function View.day_label(day: string, now: number): string
	if day == os.date("%Y-%m-%d", now) then
		return "Today"
	elseif day == os.date("%Y-%m-%d", now - 86400) then
		return "Yesterday"
	end
	local at = View.epoch(day .. "T12:00:00Z")
	return if at then os.date("!%a %d %b %Y", at) else day
end

export type Card = {
	id: string,
	title: string,
	medium: string?,
	brand: string?,
	model: string?,
	confidence: string,
	commands: number,
	verified: number,
	fields: number,
	examples: number,
	updatedAt: string,
}

--- How much of a protocol card is known, in a line: `bus · 4 of 6 commands verified · 3 fields`.
function View.card_line(card: Card): string
	local parts: { string } = {}
	if card.medium and card.medium ~= "" then
		table.insert(parts, card.medium)
	end
	if card.commands > 0 then
		table.insert(parts, `{card.verified} of {card.commands} commands verified`)
	else
		table.insert(parts, "no commands yet")
	end
	if card.fields > 0 then
		table.insert(parts, `{card.fields} {if card.fields == 1 then "field" else "fields"}`)
	end
	return table.concat(parts, " · ")
end

View.CONFIDENCE_TONE = { confirmed = "success", partial = "warning", guess = "muted" } :: { [string]: string }

---------------------------------------------------------------------------
-- The wire

export type TrafficLine = { at: string, kind: string, text: string }

-- What each kind of line is, in the few letters before it, and its tone.
View.TRAFFIC_MARK = {
	event = { "event", "muted" },
	tx = { "sent", "accent" },
	rx = { "reply", "" },
	error = { "error", "error" },
	["serial-rx"] = { "usb", "muted" },
	["serial-tx"] = { "usb out", "accent" },
	note = { "note", "muted" },
} :: { [string]: { string } }

--- The lines of the wire that hold `query` (ignoring case); all of them without one. At most the
--- newest `max`.
function View.traffic_shown(lines: { TrafficLine }, query: string, max: number): { TrafficLine }
	local want = string.lower(string.match(query, "^%s*(.-)%s*$") or "")
	local out: { TrafficLine } = {}
	for i = #lines, 1, -1 do
		local line = lines[i]
		if want == "" or string.find(string.lower(line.text), want, 1, true) or string.find(line.kind, want, 1, true) then
			table.insert(out, 1, line)
			if #out >= max then
				break
			end
		end
	end
	return out
end

--- The time of a line of the wire: the hour today, the date too on another day.
function View.stamp(iso: string, now: number): string
	local at = View.epoch(iso)
	if not at then
		return "?"
	end
	if os.date("%Y-%m-%d", at) == os.date("%Y-%m-%d", now) then
		return os.date("%H:%M:%S", at)
	end
	return os.date("%d %b %H:%M", at)
end

--- Why something that needs the board cannot be done now; nil while the box is online.
function View.offline_reason(device: Device, now: number): string?
	if device.online then
		return nil
	end
	local since = if device.lastSeen
		then `offline since {View.clock(device.lastSeen, now)} ({View.ago(device.lastSeen, now)})`
		else "offline and was never seen"
	return `{device.label} is {since}: this needs the board.`
end

--- The boxes whose name, alias, id or board holds `query` (ignoring case); all of them without one.
function View.filter(devices: { Device }, query: string): { Device }
	local want = string.lower(string.match(query, "^%s*(.-)%s*$") or "")
	if want == "" then
		return devices
	end
	local out: { Device } = {}
	for _, device in devices do
		local hay = { device.label, device.id, device.board or "" }
		for _, alias in device.aliases do
			table.insert(hay, alias)
		end
		for _, text in hay do
			if string.find(string.lower(text), want, 1, true) then
				table.insert(out, device)
				break
			end
		end
	end
	return out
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

--- The brokers as badges for the head: one that counts the connected ones, and one for each broker that
--- is not, with why in `title`.
function View.brokers(state: State): { { text: string, tone: string, title: string } }
	local out = {}
	local up = 0
	local names: { string } = {}
	for _, broker in state.brokers do
		if broker.state == "connected" then
			up += 1
			table.insert(names, `{broker.host}:{broker.port}`)
		end
	end
	if up > 0 then
		table.insert(out, {
			text = if up == #state.brokers then (if up == 1 then "Broker connected" else `{up} brokers connected`) else `{up} of {#state.brokers} brokers`,
			tone = "success",
			title = table.concat(names, ", "),
		})
	end
	for _, broker in state.brokers do
		if broker.state ~= "connected" then
			local name = string.match(broker.host, "^[^%.]+") or broker.host
			local why = if broker.error and broker.error ~= "" then ": " .. broker.error else ""
			table.insert(out, {
				text = `{name} {if broker.state == "connecting" then "connecting" else "down"}`,
				tone = if broker.state == "connecting" then "pending" else "warning",
				title = `{broker.host}:{broker.port} {broker.state}{why}`,
			})
		end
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
