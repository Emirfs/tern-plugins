--!strict
-- A bot's definition (`<data>/bots/<handle>/bot.json`): what makes one valid, and how it is written back so
-- the file stays readable (the same key order every time). No `tern` here.

local Def = {}

export type Check = { command: string, quiet: string?, every_minutes: number }
export type Schedule = { spec: string, prompt: string? }
export type Bot = {
	handle: string,
	name: string,
	job: string,
	instructions: string,
	cwd: string,
	model: string?,
	command: string?,
	enabled: boolean,
	paused: boolean,
	hours: "always" | "office",
	checks: { Check },
	schedules: { Schedule },
}

-- Key order of a written definition; keys the owner added follow, sorted.
local ORDER = {
	"handle",
	"name",
	"job",
	"instructions",
	"cwd",
	"model",
	"command",
	"enabled",
	"paused",
	"hours",
	"checks",
	"schedules",
	-- Inside a check and a schedule.
	"quiet",
	"every_minutes",
	"spec",
	"prompt",
}
local LISTS = { checks = true, schedules = true }
-- 31 days, as the longest schedule interval.
local MAX_EVERY_MINUTES = 31 * 24 * 60

--- Whether `text` can name a bot: its folder, and how other agents address it.
function Def.is_handle(text: string): boolean
	return #text <= 32 and string.match(text, "^[a-z0-9][a-z0-9%-]*$") ~= nil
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

--- The bot a decoded `bot.json` describes, or nil and what is wrong with it, in words for its owner.
--- `folder` is the name of the folder the file is in; `spec_problem` says why a schedule spec is none.
function Def.validate(raw: any, folder: string, spec_problem: (spec: string) -> string?): (Bot?, string?)
	if type(raw) ~= "table" or (is_list(raw) and #raw > 0) then
		return nil, "bot.json must be a JSON object."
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
	local name, job, instructions, cwd, model, command
	name, problem = text_field(raw, "name", false)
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

	local checks: { Check } = {}
	if raw.checks ~= nil and not is_list(raw.checks) then
		return nil, '"checks" must be a list.'
	end
	for i, item in raw.checks or {} do
		local where = `checks[{i}]`
		if type(item) ~= "table" then
			return nil, `{where} must be an object.`
		end
		if type(item.command) ~= "string" or string.match(item.command, "^%s*$") then
			return nil, `{where}.command must be the command line to run.`
		end
		if item.quiet ~= nil and type(item.quiet) ~= "string" then
			return nil, `{where}.quiet must be text (a regular expression).`
		end
		local every = item.every_minutes
		if type(every) ~= "number" or every < 1 or every > MAX_EVERY_MINUTES or every % 1 ~= 0 then
			return nil, `{where}.every_minutes must be a whole number of minutes, from 1 to {MAX_EVERY_MINUTES}.`
		end
		table.insert(checks, { command = item.command, quiet = item.quiet, every_minutes = every })
	end

	local schedules: { Schedule } = {}
	if raw.schedules ~= nil and not is_list(raw.schedules) then
		return nil, '"schedules" must be a list.'
	end
	for i, item in raw.schedules or {} do
		local where = `schedules[{i}]`
		if type(item) ~= "table" then
			return nil, `{where} must be an object.`
		end
		if type(item.spec) ~= "string" then
			return nil, `{where}.spec must say when it fires, e.g. daily 09:00.`
		end
		local why = spec_problem(item.spec)
		if why then
			return nil, `{where}.spec: {why}`
		end
		if item.prompt ~= nil and type(item.prompt) ~= "string" then
			return nil, `{where}.prompt must be text.`
		end
		table.insert(schedules, { spec = item.spec, prompt = item.prompt })
	end

	return {
		handle = handle,
		name = if name and not string.match(name, "^%s*$") then name else handle,
		job = job,
		instructions = instructions or "",
		cwd = cwd,
		model = if model ~= "" then model else nil,
		command = if command and not string.match(command, "^%s*$") then command else nil,
		enabled = enabled,
		paused = paused,
		hours = hours :: any,
		checks = checks,
		schedules = schedules,
	},
		nil
end

--- What "Bots: new bot" writes: off until its owner has said what it is for.
function Def.template(handle: string, name: string, cwd: string): { [string]: any }
	return {
		handle = handle,
		name = name,
		job = "Say here what this bot looks after and what it should do about it.",
		instructions = "",
		cwd = cwd,
		enabled = false,
		paused = false,
		hours = "always",
		checks = {},
		schedules = {},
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
