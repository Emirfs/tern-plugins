--!strict
-- A routine in words: the sentence it reads as, and the routine a form's four answers (what, starts, does,
-- until) make. No `tern` here.

local Cron = require("./cron")
local Def = require("./def")

type Routine = Def.Routine

local Routine = {}

local function trim(text: string): string
	return string.match(text, "^%s*(.-)%s*$") or text
end

-- A text as the end of a sentence: one line, with a full stop when it ends in none.
local function close(text: string): string
	local line = trim((string.gsub(text, "%s+", " ")))
	if line == "" or string.match(line, "[%.!%?…:;]$") then
		return line
	end
	return line .. "."
end

--- How often, as it follows "every": "minute", "15 minutes", "2 hours", "day".
function Routine.interval(minutes: number): string
	local count, unit = minutes, "minute"
	if minutes % 1440 == 0 then
		count, unit = minutes // 1440, "day"
	elseif minutes % 60 == 0 then
		count, unit = minutes // 60, "hour"
	end
	return if count == 1 then unit else `{count} {unit}s`
end

--- When a routine starts, as the head of its sentence: "Weekdays at 09:00", or "When `gh pr checks 128`
--- reports something (looked at every 15 minutes)".
function Routine.starts(routine: Routine): string
	local when = routine.when
	if when then
		return `When \`{trim(when.command)}\` reports something (looked at every {Routine.interval(when.every_minutes)})`
	end
	local spec = Cron.parse(routine.at or "")
	return if spec then spec.description else (routine.at or "")
end

--- What it does once started, for a routine that says nothing itself.
function Routine.what(routine: Routine): string
	if not string.match(routine.what, "^%s*$") then
		return close(routine.what)
	elseif routine.when then
		return "Acts on what it printed."
	end
	return "Looks over its job and acts where something needs it."
end

--- What follows the instruction: that it only tells, and what ends it. "" for a routine that acts until it
--- is stopped.
function Routine.tail(routine: Routine): string
	local parts: { string } = {}
	if routine.does == "tell" then
		table.insert(parts, "Only tells you.")
	end
	if routine.until_ then
		table.insert(parts, "Until: " .. close(routine.until_))
	end
	return table.concat(parts, " ")
end

--- The routine as one sentence: "Weekdays at 09:00: Write the morning summary of open reviews."
function Routine.sentence(routine: Routine): string
	local tail = Routine.tail(routine)
	return `{Routine.starts(routine)}: {Routine.what(routine)}` .. (if tail ~= "" then " " .. tail else "")
end

-- What a form holds: every answer as the text its field shows.
export type Form = {
	what: string,
	-- "time" or "check".
	starts: string,
	at: string,
	command: string,
	every: string,
	quiet: string,
	-- "act" or "tell".
	does: string,
	-- "stop" (the owner stops it) or "outcome".
	ends: string,
	outcome: string,
}

--- An empty form, or one filled from a routine.
function Routine.form(routine: Routine?): Form
	if not routine then
		return {
			what = "",
			starts = "time",
			at = "weekdays 09:00",
			command = "",
			every = "15",
			quiet = "",
			does = "act",
			ends = "stop",
			outcome = "",
		}
	end
	local when = routine.when
	return {
		what = routine.what,
		starts = if when then "check" else "time",
		at = routine.at or "weekdays 09:00",
		command = if when then when.command else "",
		every = if when then tostring(when.every_minutes) else "15",
		quiet = if when and when.quiet then when.quiet else "",
		does = routine.does,
		ends = if routine.until_ then "outcome" else "stop",
		outcome = routine.until_ or "",
	}
end

--- The routine a form describes, as the JSON object its definition gets, or nil with the field that is wrong
--- and why. `id` is the routine's id; `paused` is kept from the routine a form changes.
function Routine.from_form(
	form: Form,
	id: string,
	paused: boolean,
	spec_problem: (spec: string) -> string?
): ({ [string]: any }?, string?, string?)
	local out: { [string]: any } = { id = id, what = trim(form.what), does = if form.does == "tell" then "tell" else "act" }
	if form.starts == "check" then
		local command = trim(form.command)
		if command == "" then
			return nil, "command", "Say which command looks."
		end
		local every = tonumber(trim(form.every))
		if not every or every < 1 or every > Def.MAX_EVERY_MINUTES or every % 1 ~= 0 then
			return nil, "every", `A whole number of minutes, from 1 to {Def.MAX_EVERY_MINUTES}.`
		end
		local quiet = trim(form.quiet)
		out.when = { command = command, every_minutes = every, quiet = if quiet ~= "" then quiet else nil }
	else
		local at = trim(form.at)
		if at == "" then
			return nil, "at", "Say when it starts, e.g. weekdays 09:00."
		end
		local why = spec_problem(at)
		if why then
			return nil, "at", why
		end
		if out.what == "" then
			return nil, "what", "Say what the bot should do then."
		end
		out.at = at
	end
	if form.ends == "outcome" then
		local outcome = trim(form.outcome)
		if outcome == "" then
			return nil, "outcome", "Say what ends it, or let it run until you stop it."
		end
		out["until"] = outcome
	end
	if paused then
		out.paused = true
	end
	return out, nil, nil
end

return Routine
