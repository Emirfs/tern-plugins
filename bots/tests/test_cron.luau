--!strict
-- The schedule grammar and its fire times, in a made-up zone three hours ahead of UTC (no daylight saving)
-- and in one that has it.

local check = require("./check")
local Cron = require("../lib/cron")

local OFFSET = 3 * 3600

-- Local time is UTC plus three hours.
local clock: Cron.Clock = {
	fields = function(at: number)
		local d: any = os.date("!*t", at + OFFSET)
		return { year = d.year, month = d.month, day = d.day, hour = d.hour, min = d.min }
	end,
	time = function(fields)
		return os.time(fields) - OFFSET
	end,
}

local function at(year: number, month: number, day: number, hour: number, min: number): number
	return os.time({ year = year, month = month, day = day, hour = hour, min = min, sec = 0 }) - OFFSET
end

local function spec(text: string): Cron.Spec
	local parsed, why = Cron.parse(text)
	if not parsed then
		error(`{text}: {why}`)
	end
	return parsed
end

local function next_fire(text: string, after: number): number?
	return Cron.next_fire(spec(text), after, clock)
end

-- 2026-01-05 is a Monday, 2026-01-09 a Friday.

-- Intervals count from the last fire.
check.eq(next_fire("every 15 minutes", at(2026, 1, 5, 23, 50)), at(2026, 1, 6, 0, 5), "every 15 minutes crosses midnight")
check.eq(next_fire("Every  Minute", at(2026, 1, 5, 10, 0)), at(2026, 1, 5, 10, 1), "every minute, whatever the case and spacing")
check.eq(next_fire("every 2 hours", at(2026, 1, 5, 10, 0)), at(2026, 1, 5, 12, 0), "every 2 hours")
check.eq(spec("every 15 minutes").description, "Every 15 minutes", "an interval describes itself")

-- A daily time: today while it is still ahead, tomorrow once it has passed, over midnight.
check.eq(next_fire("daily 09:00", at(2026, 1, 5, 8, 59)), at(2026, 1, 5, 9, 0), "daily, still ahead today")
check.eq(next_fire("daily 09:00", at(2026, 1, 5, 9, 0)), at(2026, 1, 6, 9, 0), "daily, strictly after the fire itself")
check.eq(next_fire("daily 09:00", at(2026, 1, 5, 23, 50)), at(2026, 1, 6, 9, 0), "daily, over midnight")
check.eq(next_fire("every day at 00:05", at(2026, 1, 31, 23, 59)), at(2026, 2, 1, 0, 5), "over the end of a month")
check.eq(next_fire("09:00", at(2026, 1, 5, 9, 30)), at(2026, 1, 6, 9, 0), "a bare time is daily")

-- Weekdays skip the weekend.
check.eq(next_fire("weekdays 09:00", at(2026, 1, 9, 8, 0)), at(2026, 1, 9, 9, 0), "weekdays, Friday morning")
check.eq(next_fire("weekdays 09:00", at(2026, 1, 9, 10, 0)), at(2026, 1, 12, 9, 0), "weekdays, Friday after nine goes to Monday")
check.eq(next_fire("weekdays 09:00", at(2026, 1, 10, 23, 59)), at(2026, 1, 12, 9, 0), "weekdays, from Saturday night")
check.eq(next_fire("weekends 10:00", at(2026, 1, 5, 12, 0)), at(2026, 1, 10, 10, 0), "weekends, from Monday")
check.eq(next_fire("mon,wed,fri 18:30", at(2026, 1, 5, 19, 0)), at(2026, 1, 7, 18, 30), "named days")
check.eq(next_fire("mon-fri at 07:45", at(2026, 1, 9, 7, 45)), at(2026, 1, 12, 7, 45), "a range of days with at")

-- Cron lines.
check.eq(next_fire("0 9 * * 1-5", at(2026, 1, 9, 9, 0)), at(2026, 1, 12, 9, 0), "a cron line for weekdays")
check.eq(next_fire("*/10 8-18 * * mon-fri", at(2026, 1, 5, 18, 50)), at(2026, 1, 6, 8, 0), "steps inside hours")
check.eq(next_fire("30 6 1 * *", at(2026, 1, 5, 0, 0)), at(2026, 2, 1, 6, 30), "the first of the month")
check.eq(next_fire("0 0 13 * fri", at(2026, 1, 5, 0, 0)), at(2026, 1, 9, 0, 0), "day of month or day of week: either")
check.eq(next_fire("0 0 30 2 *", at(2026, 1, 5, 0, 0)), nil, "a date that does not exist never fires")

-- Work slots: the first time and every five hours after it, on weekdays.
check.eq(next_fire("workdays 09:00-18:00", at(2026, 1, 9, 9, 0)), at(2026, 1, 9, 14, 0), "the second slot of a workday")
check.eq(next_fire("workdays 09:00-18:00 Europe/Istanbul", at(2026, 1, 9, 14, 0)), at(2026, 1, 12, 9, 0), "after the last slot on Friday")

-- What is no spec says why.
for text, why in
	{
		[""] = "Say when it fires",
		["sometimes"] = "is not a schedule",
		["every 0 minutes"] = "between 1 minute and 31 days",
		["daily 25:00"] = "is not a time",
		["61 * * * *"] = "outside 0-59",
		["weekdays"] = "is not a schedule",
		["5-1 * * * *"] = "runs backwards",
	} :: { [string]: string }
do
	local parsed, problem = Cron.parse(text)
	check.eq(parsed, nil, `"{text}" is no spec`)
	check.truthy(string.find(problem or "", why, 1, true), `"{text}" says why: {problem}`)
end

-- Office hours: weekdays from 09:00 up to 18:00.
check.eq(Cron.office_opens(at(2026, 1, 5, 9, 0), clock), nil, "open at nine on Monday")
check.eq(Cron.office_opens(at(2026, 1, 5, 17, 59), clock), nil, "open until six")
check.eq(Cron.office_opens(at(2026, 1, 5, 18, 0), clock), at(2026, 1, 6, 9, 0), "closed from six: opens tomorrow")
check.eq(Cron.office_opens(at(2026, 1, 5, 8, 59), clock), at(2026, 1, 5, 9, 0), "before nine: opens today")
check.eq(Cron.office_opens(at(2026, 1, 9, 20, 0), clock), at(2026, 1, 12, 9, 0), "Friday evening: opens Monday")
check.eq(Cron.office_opens(at(2026, 1, 11, 12, 0), clock), at(2026, 1, 12, 9, 0), "Sunday noon: opens Monday")

-- Daylight saving: a zone that goes from UTC+1 to UTC+2 at 01:00 UTC on 2026-03-29 (02:00 becomes 03:00)
-- and back at 01:00 UTC on 2026-10-25 (03:00 becomes 02:00).
local SPRING, AUTUMN = os.time({ year = 2026, month = 3, day = 29, hour = 1 }), os.time({ year = 2026, month = 10, day = 25, hour = 1 })
local function shift(instant: number): number
	return if instant >= SPRING and instant < AUTUMN then 7200 else 3600
end
local summer: Cron.Clock = {
	fields = function(instant: number)
		local d: any = os.date("!*t", instant + shift(instant))
		return { year = d.year, month = d.month, day = d.day, hour = d.hour, min = d.min }
	end,
	-- As Tern's os.time: a skipped time moves forward an hour, a repeated one is its first occurrence.
	time = function(fields)
		local wall = os.time(fields)
		for _, offset in { 7200, 3600 } do
			if shift(wall - offset) == offset then
				return wall - offset
			end
		end
		return wall - 3600
	end,
}
local jump = Cron.next_fire(spec("daily 02:30"), os.time({ year = 2026, month = 3, day = 28, hour = 12 }), summer)
check.eq(jump, SPRING, "a time the clock skips fires when the clock jumps")
local twice = Cron.next_fire(spec("daily 02:30"), os.time({ year = 2026, month = 10, day = 24, hour = 12 }), summer)
check.eq(twice, AUTUMN - 1800, "a time the clock passes twice fires the first time")
check.eq(
	Cron.next_fire(spec("daily 02:30"), twice :: number, summer),
	os.time({ year = 2026, month = 10, day = 26, hour = 1, min = 30 }),
	"and not again an hour later"
)
