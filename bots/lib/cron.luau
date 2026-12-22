--!strict
-- Schedule timing: parses a schedule's `spec` and finds its next fire time in the machine's local time.
--
-- Accepted forms (case does not matter):
-- - `every 15 minutes`, `every minute`, `every 2 hours`, `every hour`: a fixed interval from the last fire;
-- - `daily 09:00` (also `every day at 09:00`, or just `09:00`);
-- - `weekdays 09:00`, `weekends 10:00`, `mon,wed,fri 18:30`, `mon-fri at 07:45`;
-- - `workdays 09:00-18:00`: weekdays at the first time and every five hours after it, before the second;
-- - a five-field cron line: minute hour day-of-month month day-of-week, with `*`, lists, ranges, steps and
--   month and day names (`0 9 * * 1-5`, `*/10 8-18 * * mon-fri`). As in classic cron, a line that limits
--   both the day of the month and the day of the week fires on days that match either.
--
-- Daylight saving: a time the clock skips fires when the clock jumps, and a time it passes twice fires only
-- the first time.
--
-- No `tern` and no `os` here: the caller hands in the clock, so the same code runs in Tern (local time) and
-- under lune's tests (any zone they make up).

local Cron = {}

--- How instants (epoch seconds) and local wall-clock fields turn into each other.
export type Clock = {
	fields: (at: number) -> { year: number, month: number, day: number, hour: number, min: number },
	time: (fields: { year: number, month: number, day: number, hour: number, min: number, sec: number }) -> number,
}

type Set = { [number]: boolean }
type Fields = {
	minute: Set,
	hour: Set,
	-- Index 1–31.
	day: Set,
	-- Index 1–12.
	month: Set,
	-- Index 0–6, Sunday 0.
	weekday: Set,
	-- Whether day-of-month and day-of-week were both limited: then either may match.
	either: boolean,
}

export type Spec = {
	kind: "interval" | "workdays" | "calendar",
	description: string,
	-- interval: seconds between fires.
	every: number?,
	-- workdays: minutes of the day.
	start: number?,
	finish: number?,
	fields: Fields?,
}

type Range = { name: string, min: number, max: number, names: { string }?, base: number? }

local MINUTE = 60
local HOUR = 60 * MINUTE
local DAY = 24 * HOUR
-- The longest a calendar spec may take to fire again before it is called impossible (Feb 29 on a Monday).
local SEARCH_YEARS = 30
-- Office hours: Monday to Friday, from the first hour up to the second.
Cron.OFFICE_FROM = 9
Cron.OFFICE_TO = 18

local MONTHS = { "jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec" }
local DAYS = { "sun", "mon", "tue", "wed", "thu", "fri", "sat" }
local DAY_NAMES = { "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday" }

local MINUTES: Range = { name = "minute", min = 0, max = 59 }
local HOURS: Range = { name = "hour", min = 0, max = 23 }
local MONTH_DAYS: Range = { name = "day of month", min = 1, max = 31 }
local MONTH_NAMES: Range = { name = "month", min = 1, max = 12, names = MONTHS, base = 1 }
-- 7 is Sunday too, as in most crons.
local WEEK_DAYS: Range = { name = "day of week", min = 0, max = 7, names = DAYS, base = 0 }

---------------------------------------------------------------------------
-- Wall-clock arithmetic: a local time as a number, its fields read as if it were UTC, so adding skips no hour.

local function wall(year: number, month: number, day: number, hour: number, minute: number): number
	year += (month - 1) // 12
	month = (month - 1) % 12 + 1
	local y = if month <= 2 then year - 1 else year
	local era = y // 400
	local yoe = y - era * 400
	local doy = (153 * (month + (if month > 2 then -3 else 9)) + 2) // 5
	local doe = yoe * 365 + yoe // 4 - yoe // 100 + doy
	local days = era * 146097 + doe - 719468 + (day - 1)
	return days * DAY + hour * HOUR + minute * MINUTE
end

--- year, month (1–12), day, hour, minute, weekday (0 Sunday) of a wall-clock number.
local function civil(at: number): (number, number, number, number, number, number)
	local days = at // DAY
	local rest = at % DAY
	local z = days + 719468
	local era = z // 146097
	local doe = z - era * 146097
	local yoe = (doe - doe // 1460 + doe // 36524 - doe // 146096) // 365
	local doy = doe - (365 * yoe + yoe // 4 - yoe // 100)
	local mp = (5 * doy + 2) // 153
	local day = doy - (153 * mp + 2) // 5 + 1
	local month = if mp < 10 then mp + 3 else mp - 9
	local year = yoe + era * 400 + (if month <= 2 then 1 else 0)
	return year, month, day, rest // HOUR, (rest % HOUR) // MINUTE, (days + 4) % 7
end

local function wall_of(at: number, clock: Clock): number
	local f = clock.fields(at)
	return wall(f.year, f.month, f.day, f.hour, f.min)
end

-- The instant a wall-clock time happens. A time the clock passes twice is its first occurrence; a time the
-- clock skips is the moment it jumps (the first instant after the gap).
local function instant_of(w: number, clock: Clock): number
	local year, month, day, hour, minute = civil(w)
	local at = clock.time({ year = year, month = month, day = day, hour = hour, min = minute, sec = 0 })
	if wall_of(at, clock) == w then
		-- Clocks go back by at most a few hours; take the earliest instant that shows this time.
		for back = 3 * HOUR, 15 * MINUTE, -15 * MINUTE do
			if wall_of(at - back, clock) == w then
				return at - back
			end
		end
		return at
	end
	-- Bounded: a clock that answers nonsense must not spin here.
	local steps = 0
	if wall_of(at, clock) < w then
		while wall_of(at, clock) < w and steps < 2 * 24 * 60 do
			at += MINUTE
			steps += 1
		end
	else
		while wall_of(at - MINUTE, clock) > w and steps < 2 * 24 * 60 do
			at -= MINUTE
			steps += 1
		end
	end
	return at
end

---------------------------------------------------------------------------
-- Parsing. Problems are raised as plain strings and caught in `Cron.parse`.

local function fail(message: string): never
	error(message, 0)
end

local function value(text: string, range: Range): number
	if range.names and string.match(text, "^%a+$") then
		local named = table.find(range.names, string.sub(text, 1, 3))
		if named then
			return named - 1 + (range.base or 0)
		end
	end
	if not string.match(text, "^%d+$") then
		fail(`"{text}" is not a valid {range.name}.`)
	end
	local number = tonumber(text) :: number
	if number < range.min or number > range.max then
		fail(`{range.name} {number} is outside {range.min}-{range.max}.`)
	end
	return number
end

-- One cron field (`*`, `5`, `1-5`, `*/15`, `mon-fri`, `1,15`) as a set of allowed values.
local function parse_field(text: string, range: Range): Set
	local allowed: Set = {}
	for _, item in string.split(text, ",") do
		local parts = string.split(item, "/")
		local base = parts[1]
		if #parts > 2 or base == "" then
			fail(`"{item}" is not a valid {range.name}.`)
		end
		local step = 1
		if parts[2] ~= nil then
			step = if string.match(parts[2], "^%d+$") then tonumber(parts[2]) :: number else 0
			if step < 1 then
				fail(`"{item}" has an invalid step.`)
			end
		end
		local from: number, to: number
		if base == "*" then
			from, to = range.min, range.max
		elseif string.find(base, "-", 1, true) then
			local ends = string.split(base, "-")
			from = value(ends[1], range)
			to = value(ends[2] or "", range)
			if to < from then
				fail(`The range "{base}" runs backwards.`)
			end
		else
			from = value(base, range)
			to = if parts[2] == nil then from else range.max
		end
		for v = from, to, step do
			allowed[v] = true
		end
	end
	return allowed
end

local function cron(minute: string, hour: string, day: string, month: string, weekday: string): Fields
	local days = parse_field(weekday, WEEK_DAYS)
	if days[7] then
		days[0] = true
		days[7] = nil
	end
	return {
		minute = parse_field(minute, MINUTES),
		hour = parse_field(hour, HOURS),
		day = parse_field(day, MONTH_DAYS),
		month = parse_field(month, MONTH_NAMES),
		weekday = days,
		either = string.sub(day, 1, 1) ~= "*" and string.sub(weekday, 1, 1) ~= "*",
	}
end

local function clock_time(text: string): (number, number)
	local h, m = string.match(text, "^(%d%d?):(%d%d)$")
	local hour, minute = tonumber(h), tonumber(m)
	if not hour or not minute or hour > 23 or minute > 59 then
		return fail(`"{text}" is not a time like 09:00.`)
	end
	return hour, minute
end

local function days_words(weekday: Set): string
	local on: { number } = {}
	for d = 0, 6 do
		if weekday[d] then
			table.insert(on, d)
		end
	end
	local key = table.concat(on, ",")
	if #on == 7 then
		return "Every day"
	elseif key == "1,2,3,4,5" then
		return "Weekdays"
	elseif key == "0,6" then
		return "Weekends"
	end
	local names: { string } = {}
	for _, d in on do
		table.insert(names, DAY_NAMES[d + 1])
	end
	return table.concat(names, ", ")
end

local INTERVAL_UNITS: { [string]: number } = {
	minute = MINUTE,
	minutes = MINUTE,
	min = MINUTE,
	mins = MINUTE,
	m = MINUTE,
	hour = HOUR,
	hours = HOUR,
	h = HOUR,
}

local function parse(spec: string): Spec
	local shown = string.match(spec, "^%s*(.-)%s*$") or ""
	local text = string.gsub(string.lower(shown), "%s+", " ")
	if text == "" then
		fail("Say when it fires, e.g. daily 09:00.")
	end

	if string.sub(text, 1, 9) == "workdays " then
		-- Vidar's spec ended in a time zone name; times are read in this machine's local time.
		local from, to = string.match(text, "^workdays (%d%d?:%d%d)%-(%d%d?:%d%d) ?%S*$")
		if not from or not to then
			return fail("Use workdays 09:00-18:00.")
		end
		local from_hour, from_minute = clock_time(from)
		local to_hour, to_minute = clock_time(to)
		local start, finish = from_hour * 60 + from_minute, to_hour * 60 + to_minute
		if start >= finish then
			fail("Working hours must end after they start on the same day.")
		end
		return {
			kind = "workdays",
			start = start,
			finish = finish,
			description = `Weekdays {from} to {to}, every five hours`,
		}
	end

	local count_text, unit = string.match(text, "^every (%d*) ?(%a+)$")
	local seconds = unit and INTERVAL_UNITS[unit]
	if count_text and seconds then
		local count = if count_text == "" then 1 else tonumber(count_text) :: number
		local every = count * seconds
		if count < 1 or every > 31 * DAY then
			fail("An interval must be between 1 minute and 31 days.")
		end
		local word = if seconds == HOUR then "hour" else "minute"
		return {
			kind = "interval",
			every = every,
			description = if count == 1 then `Every {word}` else `Every {count} {word}s`,
		}
	end

	local fields = string.split(text, " ")
	if #fields == 5 and not string.find(text, ":", 1, true) then
		return {
			kind = "calendar",
			fields = cron(fields[1], fields[2], fields[3], fields[4], fields[5]),
			description = `Cron {text}`,
		}
	end

	-- `[days] [at] HH:MM`
	local words: { string } = {}
	for _, word in fields do
		if word ~= "at" then
			table.insert(words, word)
		end
	end
	local last = words[#words] or ""
	local days = table.concat(words, " ", 1, #words - 1)
	local weekday: string? = nil
	if string.find(last, ":", 1, true) then
		if days == "" or days == "daily" or days == "every day" then
			weekday = "*"
		elseif days == "weekdays" then
			weekday = "1-5"
		elseif days == "weekends" then
			weekday = "0,6"
		elseif string.match(days, "^[a-z0-9, %-]+$") then
			weekday = string.gsub(days, "[ ,]+", ",")
		end
	end
	if weekday == nil then
		return fail(
			`"{shown}" is not a schedule. Try "every 15 minutes", "daily 09:00", "weekdays 09:00" or a cron line.`
		)
	end
	local hour, minute = clock_time(last)
	local calendar = cron(tostring(minute), tostring(hour), "*", "*", weekday)
	return {
		kind = "calendar",
		fields = calendar,
		description = string.format("%s at %02d:%02d", days_words(calendar.weekday), hour, minute),
	}
end

--- Parses a spec; nil and why, in words for whoever wrote it, when it is none.
function Cron.parse(spec: string): (Spec?, string?)
	local ok, result = pcall(parse, spec)
	if ok then
		return result, nil
	end
	return nil, tostring(result)
end

---------------------------------------------------------------------------
-- Next fire.

local function day_matches(fields: Fields, day: number, weekday: number): boolean
	local by_day = fields.day[day] == true
	local by_weekday = fields.weekday[weekday] == true
	if fields.either then
		return by_day or by_weekday
	end
	return by_day and by_weekday
end

local function next_calendar(fields: Fields, after: number, clock: Clock): number?
	local w = wall_of(after, clock) + MINUTE
	local limit = w + SEARCH_YEARS * 366 * DAY
	while w < limit do
		local year, month, day, hour, minute, weekday = civil(w)
		if not fields.month[month] then
			w = wall(year, month + 1, 1, 0, 0)
		elseif not day_matches(fields, day, weekday) then
			w = wall(year, month, day + 1, 0, 0)
		elseif not fields.hour[hour] then
			w = wall(year, month, day, hour + 1, 0)
		elseif not fields.minute[minute] then
			w += MINUTE
		else
			local at = instant_of(w, clock)
			if at > after then
				return at
			end
			w += MINUTE
		end
	end
	return nil
end

--- The first fire time strictly after `after` (epoch seconds); nil when a calendar spec never fires.
function Cron.next_fire(spec: Spec, after: number, clock: Clock): number?
	if spec.kind == "interval" then
		return after + (spec.every :: number)
	end
	if spec.kind == "workdays" then
		local today = wall_of(after, clock)
		today -= today % DAY
		for i = 0, 7 do
			local day = today + i * DAY
			local _, _, _, _, _, weekday = civil(day)
			if weekday >= 1 and weekday <= 5 then
				for minute = spec.start :: number, (spec.finish :: number) - 1, 300 do
					local w = day + minute * MINUTE
					local at = instant_of(w, clock)
					-- A time the clock skips that day is left out.
					if wall_of(at, clock) == w and at > after then
						return at
					end
				end
			end
		end
		return nil
	end
	return next_calendar(spec.fields :: Fields, after, clock)
end

--- When office hours (weekdays 09:00 up to 18:00, local time) begin next; nil while `at` is inside them.
function Cron.office_opens(at: number, clock: Clock): number?
	local year, month, day, hour, _, weekday = civil(wall_of(at, clock))
	local workday = weekday >= 1 and weekday <= 5
	if workday and hour >= Cron.OFFICE_FROM and hour < Cron.OFFICE_TO then
		return nil
	end
	-- The next weekday morning: today if it is a weekday before opening, else the next Monday to Friday.
	local days = if workday and hour < Cron.OFFICE_FROM then 0 else 1
	while ((weekday + days) % 7 == 0 or (weekday + days) % 7 == 6) and days < 7 do
		days += 1
	end
	return instant_of(wall(year, month, day + days, Cron.OFFICE_FROM, 0), clock)
end

return Cron
