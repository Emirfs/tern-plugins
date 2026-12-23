--!strict
-- A bot's definition (`<data>/bots/<handle>/bot.json`): what makes one valid, how a version 1 file becomes a
-- version 2 one, and how it is written back so the file stays readable (the same key order every time).
-- No `tern` here.
--
-- Version 2 has one list, `routines`, where version 1 had `checks` and `schedules`: a routine says what to do,
-- when it starts (`at` a time, or `when` a check command reports something), whether the bot acts or only
-- tells the owner, and until when.

local Def = {}

Def.VERSION = 2

export type Trigger = { command: string, quiet: string?, every_minutes: number }
export type Routine = {
	id: string,
	-- The instruction, in the owner's words; empty for a routine that only says when.
	what: string,
	-- It starts at a time (a spec of `lib/cron`), or when a check command reports something.
	at: string?,
	when: Trigger?,
	does: "act" | "tell",
	-- The outcome that ends it; nil while the owner stops it by hand.
	until_: string?,
	paused: boolean,
}
-- A routine as the scheduler runs it: `routine` is its place in the bot's `routines`.
export type Check = { command: string, quiet: string?, every_minutes: number, id: string, routine: number, paused: boolean }
export type Schedule = { spec: string, prompt: string?, id: string, routine: number, paused: boolean }
export type Bot = {
	handle: string,
	name: string,
	role: string,
	job: string,
	instructions: string,
	cwd: string,
	model: string?,
	command: string?,
	enabled: boolean,
	paused: boolean,
	hours: "always" | "office",
	routines: { Routine },
	checks: { Check },
	schedules: { Schedule },
}

-- Key order of a written definition; keys the owner added follow, sorted.
local ORDER = {
	"version",
	"handle",
	"name",
	"role",
	"job",
	"instructions",
	"cwd",
	"model",
	"command",
	"enabled",
	"paused",
	"hours",
	"routines",
	"checks",
	"schedules",
	-- Inside a routine and its trigger (and a version 1 check or schedule).
	"id",
	"what",
	"at",
	"when",
	"does",
	"until",
	"quiet",
	"every_minutes",
	"spec",
	"prompt",
}
local LISTS = { routines = true, checks = true, schedules = true }
-- 31 days, as the longest schedule interval.
local MAX_EVERY_MINUTES = 31 * 24 * 60
Def.MAX_EVERY_MINUTES = MAX_EVERY_MINUTES

--- Whether `text` can name a bot: its folder, and how other agents address it.
function Def.is_handle(text: string): boolean
	return #text <= 32 and string.match(text, "^[a-z0-9][a-z0-9%-]*$") ~= nil
end

--- A handle made from a name ("Morning Brief" gives morning-brief), or "" when the name has nothing to keep.
function Def.slug(name: string): string
	local slug = string.lower(name)
	slug = string.gsub(slug, "[^a-z0-9]+", "-")
	slug = string.gsub(slug, "^%-+", "")
	slug = string.sub(slug, 1, 32)
	return (string.gsub(slug, "%-+$", ""))
end

local function is_list(value: any): boolean
	if type(value) ~= "table" then
		return false
	end
	local n = 0
	for _ in value do
		n += 1
	end
	return n == #value
end

local function blank(value: any): boolean
	return type(value) ~= "string" or string.match(value, "^%s*$") ~= nil
end

local function text_field(raw: any, key: string, required: boolean): (string?, string?)
	local value = raw[key]
	if value == nil then
		return nil, if required then `"{key}" is missing.` else nil
	end
	if type(value) ~= "string" then
		return nil, `"{key}" must be text.`
	end
	if required and string.match(value, "^%s*$") then
		return nil, `"{key}" is empty.`
	end
	return value, nil
end

local function flag(raw: any, key: string, default: boolean): (boolean, string?)
	local value = raw[key]
	if value == nil then
		return default, nil
	end
	if type(value) ~= "boolean" then
		return default, `"{key}" must be true or false.`
	end
	return value, nil
end

-- Why a check's fields are none; `where` names them in the file.
local function trigger_problem(item: any, where: string): string?
	if type(item.command) ~= "string" or string.match(item.command, "^%s*$") then
		return `{where}.command must be the command line to run.`
	end
	if item.quiet ~= nil and type(item.quiet) ~= "string" then
		return `{where}.quiet must be text (a regular expression).`
	end
	local every = item.every_minutes
	if type(every) ~= "number" or every < 1 or every > MAX_EVERY_MINUTES or every % 1 ~= 0 then
		return `{where}.every_minutes must be a whole number of minutes, from 1 to {MAX_EVERY_MINUTES}.`
	end
	return nil
end

-- What a version 1 file must hold in its two lists; nil when they are sound.
local function v1_problem(raw: any, spec_problem: (spec: string) -> string?): string?
	if raw.checks ~= nil and not is_list(raw.checks) then
		return '"checks" must be a list.'
	end
	for i, item in raw.checks or {} do
		local where = `checks[{i}]`
		if type(item) ~= "table" then
			return `{where} must be an object.`
		end
		local problem = trigger_problem(item, where)
		if problem then
			return problem
		end
	end
	if raw.schedules ~= nil and not is_list(raw.schedules) then
		return '"schedules" must be a list.'
	end
	for i, item in raw.schedules or {} do
		local where = `schedules[{i}]`
		if type(item) ~= "table" then
			return `{where} must be an object.`
		end
		if type(item.spec) ~= "string" then
			return `{where}.spec must say when it fires, e.g. daily 09:00.`
		end
		local why = spec_problem(item.spec)
		if why then
			return `{where}.spec: {why}`
		end
		if item.prompt ~= nil and type(item.prompt) ~= "string" then
			return `{where}.prompt must be text.`
		end
	end
	return nil
end

--- Whether a decoded `bot.json` is a version 1 file (it names no version, or 1).
function Def.is_v1(raw: any): boolean
	return type(raw) == "table" and (raw.version == nil or raw.version == 1)
end

--- A version 1 definition as a version 2 one: every check and every schedule becomes a routine, in that
--- order, and every other key stays as it is (also the ones the owner added). `raw` is not changed.
function Def.upgrade(raw: { [string]: any }): { [string]: any }
	local out: { [string]: any } = {}
	for key, value in raw do
		if key ~= "checks" and key ~= "schedules" then
			out[key] = value
		end
	end
	out.version = Def.VERSION
	local routines: { any } = {}
	local function add(routine: { [string]: any }, from: { [string]: any }, known: { string })
		-- Keys the owner added to a check or a schedule go along.
		for key, value in from do
			if not table.find(known, key) and routine[key] == nil then
				routine[key] = value
			end
		end
		routine.id = `r{#routines + 1}`
		table.insert(routines, routine)
	end
	for _, check in if is_list(raw.checks) then raw.checks else {} do
		if type(check) == "table" then
			local when = { command = check.command, quiet = check.quiet, every_minutes = check.every_minutes }
			add({ what = "", when = when, does = "act" }, check, { "command", "quiet", "every_minutes" })
		end
	end
	for _, schedule in if is_list(raw.schedules) then raw.schedules else {} do
		if type(schedule) == "table" then
			local what = if type(schedule.prompt) == "string" then schedule.prompt else ""
			add({ what = what, at = schedule.spec, does = "act" }, schedule, { "spec", "prompt" })
		end
	end
	out.routines = routines
	return out
end

--- One routine of a decoded definition, or nil and what is wrong with it. `where` names it in the file.
function Def.routine(item: any, where: string, spec_problem: (spec: string) -> string?): (Routine?, string?)
	if type(item) ~= "table" or (is_list(item) and #item > 0) then
		return nil, `{where} must be an object.`
	end
	if type(item.id) ~= "string" or not string.match(item.id, "^[a-z0-9][a-z0-9%-]*$") or #item.id > 32 then
		return nil, `{where}.id must be a short name of lowercase letters, digits and dashes.`
	end
	if item.what ~= nil and type(item.what) ~= "string" then
		return nil, `{where}.what must be text.`
	end
	local what: string = item.what or ""
	if (item.at == nil) == (item.when == nil) then
		return nil, `{where} needs either "at" (a time) or "when" (a check command), not both.`
	end
	local when: Trigger? = nil
	if item.at ~= nil then
		if type(item.at) ~= "string" then
			return nil, `{where}.at must say when it starts, e.g. daily 09:00.`
		end
		local why = spec_problem(item.at)
		if why then
			return nil, `{where}.at: {why}`
		end
	else
		if type(item.when) ~= "table" then
			return nil, `{where}.when must be an object with "command" and "every_minutes".`
		end
		local problem = trigger_problem(item.when, `{where}.when`)
		if problem then
			return nil, problem
		end
		when = { command = item.when.command, quiet = item.when.quiet, every_minutes = item.when.every_minutes }
	end
	local does = if item.does == nil then "act" else item.does
	if does ~= "act" and does ~= "tell" then
		return nil, `{where}.does is "act" or "tell".`
	end
	if item["until"] ~= nil and type(item["until"]) ~= "string" then
		return nil, `{where}.until must be text: the outcome that ends it.`
	end
	if item.paused ~= nil and type(item.paused) ~= "boolean" then
		return nil, `{where}.paused must be true or false.`
	end
	return {
		id = item.id,
		what = what,
		at = item.at,
		when = when,
		does = does :: any,
		until_ = if blank(item["until"]) then nil else item["until"],
		paused = item.paused == true,
	},
		nil
end

--- The bot a decoded `bot.json` describes, or nil and what is wrong with it, in words for its owner.
--- `folder` is the name of the folder the file is in; `spec_problem` says why a timing spec is none. A
--- version 1 file is read as what `Def.upgrade` makes of it, and its problems are named as the file has them.
function Def.validate(raw: any, folder: string, spec_problem: (spec: string) -> string?): (Bot?, string?)
	if type(raw) ~= "table" or (is_list(raw) and #raw > 0) then
		return nil, "bot.json must be a JSON object."
	end
	if raw.version ~= nil and raw.version ~= 1 and raw.version ~= Def.VERSION then
		return nil, `"version" is {tostring(raw.version)}; this plugin reads versions 1 and {Def.VERSION}.`
	end
	local handle, problem = text_field(raw, "handle", true)
	if not handle then
		return nil, problem
	end
	if not Def.is_handle(handle) then
		return nil, '"handle" is lowercase letters, digits and dashes (at most 32).'
	end
	if handle ~= folder then
		return nil, `"handle" is {handle}, but the file is in the folder {folder}: they must match.`
	end
	local name, role, job, instructions, cwd, model, command
	name, problem = text_field(raw, "name", false)
	if problem then
		return nil, problem
	end
	role, problem = text_field(raw, "role", false)
	if problem then
		return nil, problem
	end
	job, problem = text_field(raw, "job", true)
	if not job then
		return nil, problem
	end
	instructions, problem = text_field(raw, "instructions", false)
	if problem then
		return nil, problem
	end
	cwd, problem = text_field(raw, "cwd", true)
	if not cwd then
		return nil, problem
	end
	model, problem = text_field(raw, "model", false)
	if problem then
		return nil, problem
	end
	command, problem = text_field(raw, "command", false)
	if problem then
		return nil, problem
	end
	local enabled, paused
	enabled, problem = flag(raw, "enabled", true)
	if problem then
		return nil, problem
	end
	paused, problem = flag(raw, "paused", false)
	if problem then
		return nil, problem
	end
	local hours = if raw.hours == nil then "always" else raw.hours
	if hours ~= "always" and hours ~= "office" then
		return nil, '"hours" is "always" or "office".'
	end

	local listed: any = raw.routines
	if Def.is_v1(raw) then
		problem = v1_problem(raw, spec_problem)
		if problem then
			return nil, problem
		end
		listed = Def.upgrade(raw).routines
	elseif listed ~= nil and not is_list(listed) then
		return nil, '"routines" must be a list.'
	end
	local routines: { Routine } = {}
	local checks: { Check } = {}
	local schedules: { Schedule } = {}
	local ids: { [string]: boolean } = {}
	for i, item in listed or {} do
		local routine, why = Def.routine(item, `routines[{i}]`, spec_problem)
		if not routine then
			return nil, why
		end
		if ids[routine.id] then
			return nil, `routines[{i}].id is {routine.id}, as another routine's: each needs its own.`
		end
		ids[routine.id] = true
		table.insert(routines, routine)
		local when = routine.when
		if when then
			table.insert(checks, {
				command = when.command,
				quiet = when.quiet,
				every_minutes = when.every_minutes,
				id = routine.id,
				routine = i,
				paused = routine.paused,
			})
		else
			table.insert(schedules, {
				spec = routine.at :: string,
				prompt = if blank(routine.what) then nil else routine.what,
				id = routine.id,
				routine = i,
				paused = routine.paused,
			})
		end
	end

	return {
		handle = handle,
		name = if name and not string.match(name, "^%s*$") then name else handle,
		role = if role then (string.match(role, "^%s*(.-)%s*$") :: string) else "",
		job = job,
		instructions = instructions or "",
		cwd = cwd,
		model = if model ~= "" then model else nil,
		command = if command and not string.match(command, "^%s*$") then command else nil,
		enabled = enabled,
		paused = paused,
		hours = hours :: any,
		routines = routines,
		checks = checks,
		schedules = schedules,
	},
		nil
end

--- A routine as its JSON object.
function Def.routine_json(routine: Routine): { [string]: any }
	local out: { [string]: any } = { id = routine.id, what = routine.what, does = routine.does }
	if routine.when then
		out.when = { command = routine.when.command, quiet = routine.when.quiet, every_minutes = routine.when.every_minutes }
	else
		out.at = routine.at
	end
	if routine.until_ then
		out["until"] = routine.until_
	end
	if routine.paused then
		out.paused = true
	end
	return out
end

--- An id no routine in `listed` (decoded routines) has yet.
function Def.fresh_id(listed: { any }): string
	local taken: { [string]: boolean } = {}
	for _, item in listed do
		if type(item) == "table" and type(item.id) == "string" then
			taken[item.id] = true
		end
	end
	local n = #listed + 1
	while taken[`r{n}`] do
		n += 1
	end
	return `r{n}`
end

-- Where a new bot starts from: each brings a job and, for two of them, a routine.
export type Start = {
	id: string,
	label: string,
	about: string,
	name: string,
	role: string,
	job: string,
	routine: { [string]: any }?,
}

Def.STARTS = {
	{
		id = "assistant",
		label = "Personal assistant",
		about = "Tells you each weekday morning what needs you today.",
		name = "Assistant",
		role = "Personal assistant",
		job = "You are my personal assistant. Keep track of what needs me: my Jira cards, my boxes in the field and my pull requests, with the tools you have. Tell me what needs me today and what can wait. Ask before you change, send or close anything.",
		routine = {
			id = "r1",
			what = "Write the morning brief: what needs me today (my Jira cards, boxes with faults, pull requests that wait on me), then what can wait. A few lines each; say only what is new since yesterday.",
			at = "weekdays 09:00",
			does = "tell",
		},
	},
	{
		id = "watcher",
		label = "Watcher",
		about = "Looks at one thing with a command and comes to you when it reports something.",
		name = "Watcher",
		role = "Watches one thing",
		job = "Watch one thing for me. When your check command reports something, look at what it found, work out what it means and tell me what needs me.",
		routine = {
			id = "r1",
			what = "Look at what the command found and tell me what needs me.",
			when = { command = "", every_minutes = 15 },
			does = "tell",
		},
	},
	{
		id = "blank",
		label = "Blank",
		about = "A bot with a job and nothing else yet.",
		name = "",
		role = "",
		job = "",
	},
} :: { Start }

function Def.start(id: string): Start
	for _, start in Def.STARTS do
		if start.id == id then
			return start
		end
	end
	return Def.STARTS[#Def.STARTS]
end

--- What a new bot's file holds. `fields` are the form's: handle, name, role, job, instructions?, cwd, command?, and
--- `routine` (a decoded routine) when its starting point brings one.
function Def.template(fields: { [string]: any }): { [string]: any }
	return {
		version = Def.VERSION,
		handle = fields.handle,
		name = fields.name,
		role = fields.role or "",
		job = fields.job,
		instructions = fields.instructions or "",
		cwd = fields.cwd,
		command = if blank(fields.command) then nil else fields.command,
		enabled = true,
		paused = false,
		hours = "always",
		routines = if fields.routine then { fields.routine } else {},
	}
end

---------------------------------------------------------------------------
-- Writing.

local ESCAPES: { [string]: string } = {
	['"'] = '\\"',
	["\\"] = "\\\\",
	["\n"] = "\\n",
	["\r"] = "\\r",
	["\t"] = "\\t",
}

local function quote(text: string): string
	local escaped = string.gsub(text, '[%c"\\]', function(c: string): string
		return ESCAPES[c] or string.format("\\u%04x", string.byte(c))
	end)
	return '"' .. escaped .. '"'
end

local function rank(key: string): number
	return table.find(ORDER, key) or #ORDER + 1
end

local function write(value: any, indent: string, as_list: boolean): string
	local kind = type(value)
	if kind == "string" then
		return quote(value)
	elseif kind == "number" then
		return if value % 1 == 0 then string.format("%d", value) else tostring(value)
	elseif kind == "boolean" then
		return tostring(value)
	elseif kind ~= "table" then
		return "null"
	end
	local inner = indent .. "\t"
	if as_list or (#value > 0 and is_list(value)) then
		if #value == 0 then
			return "[]"
		end
		local items: { string } = {}
		for _, item in value do
			table.insert(items, inner .. write(item, inner, false))
		end
		return "[\n" .. table.concat(items, ",\n") .. "\n" .. indent .. "]"
	end
	local keys: { string } = {}
	for key in value do
		table.insert(keys, tostring(key))
	end
	if #keys == 0 then
		return "{}"
	end
	table.sort(keys, function(a: string, b: string): boolean
		local ra, rb = rank(a), rank(b)
		if ra ~= rb then
			return ra < rb
		end
		return a < b
	end)
	local members: { string } = {}
	for _, key in keys do
		table.insert(members, inner .. quote(key) .. ": " .. write(value[key], inner, LISTS[key] == true))
	end
	return "{\n" .. table.concat(members, ",\n") .. "\n" .. indent .. "}"
end

--- A definition as the JSON text of its file: indented, its keys in the order a person reads them.
function Def.encode(raw: { [string]: any }): string
	return write(raw, "", false) .. "\n"
end

return Def
