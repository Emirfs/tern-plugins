--!strict
-- The scheduler and the `crew` block. Every two seconds: read the bots' definitions, take in wake files, what
-- the bots' tools left (`told/`, `requests/`) and what windows did with the wakes they took, fire the
-- routines that are due and start the checks that are due. A window half asks for work with a `poll` message;
-- exactly one window gets each wake.
--
-- The rules are in `lib/crew` (no I/O), the timing grammar in `lib/cron`, every word a bot reads in
-- `lib/text`, the pane's nodes in `lib/page`. This file owns the files, the timer and the processes, and is
-- the only writer of `state.json`, `bots.json` and each bot's `chat.jsonl` and `activity.jsonl`.
--
-- Keys of the block: up/down pick a bot, tab (or [ and ]) the view, enter writes or opens, n new bot, w wake,
-- p pause, s stop; each view's own keys are in its key legend.

local Crew = require("./lib/crew")
local Cron = require("./lib/cron")
local Def = require("./lib/def")
local Edit = require("./lib/edit")
local Form = require("./lib/form")
local Log = require("./lib/log")
local Page = require("./lib/page")
local Routine = require("./lib/routine")
local Text = require("./lib/text")

type Bot = Def.Bot
type BotState = Crew.BotState
type Entry = Log.Entry

local TICK_MS = 2000
-- check.py stops a command at 120 s; this only ends a check.py that hangs itself.
local CHECK_PROCESS_MS = 150 * 1000
local DEFINITION_BYTES = 256 * 1024
local WAKE_BYTES = 64 * 1024
local WAKE_CHARS = 16000
local LOG_BYTES = 4 * 1024 * 1024
-- What a bot says to the owner in one go, and the last words kept of a turn.
local SAID_CHARS = 12000
-- How much of an omp session file is read, how much of its end is looked at for the answer a turn ended with,
-- and how many polls that answer may be late.
local SESSION_BYTES = 256 * 1024 * 1024
local ANSWER_TAIL = 1024 * 1024
local ANSWER_POLLS = 3
-- A file that does not read as JSON may still be on its way: it gets this long before it is called broken.
local WAKE_SETTLE_S = 4
-- An answer to a tool's request nobody fetched is removed after this long.
local ANSWER_KEPT_S = 120
-- How long the list of an agent's MCP servers is believed.
local TOOLS_FRESH_S = 30

local SEP = if tern.runtime.os == "windows" then "\\" else "/"

local function join(...: string): string
	return table.concat({ ... }, SEP)
end

local DATA = tern.plugin.data
local BOTS_DIR = join(DATA, "bots")
-- Wake files from other programs: `{"v": 1, "id", "handle", "text", "from"?}`.
local WAKE_DIR = join(DATA, "wake")
-- What a window did with a delivery, one file each: `{"v": 1, "id", "result", "pane"?, "error"?}`.
local TAKEN_DIR = join(DATA, "taken")
-- What a bot's tools said: `{"v": 1, "id", "handle", "kind", "text", …}` (bots_mcp.py writes them).
local TOLD_DIR = join(DATA, "told")
-- A tool's request to change a routine, and this half's answer to it under the same name.
local REQUESTS_DIR = join(DATA, "requests")
local ANSWERS_DIR = join(DATA, "answers")
local STATE_FILE = join(DATA, "state.json")
local DIRECTORY_FILE = join(DATA, "bots.json")

local clock: Cron.Clock = {
	fields = function(at: number)
		local d: any = os.date("*t", at)
		return { year = d.year, month = d.month, day = d.day, hour = d.hour, min = d.min }
	end,
	time = function(fields)
		return os.time(fields :: any)
	end,
}

local function now(): number
	return os.time()
end

local function first_line(value: any): string
	return string.match(tostring(value), "^[^\r\n]*") or ""
end

local function trim(text: string): string
	return string.match(text, "^%s*(.-)%s*$") or text
end

local function blank(value: any): boolean
	return type(value) ~= "string" or string.match(value, "^%s*$") ~= nil
end

local function read_json(file: string, max_bytes: number): any
	local ok, value = pcall(function(): any
		return tern.json.decode(tern.fs.read(file, max_bytes))
	end)
	return if ok then value else nil
end

local function home(): string
	return tern.getenv("USERPROFILE") or tern.getenv("HOME") or ""
end

-- `~` as the agent launcher reads it.
local function expand(path: string): string
	if path == "~" or string.match(path, "^~[/\\]") then
		return home() .. string.sub(path, 2)
	end
	return path
end

local function iso(at: number?): string?
	return if at then os.date("!%Y-%m-%dT%H:%M:%SZ", at) :: string else nil
end

---------------------------------------------------------------------------
-- A data folder to start from (development): `TERN_BOTS_SEED` names a folder whose files are copied into an
-- empty data folder once, so a headless run has bots to show. In them `{{now-90}}` is the moment 90 seconds
-- ago and `{{now+600}}` the one in ten minutes (epoch seconds), and `{{iso-90}}` the same as a UTC time.
-- A seeded folder is for looking at: while the variable is set no wake is handed to a window and no check
-- command runs, so a scenario never starts an agent or a made-up command (a headless Tern would run both).

local LOOK_ONLY = not blank(tern.getenv("TERN_BOTS_SEED"))

local function seed()
	local from = tern.getenv("TERN_BOTS_SEED")
	if not from or from == "" then
		return
	end
	-- A relative path starts at the plugin's folder.
	if not string.match(from, "^[/\\]") and not string.match(from, "^%a:") then
		from = join(tern.plugin.dir, from)
	end
	local has, names = pcall(tern.fs.list, BOTS_DIR)
	if has and #names > 0 then
		return
	elseif not tern.fs.exists(from) then
		tern.log.warn("bots: TERN_BOTS_SEED names no folder", from)
		return
	end
	local t = now()
	local function copy(source: string, target: string)
		local is_dir, entries = pcall(tern.fs.list, source)
		if is_dir then
			tern.fs.mkdir(target)
			for _, name in entries do
				copy(join(source, name), join(target, name))
			end
			return
		end
		local text = tern.fs.read(source, LOG_BYTES)
		text = string.gsub(text, "{{now([%+%-]?%d*)}}", function(offset: string): string
			return string.format("%d", t + (tonumber(offset) or 0))
		end)
		text = string.gsub(text, "{{iso([%+%-]?%d*)}}", function(offset: string): string
			return iso(t + (tonumber(offset) or 0)) :: string
		end)
		tern.fs.write(target, text)
	end
	local ok, err = pcall(copy :: any, from, DATA)
	if not ok then
		tern.log.warn("bots: cannot copy the seed folder", first_line(err))
	end
end

---------------------------------------------------------------------------
-- What is known

seed()
local state = Crew.load(read_json(STATE_FILE, 8 * 1024 * 1024), now())
-- Folders under `bots/` that hold a bot.json, sorted.
local order: { string } = {}
-- bot.json as last read, by folder: a definition is looked at again only when its text changed.
local sources: { [string]: string } = {}
-- Definitions that read well, and why the others do not.
local parsed: { [string]: Bot } = {}
local broken: { [string]: string } = {}
-- A check whose "nothing new" pattern check.py refused, until the definition changes.
local refused: { [string]: string } = {}
-- The bots that run, and the problem of each one that does not.
local bots: { [string]: Bot } = {}
local problems: { [string]: string } = {}
-- What each definition calls its bot, as far as its file reads: a broken one still has a name to show.
local called: { [string]: string } = {}
-- The folder each definition names (`~` expanded), also one that does not validate.
local folders: { [string]: string } = {}
-- Each bot's conversation and activity, read once and written by this half alone.
local chats: { [string]: { Entry } } = {}
local activity: { [string]: { Entry } } = {}

type Pane = Page.Pane & { cx: BlockCx, sent_focus: string?, to_end: boolean? }
local panes: { [number]: Pane } = {}
local notes: { [string]: Page.Notes } = {}

local function selected_of(pane: Pane): string?
	if pane.selected and sources[pane.selected] then
		return pane.selected
	end
	return order[1]
end

local function spec_problem(spec: string): string?
	local parsed_spec, why = Cron.parse(spec)
	if not parsed_spec then
		return why
	end
	if not Cron.next_fire(parsed_spec, now(), clock) then
		return `"{spec}" never fires.`
	end
	return nil
end

---------------------------------------------------------------------------
-- What is written

local written: { [string]: string } = {}

local function put(file: string, text: string)
	if written[file] == text then
		return
	end
	local ok, err = pcall(tern.fs.write :: any, file, text)
	if ok then
		written[file] = text
	else
		tern.log.warn("bots: cannot write", file, first_line(err))
	end
end

local function persist()
	local live = state.live
	state.live = nil :: any
	local ok, text = pcall(tern.json.encode, state, true)
	state.live = live
	if ok then
		put(STATE_FILE, text)
	else
		tern.log.warn("bots: cannot encode the state", first_line(text))
	end
end

local function read_log(handle: string, name: string): { Entry }
	local ok, text = pcall(tern.fs.read, join(BOTS_DIR, handle, name), LOG_BYTES)
	return if ok then Log.parse(text, tern.json.decode) else {}
end

local function encode_line(value: any): string
	return tern.json.encode(value)
end

--- Adds an entry to the bot's conversation.
local function chat_add(handle: string, entry: Entry)
	local entries = chats[handle]
	if not entries then
		return
	end
	Log.add(entries, entry, Log.CHAT_KEPT)
	put(join(BOTS_DIR, handle, "chat.jsonl"), Log.encode(entries, encode_line))
	for _, pane in panes do
		if selected_of(pane) == handle then
			pane.to_end = true
		end
	end
end

--- Adds an entry to the bot's activity.
local function act_add(handle: string, kind: string, text: string, detail: string?, at: number?)
	local entries = activity[handle]
	if not entries then
		return
	end
	Log.add(entries, { at = at or now(), kind = kind, text = text, detail = detail }, Log.ACTIVITY_KEPT)
	put(join(BOTS_DIR, handle, "activity.jsonl"), Log.encode(entries, encode_line))
end

-- Reads the definitions. One that does not validate is kept out of `bots` with its problem. A version 1 file
-- that validates is written back as version 2 once, in place; what it was stays beside it as `bot.v1.json`.
local function scan(t: number)
	local ok, names = pcall(tern.fs.list, BOTS_DIR)
	if not ok then
		return
	end
	local found: { [string]: boolean } = {}
	order = {}
	for _, name in names do
		local file = join(BOTS_DIR, name, "bot.json")
		if tern.fs.exists(file) then
			found[name] = true
			table.insert(order, name)
			if not chats[name] then
				chats[name], activity[name] = read_log(name, "chat.jsonl"), read_log(name, "activity.jsonl")
			end
			local read, text = pcall(tern.fs.read, file, DEFINITION_BYTES)
			if not read then
				sources[name], parsed[name], folders[name] = "", nil, nil
				broken[name] = "bot.json cannot be read: " .. first_line(text)
			elseif text ~= sources[name] then
				sources[name], refused[name] = text, nil
				local decoded, raw = pcall(tern.json.decode, text)
				local bot: Bot?, problem: string? = nil, nil
				called[name] = if decoded and type(raw) == "table" and not blank(raw.name) then raw.name else nil
				folders[name] = (
					if decoded and type(raw) == "table" and type(raw.cwd) == "string" and not blank(raw.cwd)
						then expand(trim(raw.cwd))
						else nil
				) :: string
				if decoded then
					bot, problem = Def.validate(raw, name, spec_problem)
				else
					problem = "bot.json is not valid JSON: " .. first_line(raw)
				end
				if bot and Def.is_v1(raw) then
					local upgraded = Def.encode(Def.upgrade(raw))
					local kept = pcall(tern.fs.write :: any, join(BOTS_DIR, name, "bot.v1.json"), text)
					if kept and pcall(tern.fs.write :: any, file, upgraded) then
						sources[name] = upgraded
					end
				end
				parsed[name], broken[name] = bot :: Bot, problem :: string
				if bot then
					Crew.sync(state, bot, t, clock)
				end
			end
			local bot = parsed[name]
			local problem: string? = broken[name] or refused[name]
			if bot and not problem and not tern.fs.exists(expand(bot.cwd)) then
				problem = `Its folder {bot.cwd} does not exist.`
			end
			bots[name], problems[name] = (if problem then nil else bot) :: Bot, problem :: string
		end
	end
	for name in sources do
		if not found[name] then
			sources[name], parsed[name], broken[name], refused[name] = nil, nil, nil, nil
			bots[name], problems[name], notes[name], called[name], folders[name] = nil, nil, nil, nil, nil
			chats[name], activity[name] = nil, nil
			state.bots[name] = nil
		end
	end
end

local function lessons_of(handle: string): { Text.Lesson }
	local raw = read_json(join(BOTS_DIR, handle, "lessons.json"), 1024 * 1024)
	local out: { Text.Lesson } = {}
	if type(raw) == "table" and type(raw.lessons) == "table" then
		for _, lesson in raw.lessons do
			if type(lesson) == "table" and type(lesson.id) == "string" and type(lesson.text) == "string" then
				table.insert(out, { id = lesson.id, text = lesson.text, at = lesson.at })
			end
		end
	end
	return out
end

local function recipes_of(handle: string): { Text.Recipe }
	local dir = join(BOTS_DIR, handle, "skills")
	local out: { Text.Recipe } = {}
	local ok, names = pcall(tern.fs.list, dir)
	if not ok then
		return out
	end
	for _, file in names do
		local name = string.match(file, "^(.+)%.md$")
		if name then
			local read, text = pcall(tern.fs.read, join(dir, file), DEFINITION_BYTES)
			local counts = read_json(join(dir, name .. ".json"), 4096)
			table.insert(out, {
				name = name,
				description = if read then string.match(text, '\ndescription:%s*"?(.-)"?\r?\n') or "" else "",
				uses = if type(counts) == "table" and type(counts.uses) == "number" then counts.uses else 0,
				successes = if type(counts) == "table" and type(counts.successes) == "number"
					then counts.successes
					else 0,
			})
		end
	end
	return out
end

local function read_notes()
	for _, handle in order do
		notes[handle] = { lessons = lessons_of(handle), recipes = recipes_of(handle) }
	end
end

local function summary(t: number): string
	local counts: { [string]: number } = {}
	for _, handle in order do
		local label = Crew.status(state, handle, bots[handle], t, clock)
		counts[label] = (counts[label] or 0) + 1
	end
	local parts: { string } = {}
	for _, label in
		{
			"needs you",
			"working",
			"waiting its turn",
			"waiting for a window",
			"checking",
			"idle",
			"outside hours",
			"paused",
			"off",
		}
	do
		if counts[label] then
			table.insert(parts, `{counts[label]} {label}`)
		end
	end
	return if #parts > 0 then "Bots " .. table.concat(parts, " · ") else ""
end

-- One bot as other programs read it in `bots.json` and Carly in `bots()`: who it is, where it works, what
-- it does right now and the question it waits on. A bot whose definition does not validate is listed too,
-- with its problem; it has no switches and no job, and its folder only when the file names one.
local function entry(handle: string, t: number): { [string]: any }
	local bot, bs = bots[handle], Crew.of(state, handle)
	local status = (Crew.status(state, handle, bot, t, clock))
	local ask = Log.open_asks(chats[handle] or {})[1]
	local since = if bs.turn then bs.turn.at elseif bs.out then bs.out.at else t
	return {
		handle = handle,
		name = if bot then bot.name else handle,
		role = if bot and bot.role ~= "" then bot.role else nil,
		folder = folders[handle],
		enabled = if bot then bot.enabled else nil,
		paused = if bot then bot.paused or state.paused else nil,
		state = status,
		problem = problems[handle] or Crew.held(state, handle, t),
		job = if bot then bot.job else nil,
		next = iso(Crew.next_at(bs)),
		quiet_at = iso(bs.quietAt),
		last_wake = if bs.wake then { at = iso(bs.wake.at), trigger = bs.wake.trigger } else nil,
		waiting = #bs.pending,
		pane = bs.pane,
		ask = if ask and ask.id
			then {
				id = ask.id,
				text = ask.text,
				choices = if ask.choices and #ask.choices > 0 then tern.json.array(ask.choices) else nil,
				at = iso(ask.at),
			}
			else nil,
		working_since = if status == "working" then iso(since) else nil,
	}
end

local function listing(t: number): any
	local out = {}
	for _, handle in order do
		table.insert(out, entry(handle, t))
	end
	return tern.json.array(out)
end

-- Writes what changed and shows it.
local function commit()
	persist()
	put(DIRECTORY_FILE, tern.json.encode({ v = 1, bots = listing(now()) }, true))
	for _, pane in panes do
		pcall(function()
			pane.cx:render()
		end)
	end
end

-- The routine a wake came from, as its sentence.
local function routine_words(handle: string, id: string?): string?
	local bot = parsed[handle]
	if bot then
		for _, routine in bot.routines do
			if routine.id == id then
				return Routine.sentence(routine)
			end
		end
	end
	return nil
end

---------------------------------------------------------------------------
-- Checks

local function python(): string
	return tern.getenv("TERN_BOTS_PYTHON") or (if SEP == "\\" then "python" else "python3")
end

-- The last line check.py printed is its answer.
local function check_answer(stdout: string): any
	local last = ""
	for line in string.gmatch(stdout, "[^\r\n]+") do
		last = line
	end
	local ok, reply = pcall(tern.json.decode, last)
	return if ok and type(reply) == "table" then reply else nil
end

-- A check run ended: `tag` is `<handle>#<index>#<started>`, so an answer that outlived a reload (it comes
-- as `process_exit`) still finds its check, and one nobody waits for any more is dropped.
local function check_ended(tag: string, reply: any, failure: string?)
	local handle, index_text, at_text = string.match(tag, "^(.+)#(%d+)#(%d+)$")
	local index, at = tonumber(index_text), tonumber(at_text)
	if not handle or not index or not at or not Crew.is_checking(state, handle, index, at) then
		return
	end
	local bot = bots[handle]
	local cs = Crew.of(state, handle).checks[index]
	local failed_before = cs and cs.failure
	if not bot then
		Crew.check_dropped(state, handle, index)
	elseif reply and type(reply.problem) == "string" then
		-- Its "nothing new" pattern is no regular expression: the command did not run, and will not.
		local check = bot.checks[index]
		refused[handle] = `routines[{if check then check.routine else index}].when.quiet: {reply.problem}`
		Crew.check_dropped(state, handle, index)
		scan(now())
	elseif reply and type(reply.text) == "string" then
		local result = { quiet = reply.quiet == true, failed = reply.failed == true, text = reply.text }
		Crew.check_done(state, bot, index, result, now())
	else
		local text = "The check command could not run: " .. (failure or "check.py gave no answer.")
		Crew.check_done(state, bot, index, { quiet = false, failed = true, text = text }, now())
	end
	-- A failure is written down once, not every time it repeats.
	if cs and cs.failure and cs.failure ~= failed_before then
		act_add(handle, "failure", `Its check \`{cs.command}\` failed`, Text.clip(cs.failure, 300))
	end
	commit()
end

local function run_check(bot: Bot, index: number, t: number)
	local check = bot.checks[index]
	local tag = `{bot.handle}#{index}#{t}`
	local request = tern.json.encode({ command = check.command, quiet = check.quiet, tag = tag })
	local ok, err = pcall(function()
		tern.process.run({ python(), "-B", join(tern.plugin.dir, "check.py") }, {
			cwd = expand(bot.cwd),
			stdin = request,
			timeout_ms = CHECK_PROCESS_MS,
			env = { PYTHONIOENCODING = "utf-8" },
		}, function(result: ProcessResult)
			local reply = check_answer(result.stdout)
			local failure: string? = nil
			if not reply then
				failure = if result.timed_out
					then "check.py did not answer in time."
					else `check.py ended with exit code {result.status}. {first_line(result.stderr)}`
			end
			check_ended(tag, reply, failure)
		end)
	end)
	if not ok then
		check_ended(tag, nil, first_line(err))
	end
end

local function start_due_checks(t: number)
	if LOOK_ONLY then
		return
	end
	for _, handle in order do
		local bot = bots[handle]
		if bot then
			local index = Crew.next_check(state, bot, t, clock)
			if index then
				run_check(bot, index, t)
			end
		end
	end
end

---------------------------------------------------------------------------
-- Writing to a bot, making one

-- The owner writes to a bot (in the pane's message box, through Carly, or from another program with a wake
-- file that says `owner`): the words go into its conversation and wake it. With `ask` they answer that
-- question of the bot's.
local function wake(handle: any, text: any, t: number, ask: Entry?): any
	if type(handle) ~= "string" or sources[handle] == nil then
		return { error = `There is no bot @{first_line(handle)}.` }
	elseif blank(text) then
		return { error = "Say what the bot should do." }
	end
	local words = Text.cut(trim(text), WAKE_CHARS)
	if ask then
		chat_add(handle, { at = t, kind = "answer", ask = ask.id, text = words })
		act_add(handle, "answer", Text.clip(words, 300), Text.clip(ask.text, 200), t)
	else
		chat_add(handle, { at = t, kind = "owner", text = words })
	end
	Crew.add(state, handle, {
		key = "owner",
		trigger = "owner",
		text = if ask then Text.answer_wake(ask.text, words) else Text.owner_wake(words),
		at = t,
		forced = true,
	})
	Crew.release(state, handle)
	commit()
	local bot = bots[handle]
	local waits: string? = nil
	if not bot then
		waits = "its definition has a problem: " .. (problems[handle] or "")
	elseif bot.paused or state.paused then
		waits = "it is paused"
	end
	return { ok = true, waits = waits }
end

-- A handle for `name` that no bot has yet.
local function free_handle(name: string): string?
	local base = Def.slug(name)
	if base == "" then
		return nil
	end
	local handle, n = base, 2
	while tern.fs.exists(join(BOTS_DIR, handle)) do
		handle = string.sub(base, 1, 29) .. "-" .. n
		n += 1
	end
	return handle
end

-- Makes a bot from what the form gave, or another program's `create` request (`fields.by` names it). Returns
-- its handle, or nil, the field that is wrong and why.
local function make_bot(fields: { [string]: any }, t: number): (string?, string?, string?)
	local name = if blank(fields.name) then "" else trim(fields.name)
	local handle: string? = if type(fields.handle) == "string" and fields.handle ~= "" then fields.handle else free_handle(name)
	if name == "" and not handle then
		return nil, "name", "Give it a name."
	elseif not handle or not Def.is_handle(handle) then
		return nil, "name", "A name needs a letter or a digit: its handle is made from it (lowercase letters, digits and dashes, at most 32)."
	elseif blank(fields.job) then
		return nil, "job", "Say what it looks after and what it should do about it."
	elseif blank(fields.cwd) then
		return nil, "cwd", "Say which folder it works in."
	elseif not tern.fs.exists(expand(trim(fields.cwd))) then
		return nil, "cwd", "That folder does not exist."
	end
	local folder = join(BOTS_DIR, handle)
	if tern.fs.exists(folder) then
		return nil, "name", `@{handle} exists already.`
	end
	local raw = Def.template({
		handle = handle,
		name = if name == "" then handle else name,
		role = if blank(fields.role) then "" else trim(fields.role),
		job = trim(fields.job),
		cwd = trim(fields.cwd),
		instructions = if blank(fields.instructions) then "" else trim(fields.instructions),
		command = if blank(fields.command) then nil else trim(fields.command),
		routine = fields.routine,
	})
	local _, problem = Def.validate(raw, handle, spec_problem)
	if problem then
		return nil, if string.find(problem, "routines", 1, true) then "check" else "name", problem
	end
	local ok, err = pcall(function()
		tern.fs.mkdir(folder)
		tern.fs.write(join(folder, "bot.json"), Def.encode(raw))
	end)
	if not ok then
		return nil, "name", first_line(err)
	end
	scan(t)
	local by = if blank(fields.by) then nil else Text.clip(trim(fields.by), 60)
	act_add(handle, "setup", if by then `{by} made this bot` else "You made this bot", if fields.start then `from “{fields.start}”` else nil, t)
	commit()
	return handle, nil, nil
end

---------------------------------------------------------------------------
-- Wake files and windows' answers

-- Why a wake file is no wake; nil when it was taken (or had been taken before).
local function accept_wake(raw: any, t: number): string?
	if raw.v ~= 1 then
		return "has no version this plugin knows (v must be 1)"
	elseif type(raw.id) ~= "string" or raw.id == "" or #raw.id > 128 then
		return "has no id"
	elseif type(raw.handle) ~= "string" or sources[raw.handle] == nil then
		return `names no bot ({first_line(raw.handle)})`
	elseif blank(raw.text) then
		return "has no text"
	elseif raw.owner ~= nil and type(raw.owner) ~= "boolean" then
		return 'has an "owner" that is not true or false'
	elseif raw.owner == true and raw.ask ~= nil and type(raw.ask) ~= "string" then
		return "names a question that is not text"
	elseif raw.owner ~= true and raw.from ~= nil and type(raw.from) ~= "string" then
		return "has a sender that is not text"
	end
	if Crew.taken(state, raw.id) then
		return nil
	elseif raw.owner == true then
		-- The owner wrote it somewhere else: as if written in the pane's message box. With `ask` naming a
		-- question that still waits it is the answer; any other `ask` leaves it a message.
		local asked: Entry? = nil
		for _, open in Log.open_asks(chats[raw.handle] or {}) do
			if open.id == raw.ask then
				asked = open
				break
			end
		end
		wake(raw.handle, raw.text, t, asked)
	else
		Crew.add(state, raw.handle, {
			key = "message",
			trigger = "message",
			text = Text.message_wake(Text.cut(raw.text, WAKE_CHARS), raw.from),
			at = t,
			forced = true,
		})
	end
	return nil
end

-- Files that did not read as JSON, and when each was first seen that way, by folder.
local unread: { [string]: { [string]: number } } = {}

-- The JSON files of a folder other programs write into, each decoded; a file that does not read yet is left
-- for WAKE_SETTLE_S in case its writer is still at it, then given as nil. Names under a dot are temporary.
local function incoming(dir: string, t: number): { { name: string, file: string, raw: any, read: boolean } }
	local out = {}
	local ok, names = pcall(tern.fs.list, dir)
	if not ok then
		return out
	end
	local before = unread[dir] or {}
	local waiting: { [string]: number } = {}
	for _, name in names do
		if string.sub(name, -5) == ".json" and string.sub(name, 1, 1) ~= "." then
			local file = join(dir, name)
			local read, text = pcall(tern.fs.read, file, WAKE_BYTES)
			local decoded, raw = false, nil
			if read then
				decoded, raw = pcall(tern.json.decode, text)
			end
			if decoded and type(raw) == "table" then
				table.insert(out, { name = name, file = file, raw = raw, read = true })
			elseif t - (before[name] or t) < WAKE_SETTLE_S then
				waiting[name] = before[name] or t
			else
				table.insert(out, { name = name, file = file, raw = nil, read = read })
			end
		end
	end
	unread[dir] = waiting
	return out
end

-- Takes every file in `wake/` once: a wake is queued, anything else is reported; both are deleted. A file
-- that does not read as JSON yet may be half written: it is looked at again, and is only called broken
-- when it still does not read after WAKE_SETTLE_S.
local function read_wakes(t: number)
	local done: { string } = {}
	for _, item in incoming(WAKE_DIR, t) do
		local problem: string?
		if item.raw then
			problem = accept_wake(item.raw, t)
		else
			problem = if not item.read then "could not be read" else "is not a JSON object"
		end
		if problem then
			Crew.problem(state, `Wake file {item.name} {problem}; it was removed.`, t)
		end
		table.insert(done, item.file)
	end
	if #done > 0 then
		-- The state first: a wake whose file is gone must not be gone with it.
		persist()
		for _, file in done do
			pcall(tern.fs.remove, file)
		end
	end
end

-- A delivery reached its bot's agent (or could not): the conversation gets a line for what a routine or
-- another agent started, the activity one for every wake.
local function delivered(handle: string, out: Crew.Delivery, outcome: Crew.Outcome, t: number)
	if outcome.result ~= "asked" and outcome.result ~= "started" then
		if outcome.result == "failed" then
			act_add(handle, "failure", "Its agent could not be started", outcome.error, t)
		end
		return
	end
	local started = if outcome.result == "started" then " Its agent was started for it." else ""
	for _, wake in out.wakes do
		if wake.trigger == "check" or wake.trigger == "schedule" then
			local words = routine_words(handle, wake.routine) or "A routine started."
			chat_add(handle, { at = t, kind = "wake", trigger = wake.trigger, text = words })
			act_add(handle, "wake", "A routine started it." .. started, words, t)
		elseif wake.trigger == "message" then
			local from = string.match(wake.text, "^%[Message from ([^%]]+)%]")
			local said = Text.from_talk((string.gsub(wake.text, "^%[[^%]]*%]%s*", "")))
			chat_add(handle, { at = t, kind = "wake", trigger = "message", from = from, text = Text.cut(said, SAID_CHARS) })
			act_add(handle, "wake", `A message from {from or "another program"}.{started}`, Text.clip(said, 240), t)
		else
			local said = string.gsub(wake.text, "^%[[^%]]*%]%s*", "")
			act_add(handle, "wake", "You wrote to it." .. started, Text.clip(said, 240), t)
		end
	end
end

-- Takes in what windows did with their deliveries. A window writes its answer in the same call that hands
-- the wake to the agent, so an answer is there whenever the wake was delivered, also across a reload.
local function read_outcomes(t: number)
	local ok, names = pcall(tern.fs.list, TAKEN_DIR)
	if not ok then
		return
	end
	for _, name in names do
		local id = string.match(name, "^(.+)%.json$")
		if id then
			local file = join(TAKEN_DIR, name)
			local raw = read_json(file, WAKE_BYTES)
			local _, out, handle = Crew.delivery(state, id)
			local keep = false
			if type(raw) == "table" and raw.id == id and type(raw.result) == "string" then
				if Crew.outcome(state, raw, t) and out and handle then
					delivered(handle, out, raw, t)
				end
			elseif out and t - out.at <= Crew.LEASE_S then
				-- Still being written: look again.
				keep = true
			elseif out then
				local unreadable = "What the window did with this wake could not be read."
				Crew.outcome(state, { id = id, result = "failed", error = unreadable }, t)
			end
			if not keep then
				persist()
				pcall(tern.fs.remove, file)
			end
		end
	end
end

---------------------------------------------------------------------------
-- Changing a definition

-- Applies `change` to the bot's decoded definition and writes it back. `change` returns why it cannot; so
-- does a result that would not validate. Nothing is written then.
local function edit_def(handle: string, change: (raw: { [string]: any }) -> string?): string?
	local file = join(BOTS_DIR, handle, "bot.json")
	local raw = read_json(file, DEFINITION_BYTES)
	if type(raw) ~= "table" then
		return "bot.json is not valid JSON; fix it in the editor first."
	end
	if Def.is_v1(raw) then
		raw = Def.upgrade(raw)
	end
	local why = change(raw)
	if why then
		return why
	end
	local _, problem = Def.validate(raw, handle, spec_problem)
	if problem then
		return problem
	end
	local ok, err = pcall(tern.fs.write :: any, file, Def.encode(raw))
	if not ok then
		return first_line(err)
	end
	Crew.release(state, handle)
	scan(now())
	return nil
end

-- Sets `enabled` or `paused` in the bot's definition file.
local function set_field(handle: string, key: string, value: any): string?
	return edit_def(handle, function(raw): string?
		raw[key] = value
		return nil
	end)
end

local function routine_of(handle: string, id: string): Def.Routine?
	local bot = parsed[handle]
	if bot then
		for _, routine in bot.routines do
			if routine.id == id then
				return routine
			end
		end
	end
	return nil
end

-- Says in the conversation and the activity what became of a routine.
local function routine_said(handle: string, op: string, words: string, by: string)
	chat_add(handle, { at = now(), kind = "routine", op = op, by = by, text = words })
	local who = if by == "bot" then "It" else "You"
	act_add(handle, "routine", `{who} {if op == "added" then "made" else op} a routine`, words)
end

-- Adds a routine (a decoded one, with an id no other has) or replaces the one with its id.
local function routine_put(handle: string, item: { [string]: any }, by: string): string?
	local op = "added"
	local why = edit_def(handle, function(raw): string?
		local listed: { any } = if type(raw.routines) == "table" then raw.routines else {}
		raw.routines = listed
		for i, existing in listed do
			if type(existing) == "table" and existing.id == item.id then
				listed[i], op = item, "changed"
				return nil
			end
		end
		table.insert(listed, item)
		return nil
	end)
	if not why then
		routine_said(handle, op, routine_words(handle, item.id) or "", by)
	end
	return why
end

local function routine_pause(handle: string, id: string, paused: boolean, by: string): string?
	local routine = routine_of(handle, id)
	if not routine then
		return `It has no routine {id}.`
	end
	local why = edit_def(handle, function(raw): string?
		for _, existing in if type(raw.routines) == "table" then raw.routines else {} do
			if type(existing) == "table" and existing.id == id then
				existing.paused = if paused then true else nil
			end
		end
		return nil
	end)
	if not why then
		routine_said(handle, if paused then "paused" else "resumed", Routine.sentence(routine), by)
	end
	return why
end

local function routine_remove(handle: string, id: string, by: string): string?
	local routine = routine_of(handle, id)
	if not routine then
		return `It has no routine {id}.`
	end
	local why = edit_def(handle, function(raw): string?
		local kept: { any } = {}
		for _, existing in if type(raw.routines) == "table" then raw.routines else {} do
			if type(existing) ~= "table" or existing.id ~= id then
				table.insert(kept, existing)
			end
		end
		raw.routines = kept
		return nil
	end)
	if not why then
		routine_said(handle, "stopped", Routine.sentence(routine), by)
	end
	return why
end

---------------------------------------------------------------------------
-- What the bots' tools left

-- A bot said something through one of its tools (`told/<id>.json`).
local function accept_told(raw: any, t: number)
	local handle, kind = raw.handle, raw.kind
	if raw.v ~= 1 or type(handle) ~= "string" or not chats[handle] or type(kind) ~= "string" then
		return
	end
	local text = if type(raw.text) == "string" then Text.cut(trim(raw.text), SAID_CHARS) else ""
	local at = if type(raw.at) == "number" then math.min(raw.at, t) else t
	if kind == "tell" and text ~= "" then
		chat_add(handle, { at = at, kind = "bot", via = "tell", text = text })
		act_add(handle, "told", Text.clip(text, 300), nil, at)
		Crew.told(state, handle)
	elseif kind == "ask" and text ~= "" and type(raw.id) == "string" and string.match(raw.id, "^[a-z0-9]+$") then
		local choices: { string } = {}
		for _, choice in if type(raw.choices) == "table" then raw.choices else {} do
			if type(choice) == "string" and not blank(choice) and #choices < 9 then
				table.insert(choices, Text.clip(choice, 120))
			end
		end
		chat_add(handle, { at = at, kind = "ask", id = raw.id, text = text, choices = if #choices > 0 then choices else nil })
		act_add(handle, "ask", Text.clip(text, 300), nil, at)
		Crew.told(state, handle)
	elseif kind == "lesson" and text ~= "" then
		act_add(handle, "lesson", "It wrote down a lesson", Text.clip(text, 300), at)
	elseif kind == "recipe" and type(raw.name) == "string" then
		act_add(handle, "recipe", `It saved the recipe {raw.name}`, Text.clip(text, 300), at)
	elseif kind == "used" and type(raw.name) == "string" then
		local worked = if raw.worked == true then "it worked" else "it did not work"
		act_add(handle, "recipe", `It followed the recipe {raw.name}`, worked, at)
	end
end

local function read_told(t: number)
	for _, item in incoming(TOLD_DIR, t) do
		if item.raw then
			accept_told(item.raw, t)
		end
		pcall(tern.fs.remove, item.file)
	end
end

-- A routine as a tool describes it: `{what, at | when: {command, every_minutes, quiet?}, does?, until?}`.
local function routine_from_tool(given: any, id: string, paused: boolean): ({ [string]: any }?, string?)
	if type(given) ~= "table" then
		return nil, "routine must be an object."
	end
	local item: { [string]: any } = {
		id = id,
		what = if type(given.what) == "string" then trim(given.what) else "",
		at = given.at,
		when = given.when,
		does = given.does,
		["until"] = if blank(given["until"]) then nil else given["until"],
		paused = if paused then true else nil,
	}
	local routine, why = Def.routine(item, "routine", spec_problem)
	if not routine then
		return nil, why
	elseif routine.at and blank(routine.what) then
		return nil, 'routine.what is empty: say what to do at that time.'
	end
	return Def.routine_json(routine), nil
end

-- What a tool asked this half to do with a bot's routines (`requests/<id>.json`).
-- Another program asks for a bot (`op = "create"`): it is made as the pane's form makes one, after its
-- fields were read as a definition's are, so what is wrong is said in the words a definition gets.
local function create_from_request(raw: any, t: number): { [string]: any }
	if raw.by ~= nil and type(raw.by) ~= "string" then
		return { ok = false, error = '"by" must be text.' }
	elseif raw.name == nil then
		return { ok = false, error = '"name" is missing.' }
	elseif type(raw.name) ~= "string" then
		return { ok = false, error = '"name" must be text.' }
	elseif blank(raw.name) then
		return { ok = false, error = '"name" is empty.' }
	end
	local handle = free_handle(raw.name)
	if handle then
		local _, problem = Def.validate(
			Def.template({ handle = handle, name = raw.name, role = raw.role, job = raw.job, cwd = raw.cwd }),
			handle,
			spec_problem
		)
		if not problem and raw.instructions ~= nil and type(raw.instructions) ~= "string" then
			problem = '"instructions" must be text.'
		end
		if problem then
			return { ok = false, error = problem }
		elseif not tern.fs.exists(expand(trim(raw.cwd))) then
			return { ok = false, error = `Its folder {trim(raw.cwd)} does not exist.` }
		end
	end
	local made, _, why = make_bot({
		name = raw.name,
		role = raw.role,
		job = raw.job,
		instructions = raw.instructions,
		cwd = raw.cwd,
		by = raw.by,
	}, t)
	if not made then
		return { ok = false, error = why or "The bot was not made." }
	end
	return { ok = true, handle = made }
end

local function answer_request(raw: any, t: number): { [string]: any }
	local handle, op = raw.handle, raw.op
	if raw.v == 1 and op == "create" then
		return create_from_request(raw, t)
	elseif raw.v ~= 1 or type(handle) ~= "string" or sources[handle] == nil then
		return { ok = false, error = "There is no such bot." }
	elseif not parsed[handle] then
		return { ok = false, error = "Its definition has a problem: " .. (problems[handle] or "") }
	end
	local bot = parsed[handle]
	local id = if type(raw.routine_id) == "string" then raw.routine_id else ""
	local why: string? = nil
	if op == "add" then
		local listed: { any } = {}
		for _, routine in bot.routines do
			table.insert(listed, { id = routine.id })
		end
		id = Def.fresh_id(listed)
		local item, problem = routine_from_tool(raw.routine, id, false)
		why = problem or routine_put(handle, item :: any, "bot")
	elseif op == "change" then
		local existing = routine_of(handle, id)
		if not existing then
			why = `You have no routine {id}.`
		else
			-- What the tool leaves out stays as it is.
			local merged = Def.routine_json(existing)
			for key, value in if type(raw.routine) == "table" then raw.routine else {} do
				merged[key] = value
			end
			if type(raw.routine) == "table" and raw.routine.at ~= nil then
				merged.when = nil
			elseif type(raw.routine) == "table" and raw.routine.when ~= nil then
				merged.at = nil
			end
			local item, problem = routine_from_tool(merged, id, existing.paused)
			why = problem or routine_put(handle, item :: any, "bot")
		end
	elseif op == "pause" or op == "resume" then
		why = routine_pause(handle, id, op == "pause", "bot")
	elseif op == "stop" then
		why = routine_remove(handle, id, "bot")
	else
		why = "op is add, change, pause, resume, stop or create."
	end
	if why then
		return { ok = false, error = why }
	end
	local words = if op == "stop" then "Stopped." else (routine_words(handle, id) or "")
	return { ok = true, id = id, text = words }
end

-- Answers that wait to be fetched, and since when.
local answered: { [string]: number } = {}

local function read_requests(t: number)
	for _, item in incoming(REQUESTS_DIR, t) do
		local id = string.match(item.name, "^([%w%-]+)%.json$")
		if item.raw and id then
			local answer = answer_request(item.raw, t)
			answer.v, answer.request = 1, id
			pcall(function()
				tern.fs.mkdir(ANSWERS_DIR)
				tern.fs.write(join(ANSWERS_DIR, item.name), tern.json.encode(answer))
			end)
			answered[item.name] = t
		end
		pcall(tern.fs.remove, item.file)
	end
	for name, at in answered do
		if t - at > ANSWER_KEPT_S then
			pcall(tern.fs.remove, join(ANSWERS_DIR, name))
			answered[name] = nil
		end
	end
end

---------------------------------------------------------------------------
-- The timer

local function tick()
	local t = now()
	scan(t)
	read_wakes(t)
	read_told(t)
	read_requests(t)
	read_outcomes(t)
	Crew.expire(state, t)
	for _, handle in order do
		local bot = bots[handle]
		if bot then
			Crew.fire(state, bot, t, clock)
		end
	end
	start_due_checks(t)
	if next(panes) then
		read_notes()
	end
	commit()
end

local function loop()
	tern.timer(TICK_MS, loop)
	tick()
end

---------------------------------------------------------------------------
-- Messages from window halves

local function alive_panes(): { [number]: boolean }
	local alive: { [number]: boolean } = {}
	for _, pane in tern.pane.list() do
		alive[pane.pane] = true
	end
	return alive
end

-- Writes the bot's brief and says how its agent starts, should the window find its pane gone.
local function prepare(job: Crew.Job)
	local bot, bs = bots[job.handle], Crew.of(state, job.handle)
	local folder = join(BOTS_DIR, job.handle)
	local brief_file = join(folder, "BRIEF.md")
	local brief = Text.brief(bot, lessons_of(job.handle), recipes_of(job.handle), join(folder, "skills"))
	put(brief_file, brief)
	local session = if bs.session and tern.fs.exists(bs.session) then bs.session else nil
	local command, prompt = Text.launch(bot, job.text, brief, brief_file, session, home())
	job.start = { cwd = bot.cwd, command = command, prompt = prompt }
end

-- Turns whose answer is not in the session file yet.
local late: { { ended: Crew.TurnEnd, at: number, polls: number } } = {}

-- A bot's turn ended. Its last words go into the conversation when it told the owner nothing in that turn:
-- that is what makes a conversation work with an agent that never calls `tell`. omp's session file has them
-- whole; its pane is still drawing them when the turn ends, so the pane's words count only without that file.
local function turn_ended(ended: Crew.TurnEnd, t: number, polls: number)
	local handle = ended.handle
	local took = Text.span(t - ended.turn.at)
	if ended.kind == "gone" then
		act_add(handle, "stopped", `Its agent went away {took} into its turn`, nil, t)
		return
	end
	local session = Crew.of(state, handle).session
	local answer: string? = nil
	if session then
		local ok, text = pcall(tern.fs.read, session, SESSION_BYTES)
		if ok then
			answer = Text.final_answer(string.sub(text, -ANSWER_TAIL), tern.json.decode)
			if not answer and polls < ANSWER_POLLS then
				table.insert(late, { ended = ended, at = t, polls = polls + 1 })
				return
			end
		end
	end
	local words = answer or Text.last_words(ended.last or "")
	if words ~= "" and not ended.turn.told then
		chat_add(handle, { at = t, kind = "bot", via = "turn", text = Text.cut(words, SAID_CHARS) })
	end
	act_add(handle, "turn", `Its turn ended after {took}`, if words ~= "" then Text.clip(words, 300) else nil, t)
end

-- The bots a pane shows the conversation of: their agents' steps are worth reading while they work.
local function watched(): { [string]: boolean }
	local out: { [string]: boolean } = {}
	for _, pane in panes do
		local handle = selected_of(pane)
		if handle and pane.tab == "chat" then
			out[handle] = true
		end
	end
	return out
end

local function poll(data: any, t: number): any
	read_outcomes(t)
	local agents: { Crew.AgentSeen } = {}
	for _, agent in if type(data.agents) == "table" then data.agents else {} do
		if type(agent) == "table" and type(agent.pane) == "number" and type(agent.state) == "string" then
			local tail: { Crew.Step }? = nil
			if type(agent.tail) == "table" then
				local steps: { Crew.Step } = {}
				for _, step in agent.tail do
					if type(step) == "table" and type(step.title) == "string" and #steps < 8 then
						local target = if type(step.target) == "string" then Text.clip(step.target, 160) else nil
						table.insert(steps, { title = Text.clip(step.title, 160), target = target })
					end
				end
				tail = steps
			end
			table.insert(agents, {
				pane = agent.pane,
				state = agent.state,
				session = if type(agent.session) == "string" then agent.session else nil,
				last = if type(agent.last) == "string" then agent.last else nil,
				model = if type(agent.model) == "string" then agent.model else nil,
				tail = tail,
			})
		end
	end
	local window = if type(data.window) == "string" then data.window else ""
	local again = late
	late = {}
	for _, turn in again do
		turn_ended(turn.ended, turn.at, turn.polls)
	end
	for _, ended in Crew.observe(state, window, agents, alive_panes(), t) do
		turn_ended(ended, t, 0)
	end
	Crew.expire(state, t)
	-- One at a time: the window asks again as soon as it has answered for this one.
	local jobs: { Crew.Job } = if LOOK_ONLY then {} else Crew.take(state, bots, window, t, 1)
	for _, job in jobs do
		prepare(job)
	end
	-- The panes the window should say more about next time: every bot's (its last words when its turn
	-- ends), and with `tail` the ones whose conversation a pane shows.
	local follow = {}
	local shown = watched()
	for _, handle in order do
		local bs = Crew.of(state, handle)
		if bs.pane then
			table.insert(follow, { pane = bs.pane, tail = shown[handle] == true and bs.turn ~= nil })
		end
	end
	-- The panes that show one bot alone, so the window knows which one a link or a command means.
	local alone = {}
	for id, pane in panes do
		if pane.alone then
			table.insert(alone, { pane = id, handle = selected_of(pane) })
		end
	end
	-- On disk before the answer leaves: a reload must not hand the same wake out again.
	commit()
	return { jobs = tern.json.array(jobs), line = summary(t), follow = tern.json.array(follow), alone = tern.json.array(alone) }
end

-- A check that outlived the VM that started it (a reload) answers here.
tern.on("process_exit", function(ev: ProcessExitEvent)
	local reply = check_answer(ev.stdout)
	if reply and type(reply.tag) == "string" then
		check_ended(reply.tag, reply, nil)
	end
end)

---------------------------------------------------------------------------
-- What the pane does

local CHAT_ID = "main.body.detail.chat"
local TABS_ID = "main.body.detail.tabs"
local ROUTINES_ID = "main.body.detail.routines.list.table"
local SKILLS_ID = "main.body.detail.skills.table"
local SETUP_PREFIX = "main.body.detail.setup.fields."

-- The MCP servers of the agent a bot runs, by name: omp's and Claude Code's own configuration name them.
local tools_seen: { [string]: { at: number, names: { string } } } = {}

local function tools_of(bot: Bot): { string }?
	local command = bot.command or "omp"
	local first = string.match(command, '^%s*"([^"]+)"') or string.match(command, "^%s*(%S+)") or ""
	local program = string.lower(string.match(first, "([^/\\]+)$") or first)
	program = string.gsub(program, "%.[a-z]+$", "")
	local file: string
	if Text.is_omp(command) then
		file = join(home(), ".omp", "agent", "mcp.json")
	elseif program == "claude" then
		file = join(home(), ".claude.json")
	else
		return nil
	end
	local seen = tools_seen[file]
	if seen and now() - seen.at < TOOLS_FRESH_S then
		return seen.names
	end
	local names: { string } = {}
	local raw = read_json(file, 32 * 1024 * 1024)
	if type(raw) == "table" and type(raw.mcpServers) == "table" then
		for name, server in raw.mcpServers do
			if type(name) == "string" and not (type(server) == "table" and (server.enabled == false or server.disabled == true)) then
				table.insert(names, name)
			end
		end
	end
	table.sort(names)
	tools_seen[file] = { at = now(), names = names }
	return names
end

local function new_id(): string
	return string.format("%04x%04x", math.random(0, 0xFFFF), math.random(0, 0xFFFF))
end

local function add_lesson(handle: string, text: string): string?
	local lessons: { any } = lessons_of(handle)
	table.insert(lessons, { id = new_id(), text = text, at = iso(now()) })
	local file = join(BOTS_DIR, handle, "lessons.json")
	local ok, err = pcall(tern.fs.write :: any, file, tern.json.encode({ v = 1, lessons = tern.json.array(lessons) }, true))
	if not ok then
		return first_line(err)
	end
	act_add(handle, "lesson", "You taught it a lesson", Text.clip(text, 300))
	return nil
end

local function forget(handle: string, id: string)
	local file = join(BOTS_DIR, handle, "lessons.json")
	local kept = {}
	for _, lesson in lessons_of(handle) do
		if lesson.id ~= id then
			table.insert(kept, lesson)
		end
	end
	pcall(tern.fs.write, file, tern.json.encode({ v = 1, lessons = tern.json.array(kept) }, true))
end

-- The forms.

local function start_options(): { Form.Option }
	local options: { Form.Option } = {}
	for i, start in Def.STARTS do
		options[i] = { id = start.id, label = start.label, about = start.about }
	end
	return options
end

local function bot_form(start_id: string, cwd: string?): Form.Form
	local start = Def.start(start_id)
	return {
		kind = "bot",
		title = "New bot",
		submit = "Make the bot",
		focus = "name",
		fields = {
			Form.choice("start", "Start from", start.id, start_options()),
			Form.line("name", "Name", start.name, { required = true, hint = "How you and other agents call it; its handle is made from it" }),
			Form.line("role", "Role", start.role, { hint = "One line: what it is on the team" }),
			Form.area("job", "Job", start.job, { required = true, hint = "What it looks after and what it should do about it, in your words" }),
			Form.line("check", "Check command", "", {
				required = true,
				mono = true,
				only = { field = "start", is = "watcher" },
				placeholder = "gh pr checks 128",
				hint = "It runs in the bot's folder; printing nothing means nothing new",
			}),
			Form.line("every", "Looks every", "15", { only = { field = "start", is = "watcher" }, hint = "Minutes between two looks" }),
			Form.line("cwd", "Folder", if cwd and cwd ~= "" then cwd else "~", { required = true, mono = true, hint = "Where its agent and its check commands run" }),
			Form.line("command", "Agent", "", { mono = true, placeholder = "omp", hint = "The command that starts its agent: omp, omp --auto-approve, claude; empty is omp" }),
		},
	}
end

-- A changed starting point brings its own name, role and job, unless the owner wrote his own already.
local function restart_form(form: Form.Form, before: string)
	local was, start = Def.start(before), Def.start(Form.value(form, "start"))
	for _, key in { "name", "role", "job" } do
		local value = Form.value(form, key)
		if blank(value) or value == (was :: any)[key] then
			Form.set(form, key, (start :: any)[key])
		end
	end
end

local function routine_form(handle: string, routine: Def.Routine?): Form.Form
	local filled = Routine.form(routine)
	local name = if parsed[handle] then parsed[handle].name else handle
	return {
		kind = "routine",
		title = if routine then `Change a routine of {name}` else `New routine for {name}`,
		submit = if routine then "Save the routine" else "Make the routine",
		focus = "what",
		handle = handle,
		target = if routine then routine.id else nil,
		fields = {
			Form.area("what", "What", filled.what, { hint = "The instruction, in your words" }),
			Form.choice("starts", "Starts", filled.starts, {
				{ id = "time", label = "At a time", about = "At a time of day, on some days, or every so often" },
				{ id = "check", label = "When a check reports", about = "A command looks; when it prints something, the bot is woken with it" },
			}),
			Form.line("at", "When", filled.at, { mono = true, only = { field = "starts", is = "time" } }),
			Form.line("command", "Check command", filled.command, {
				mono = true,
				only = { field = "starts", is = "check" },
				placeholder = "gh pr checks 128",
				hint = "It runs in the bot's folder; printing nothing means nothing new",
			}),
			Form.line("every", "Looks every", filled.every, { only = { field = "starts", is = "check" }, hint = "Minutes between two looks" }),
			Form.line("quiet", "Nothing new", filled.quiet, {
				mono = true,
				only = { field = "starts", is = "check" },
				placeholder = "^no new (commits|issues)",
				hint = "Optional: output that matches this regular expression counts as nothing new",
			}),
			Form.choice("does", "Does", filled.does, {
				{ id = "act", label = "Acts", about = "It does the work, within its job" },
				{ id = "tell", label = "Only tells you", about = "It changes nothing and tells you what it found" },
			}),
			Form.choice("ends", "Until", filled.ends, {
				{ id = "stop", label = "You stop it", about = "It runs until you pause or remove it" },
				{ id = "outcome", label = "An outcome is reached", about = "The bot stops the routine itself once the outcome is reached" },
			}),
			Form.line("outcome", "Outcome", filled.outcome, { only = { field = "ends", is = "outcome" }, placeholder = "the pull request is merged" }),
		},
	}
end

local function lesson_form(handle: string): Form.Form
	local name = if parsed[handle] then parsed[handle].name else handle
	return {
		kind = "lesson",
		title = `Teach {name} a lesson`,
		submit = "Add the lesson",
		focus = "text",
		handle = handle,
		fields = {
			Form.area("text", "Lesson", "", { required = true, hint = "A rule for next time, in one or two sentences: “Never restart the broker, call me.”" }),
		},
	}
end

-- What a form says under a field while the owner types: when the time he wrote comes next.
local function hint_form(form: Form.Form)
	local at = Form.field(form, "at")
	if form.kind ~= "routine" or not at then
		return
	end
	local spec, why = Cron.parse(trim(Form.value(form, "at")))
	local upcoming = spec and Cron.next_fire(spec, now(), clock)
	if spec and upcoming then
		at.hint = `{spec.description}: next {Text.until_(upcoming, now())}. Also: every 15 minutes, daily 09:00, mon,wed,fri 18:30, or a cron line`
	else
		at.hint = why or "It never comes."
	end
end

-- Sends a form. True when it is done; else its `error` says what is wrong.
local function submit_form(pane: Pane, form: Form.Form): boolean
	local function wrong(field: string, text: string): boolean
		form.error, form.focus = { field = field, text = text }, field
		return false
	end
	if form.kind == "bot" then
		local start = Def.start(Form.value(form, "start"))
		local routine: { [string]: any }? = nil
		if start.routine then
			local brought: { [string]: any } = table.clone(start.routine)
			routine = brought
			if start.id == "watcher" then
				local command = trim(Form.value(form, "check"))
				local every = tonumber(trim(Form.value(form, "every")))
				if command == "" then
					return wrong("check", "Say which command looks.")
				elseif not every or every < 1 or every > Def.MAX_EVERY_MINUTES or every % 1 ~= 0 then
					return wrong("every", `A whole number of minutes, from 1 to {Def.MAX_EVERY_MINUTES}.`)
				end
				brought.when = { command = command, every_minutes = every }
			end
		end
		local handle, field, why = make_bot({
			name = Form.value(form, "name"),
			role = Form.value(form, "role"),
			job = Form.value(form, "job"),
			cwd = Form.value(form, "cwd"),
			command = Form.value(form, "command"),
			routine = routine,
			start = start.label,
		}, now())
		if not handle then
			return wrong(field or "name", why or "The bot was not made.")
		end
		pane.selected, pane.tab = handle, "chat"
		return true
	end
	local handle = form.handle or ""
	if form.kind == "lesson" then
		local text = trim(Form.value(form, "text"))
		if text == "" then
			return wrong("text", "Write the rule down first.")
		end
		local why = add_lesson(handle, text)
		if why then
			return wrong("text", why)
		end
		read_notes()
		return true
	end
	local existing = if form.target then routine_of(handle, form.target) else nil
	local id: string = form.target or ""
	if id == "" then
		local listed: { any } = {}
		if parsed[handle] then
			for _, routine in parsed[handle].routines do
				table.insert(listed, { id = routine.id })
			end
		end
		id = Def.fresh_id(listed)
	end
	local item, field, why = Routine.from_form({
		what = Form.value(form, "what"),
		starts = Form.value(form, "starts"),
		at = Form.value(form, "at"),
		command = Form.value(form, "command"),
		every = Form.value(form, "every"),
		quiet = Form.value(form, "quiet"),
		does = Form.value(form, "does"),
		ends = Form.value(form, "ends"),
		outcome = Form.value(form, "outcome"),
	}, id, existing ~= nil and existing.paused, spec_problem)
	if not item then
		return wrong(field or "what", why or "The routine was not made.")
	end
	local problem = routine_put(handle, item, "owner")
	if problem then
		return wrong("what", problem)
	end
	pane.picked.routines = id
	return true
end

-- Setup: one field at a time is changed in its place.

local function setup_start(pane: Pane, handle: string, field: string)
	local bot = bots[handle]
	if bot and table.find(Page.SETUP_FIELDS, field) then
		local multi = field == "job" or field == "instructions"
		pane.setup = { field = field, edit = Edit.new(Page.setup_value(bot, field), multi) }
	end
end

-- Writes the field being changed. False when it cannot be: `setup.error` says why.
local function setup_save(pane: Pane, handle: string): boolean
	local editing = pane.setup
	local bot = bots[handle]
	if not editing or not bot then
		pane.setup = nil
		return true
	end
	local field, value = editing.field, trim(editing.edit.text)
	if value == Page.setup_value(bot, field) then
		pane.setup = nil
		return true
	end
	local why: string? = nil
	if field == "job" and value == "" then
		why = "Say what it looks after and what it should do about it."
	elseif field == "cwd" and (value == "" or not tern.fs.exists(expand(value))) then
		why = "That folder does not exist."
	else
		local stored: any = value
		if value == "" and (field == "model" or field == "command") then
			stored = nil
		end
		why = set_field(handle, field, stored)
	end
	if why then
		editing.error = why
		return false
	end
	act_add(handle, "setup", `You changed its {field}`, if field == "job" or field == "instructions" then nil else value)
	pane.setup = nil
	return true
end

-- The owner's words for a bot: the answer to its oldest open question, or a message.
local function say(pane: Pane, handle: string, text: string, cx: BlockCx)
	local open = Log.open_asks(chats[handle] or {})
	local answer = wake(handle, text, now(), open[1])
	if answer.error then
		cx:toast("error", `@{handle} did not get it`, answer.error)
	elseif answer.waits then
		cx:toast("info", `@{handle} will get it later`, answer.waits)
	end
	pane.to_end = true
end

local function send_draft(pane: Pane, handle: string, cx: BlockCx)
	local draft = pane.drafts[handle]
	if not draft or Edit.blank(draft) or not bots[handle] then
		return
	end
	local text = draft.text
	Edit.set(draft, "")
	say(pane, handle, text, cx)
end

local function open_recipe(pane: Pane, handle: string)
	local recipes = Page.recipes(notes[handle])
	local ids: { string } = {}
	for i, recipe in recipes do
		ids[i] = recipe.name
	end
	local picked = pane.picked.skills
	local name = if picked and table.find(ids, picked) then picked else ids[1]
	if not name then
		return
	end
	local ok, text = pcall(tern.fs.read, join(BOTS_DIR, handle, "skills", name .. ".md"), DEFINITION_BYTES)
	if ok then
		-- The front matter is the file's, not the reader's.
		local body = string.gsub(text, "^%-%-%-\r?\n.-\n%-%-%-\r?\n", "")
		pane.recipe = { name = name, text = trim(body) }
	end
end

local function picked_routine(pane: Pane, handle: string): string?
	local bot = bots[handle]
	if not bot then
		return nil
	end
	local ids = Page.routine_ids(bot)
	local picked = pane.picked.routines
	return if picked and table.find(ids, picked) then picked else ids[1]
end

local function act(name: string, handle: string, pane: Pane, cx: BlockCx)
	if name == "open-definition" then
		cx:open(join(BOTS_DIR, handle, "bot.json"))
		return
	elseif name == "delete" then
		pane.confirm = {
			action = "delete",
			handle = handle,
			head = `Delete {if parsed[handle] then parsed[handle].name else handle}?`,
			text = "Its folder goes with it: its definition, conversation, lessons and recipes. An agent pane it has open stays.",
			label = "Delete",
		}
		return
	end
	local bot = parsed[handle]
	if not bot then
		cx:toast("warning", `@{handle} has a problem in its definition`, problems[handle])
		return
	end
	local bs = Crew.of(state, handle)
	local failed: string? = nil
	if name == "wake" then
		say(pane, handle, Text.WAKE_NOW, cx)
	elseif name == "stop" then
		if bs.pane then
			cx:open(string.format("tern-bots:stop/%d", bs.pane))
			act_add(handle, "stopped", "You stopped its turn")
		end
	elseif name == "toggle-pause" then
		failed = set_field(handle, "paused", not bot.paused)
	elseif name == "toggle-power" then
		failed = set_field(handle, "enabled", not bot.enabled)
	elseif name == "run-routines" then
		if #bot.checks == 0 then
			cx:toast("info", `@{handle} has no check to run`)
		elseif bots[handle] then
			Crew.run_now(state, bot, now())
			start_due_checks(now())
		else
			cx:toast("warning", `@{handle} cannot run`, problems[handle])
		end
	elseif name == "open-folder" then
		cx:open(expand(bot.cwd))
	elseif name == "beside" then
		cx:open("tern-bots:beside/" .. handle)
	elseif name == "show-all" then
		pane.alone = nil
	elseif name == "go-to-pane" then
		if bs.pane then
			cx:open(string.format("tern-bots:pane/%d", bs.pane))
		else
			cx:toast("info", `@{handle} has no pane yet`, "Its agent starts with its next wake.")
		end
	elseif name == "retry" then
		Crew.release(state, handle)
	elseif name == "routine-new" then
		local form = routine_form(handle, nil)
		hint_form(form)
		pane.form = form
	elseif string.sub(name, 1, 8) == "routine-" then
		local id = picked_routine(pane, handle)
		local routine = if id then routine_of(handle, id) else nil
		if not id or not routine then
			return
		elseif name == "routine-run" then
			if bots[handle] then
				Crew.run_routine(state, bot, id, now())
				start_due_checks(now())
				cx:toast("info", "The routine starts now", Text.clip(Routine.sentence(routine), 120))
			else
				cx:toast("warning", `@{handle} cannot run`, problems[handle])
			end
		elseif name == "routine-pause" or name == "routine-resume" then
			failed = routine_pause(handle, id, not routine.paused, "owner")
		elseif name == "routine-edit" then
			local form = routine_form(handle, routine)
			hint_form(form)
			pane.form = form
		elseif name == "routine-remove" then
			pane.confirm = {
				action = "routine-remove",
				handle = handle,
				target = id,
				head = "Remove this routine?",
				text = Text.clip(Routine.sentence(routine), 240),
				label = "Remove",
			}
		end
	elseif name == "lesson-add" then
		pane.form = lesson_form(handle)
	elseif name == "recipe-open" then
		open_recipe(pane, handle)
	end
	if failed then
		cx:toast("error", `@{handle} was not changed`, failed)
	end
end

local function confirmed(pane: Pane, cx: BlockCx)
	local confirm = pane.confirm
	pane.confirm = nil
	if not confirm then
		return
	end
	if confirm.action == "delete" then
		local ok, err = pcall(tern.fs.remove :: any, join(BOTS_DIR, confirm.handle))
		if not ok then
			cx:toast("error", `@{confirm.handle} was not deleted`, first_line(err))
		end
		pane.selected = nil
		scan(now())
	elseif confirm.action == "routine-remove" and confirm.target then
		local why = routine_remove(confirm.handle, confirm.target, "owner")
		if why then
			cx:toast("error", "The routine was not removed", why)
		end
	end
end

local function set_tab(pane: Pane, tab: string)
	if pane.tab ~= tab then
		pane.tab, pane.setup = tab, nil
		pane.to_end = tab == "chat"
	end
end

local function select_bot(pane: Pane, handle: string)
	if selected_of(pane) ~= handle then
		pane.setup = nil
		pane.to_end = true
	end
	pane.selected = handle
end

-- Moves the picked row of the view by `step`.
local function move_row(pane: Pane, handle: string, step: number)
	local ids: { string } = {}
	if pane.tab == "routines" and bots[handle] then
		ids = Page.routine_ids(bots[handle])
	elseif pane.tab == "memory" then
		ids = Page.lesson_ids(notes[handle])
	elseif pane.tab == "skills" then
		for i, recipe in Page.recipes(notes[handle]) do
			ids[i] = recipe.name
		end
	end
	if #ids == 0 then
		return
	end
	local at = table.find(ids, pane.picked[pane.tab] or "") or 1
	pane.picked[pane.tab] = ids[math.clamp(at + step, 1, #ids)]
end

local function model_of(pane: Pane, cx: BlockCx): Page.Model
	return {
		ui = tern.ui,
		now = now(),
		cols = cx.cols,
		rows = cx.rows,
		clock = clock,
		state = state,
		order = order,
		bots = bots,
		problems = problems,
		names = called,
		chats = chats,
		activity = activity,
		notes = notes,
		tools = tools_of,
		folder = function(handle: string): string
			return join(BOTS_DIR, handle)
		end,
		pane = pane,
	}
end

local function on_key(pane: Pane, key: Key, cx: BlockCx): boolean
	local name = key.name
	local chord = key.ctrl or key.alt or key.meta
	local handle = selected_of(pane)

	-- One layer at a time takes the keys: a confirm strip, a form, an open recipe, a field.
	if pane.confirm then
		if name == "escape" then
			pane.confirm = nil
		elseif name == "enter" then
			confirmed(pane, cx)
			commit()
		else
			return false
		end
		return true
	end
	local form = pane.form
	if form then
		local start = Form.value(form, "start")
		local result = Form.key(form, key)
		if result == "cancel" then
			pane.form = nil
		elseif result == "submit" then
			if submit_form(pane, form) then
				pane.form = nil
				commit()
			end
		elseif result == false then
			return false
		end
		if form.kind == "bot" and Form.value(form, "start") ~= start then
			restart_form(form, start)
		end
		hint_form(form)
		return true
	end
	if pane.recipe then
		if name == "escape" or name == "enter" or name == "q" then
			pane.recipe = nil
		elseif name == "e" and handle then
			cx:open(join(BOTS_DIR, handle, "skills", pane.recipe.name .. ".md"))
		else
			return false
		end
		return true
	end
	local editing = pane.setup
	if editing and handle then
		local area = editing.edit.multi
		if name == "escape" then
			pane.setup = nil
		elseif name == "tab" then
			if setup_save(pane, handle) then
				local at = table.find(Page.SETUP_FIELDS, editing.field) or 1
				local step = if key.shift then -1 else 1
				setup_start(pane, handle, Page.SETUP_FIELDS[(at - 1 + step) % #Page.SETUP_FIELDS + 1])
			end
		elseif name == "enter" and (not area or key.ctrl or key.meta) then
			setup_save(pane, handle)
		elseif name == "enter" then
			editing.error = nil
			Edit.key(editing.edit, name, nil, true)
		elseif chord and name ~= "backspace" then
			return false
		elseif Edit.key(editing.edit, name, key.text, false, chord) then
			editing.error = nil
		else
			return false
		end
		return true
	end
	if pane.focus == "composer" and pane.tab == "chat" and handle then
		local draft = pane.drafts[handle]
		if not draft then
			draft = Edit.new("", true)
			pane.drafts[handle] = draft
		end
		if name == "escape" then
			pane.focus = nil
		elseif name == "enter" and (key.shift or key.alt) then
			Edit.key(draft, name, nil, true)
		elseif name == "enter" then
			send_draft(pane, handle, cx)
		elseif name == "page_up" or name == "page_down" then
			cx:frame({ { "scroll", CHAT_ID, if name == "page_up" then "page-up" else "page-down" } })
			return false
		elseif chord and name ~= "backspace" then
			return false
		elseif not Edit.key(draft, name, key.text, false, chord) then
			return false
		end
		return true
	end

	if key.ctrl or key.alt or key.meta then
		return false
	end
	if name == "n" then
		pane.form = bot_form("assistant", cx.cwd)
		return true
	elseif name == "p" and key.shift then
		state.paused = not state.paused
		commit()
		return true
	end
	if not handle then
		return false
	end
	if name == "tab" or name == "[" or name == "]" then
		local step = if (name == "tab" and key.shift) or name == "[" then -1 else 1
		local at = table.find(Page.TABS, pane.tab) or 1
		set_tab(pane, Page.TABS[(at - 1 + step) % #Page.TABS + 1])
		return true
	elseif name == "up" or name == "down" then
		local at = table.find(order, handle) or 1
		select_bot(pane, order[math.clamp(at + (if name == "down" then 1 else -1), 1, #order)])
		return true
	elseif name == "j" or name == "k" then
		move_row(pane, handle, if name == "j" then 1 else -1)
		return true
	elseif name == "page_up" or name == "page_down" or name == "home" or name == "end" then
		local how = if name == "page_up" then "page-up" elseif name == "page_down" then "page-down" elseif name == "home" then "start" else "end"
		local showing_chat = pane.tab == "chat" and #(chats[handle] or {}) > 0
		cx:frame({ { "scroll", if showing_chat then CHAT_ID else "main", how } })
		return false
	end

	local tab = pane.tab
	local shared: { [string]: string } = {
		w = "wake",
		s = "stop",
		p = "toggle-pause",
		o = "toggle-power",
		c = "run-routines",
		g = "go-to-pane",
		f = "open-folder",
		e = "open-definition",
		v = "beside",
	}
	local todo: string? = nil
	if tab == "chat" then
		local n = tonumber(name)
		local open = Log.open_asks(chats[handle] or {})
		local choices = if open[1] then open[1].choices else nil
		if name == "enter" and bots[handle] then
			pane.focus = "composer"
			if not pane.drafts[handle] then
				pane.drafts[handle] = Edit.new("", true)
			end
			return true
		elseif n and choices and choices[n] then
			say(pane, handle, choices[n], cx)
			return true
		end
	elseif tab == "routines" then
		todo = ({ r = "routine-run", space = "routine-pause", a = "routine-new", x = "routine-remove", enter = "routine-edit", delete = "routine-remove" } :: { [string]: string })[name]
	elseif tab == "memory" then
		if name == "a" then
			todo = "lesson-add"
		elseif name == "x" or name == "delete" then
			local ids = Page.lesson_ids(notes[handle])
			local picked = pane.picked.memory
			local id = if picked and table.find(ids, picked) then picked else ids[1]
			if id then
				forget(handle, id)
				read_notes()
				cx:toast("info", "The lesson is removed")
			end
			return true
		end
	elseif tab == "skills" then
		if name == "enter" then
			todo = "recipe-open"
		end
	elseif tab == "setup" then
		if name == "enter" and bots[handle] then
			setup_start(pane, handle, Page.SETUP_FIELDS[1])
			return true
		end
	end
	todo = todo or shared[name]
	if not todo then
		return false
	end
	act(todo, handle, pane, cx)
	commit()
	return true
end

local function on_event(pane: Pane, ev: UiEvent, cx: BlockCx)
	local node: string = if type(ev.id) == "string" then ev.id else ""
	local last = string.match(node, "([^%.]+)$") or ""
	local handle = selected_of(pane)
	local form = pane.form

	-- A question answered with one of its choices, wherever it is drawn.
	local asker, ask_id = string.match(last, "^q%-(.+)%-([a-z0-9]+)$")
	if ev.ev == "change" and asker and type(ev.value) == "string" then
		for _, ask in Log.open_asks(chats[asker] or {}) do
			if ask.id == ask_id then
				wake(asker, ev.value, now(), ask)
				pane.to_end = true
			end
		end
		return
	end

	if ev.ev == "focus" then
		local field = string.match(node, "^layer%.form%.([%w_]+)%.in$")
		local setting: string? = if string.sub(node, 1, #SETUP_PREFIX) == SETUP_PREFIX
			then string.match(node, "([%w_]+)%.in$")
			else nil
		if form and field then
			Form.focus_on(form, field)
		elseif node == Page.COMPOSER_ID and handle and bots[handle] and not form then
			pane.focus = "composer"
			if not pane.drafts[handle] then
				pane.drafts[handle] = Edit.new("", true)
			end
		elseif setting and handle and not form then
			if not pane.setup or pane.setup.field ~= setting then
				if setup_save(pane, handle) then
					setup_start(pane, handle, setting)
				end
			end
		end
		return
	elseif ev.ev == "select" or ev.ev == "activate" then
		local item: string = if type(ev.item) == "string" then ev.item else ""
		local choice = string.match(node, "^layer%.form%.([%w_]+)%.pick$")
		if form and choice then
			local start = Form.value(form, "start")
			Form.pick(form, choice, item)
			if form.kind == "bot" and Form.value(form, "start") ~= start then
				restart_form(form, start)
			end
		elseif node == TABS_ID then
			set_tab(pane, item)
		elseif node == ROUTINES_ID and handle then
			pane.picked.routines = item
			if ev.ev == "activate" then
				act("routine-edit", handle, pane, cx)
			end
		elseif node == SKILLS_ID and handle then
			pane.picked.skills = item
			if ev.ev == "activate" then
				open_recipe(pane, handle)
			end
		elseif node == SETUP_PREFIX .. "hours.pick" and handle then
			local why = set_field(handle, "hours", item)
			if why then
				cx:toast("error", `@{handle} was not changed`, why)
			end
			commit()
		elseif last == "suggest" and ev.ev == "activate" and handle and bots[handle] then
			local draft = pane.drafts[handle] or Edit.new("", true)
			pane.drafts[handle] = draft
			Edit.set(draft, item)
			pane.focus = "composer"
		end
		return
	elseif ev.ev == "change" then
		if node == Page.PICK_ID and type(ev.value) == "string" and sources[ev.value] then
			select_bot(pane, ev.value)
			return
		end
		local flag = string.match(node, "^" .. string.gsub(SETUP_PREFIX, "%.", "%%.") .. "(%a+)%.switch$")
		if handle and (flag == "enabled" or flag == "paused") then
			local why = set_field(handle, flag, ev.value == true)
			if why then
				cx:toast("error", `@{handle} was not changed`, why)
			end
			commit()
		end
		return
	elseif ev.ev ~= "action" or type(ev.act) ~= "string" then
		return
	end

	local name: string = ev.act
	local value: string? = if type(ev.value) == "string" then ev.value else nil
	if name == "confirm-no" then
		pane.confirm = nil
	elseif name == "confirm-yes" then
		confirmed(pane, cx)
		commit()
	elseif name == "form-cancel" then
		pane.form = nil
	elseif name == "form-submit" then
		if form and submit_form(pane, form) then
			pane.form = nil
			commit()
		end
	elseif name == "recipe-close" then
		pane.recipe = nil
	elseif name == "recipe-file" then
		if handle and pane.recipe then
			cx:open(join(BOTS_DIR, handle, "skills", pane.recipe.name .. ".md"))
		end
	elseif name == "new-bot" then
		pane.form = bot_form(value or "assistant", cx.cwd)
	elseif name == "pause-all" then
		state.paused = not state.paused
		commit()
	elseif name == "pick" and value and sources[value] then
		select_bot(pane, value)
	elseif name == "answer" and value and sources[value] then
		select_bot(pane, value)
		set_tab(pane, "chat")
		if bots[value] then
			pane.focus = "composer"
			if not pane.drafts[value] then
				pane.drafts[value] = Edit.new("", true)
			end
		end
	elseif name == "retry-check" and value then
		local whose, routine = string.match(value, "^(.-)/(.*)$")
		local bot = whose and bots[whose]
		if bot and routine then
			Crew.run_routine(state, bot, routine, now())
			start_due_checks(now())
			commit()
		end
	elseif name == "send" then
		if handle then
			send_draft(pane, handle, cx)
		end
	elseif name == "lesson-pick" and value then
		pane.picked.memory = value
	elseif name == "forget" and value and handle then
		forget(handle, value)
		read_notes()
	else
		-- An action on a bot: the one named, else the one shown.
		local target = if value and sources[value] then value else handle
		if not target then
			return
		end
		if type(ev.item) == "string" and node == ROUTINES_ID then
			pane.picked.routines = ev.item
		elseif type(ev.item) == "string" and node == SKILLS_ID then
			pane.picked.skills = ev.item
		end
		act(name, target, pane, cx)
		commit()
	end
end

tern.block.define("crew", {
	font = "sans",

	init = function(cx: BlockCx, args: { string }, saved: any): Pane
		local pane: Pane = { cx = cx, selected = nil, tab = "chat", focus = nil, drafts = {}, picked = {}, to_end = true }
		-- `args` arrive again on every restart: what the pane showed since then wins over the bot they name.
		if type(saved) == "table" then
			if type(saved.selected) == "string" then
				pane.selected = saved.selected
			end
			if type(saved.tab) == "string" and table.find(Page.TABS, saved.tab) then
				pane.tab = saved.tab
			end
			pane.alone = if saved.alone == true then true else nil
		elseif args[1] == "new" then
			pane.form = bot_form("assistant", cx.cwd)
		elseif (args[1] == "bot" or args[1] == "only") and type(args[2]) == "string" and sources[args[2]] ~= nil then
			-- Opened for one bot, on one view (a `tern-bots:bot/<handle>/<view>` link); `only`: that bot alone,
			-- beside the other panes (`tern-bots:beside/<handle>`).
			pane.selected = args[2]
			pane.tab = if args[3] and table.find(Page.TABS, args[3]) then args[3] else "chat"
			pane.alone = if args[1] == "only" then true else nil
		end
		panes[cx.pane] = pane
		read_notes()
		return pane
	end,

	unmount = function(_pane: Pane, cx: BlockCx)
		panes[cx.pane] = nil
	end,

	title = function(_pane: Pane): string?
		local line = summary(now())
		return if line == "" then "Bots" else line
	end,

	view = function(pane: Pane, cx: BlockCx): BlockView
		local view, focus = Page.view(model_of(pane, cx))
		-- The view diff carries no focus and no scrolling: both go as ops, after the frame that draws the
		-- nodes they name.
		local ops: { any } = {}
		if focus ~= pane.sent_focus then
			table.insert(ops, { "focus", (focus or tern.json.null) :: any })
			pane.sent_focus = focus
		end
		if pane.to_end then
			pane.to_end = nil
			local handle = selected_of(pane)
			if pane.tab == "chat" and handle and #(chats[handle] or {}) > 0 then
				table.insert(ops, { "scroll", CHAT_ID, "end" })
			end
		end
		if #ops > 0 then
			cx:frame(ops)
		end
		return view
	end,

	key = function(pane: Pane, key: Key, cx: BlockCx): boolean?
		return on_key(pane, key, cx)
	end,

	event = function(pane: Pane, ev: UiEvent, cx: BlockCx)
		on_event(pane, ev, cx)
	end,

	save = function(pane: Pane): any
		return { selected = pane.selected, tab = pane.tab, alone = pane.alone }
	end,
})

tern.on("message", function(ev: HostMessage, _cx: EffectCx): any
	local data = ev.data
	if type(data) ~= "table" then
		return { error = "not a request" }
	end
	local t = now()
	if data.op == "poll" then
		return poll(data, t)
	elseif data.op == "bots" then
		return { bots = listing(t) }
	elseif data.op == "wake" then
		return wake(data.handle, data.text, t)
	elseif data.op == "form" then
		-- "Bots: new bot" from the palette: the pane the window opened or found shows the form.
		local pane = if type(data.pane) == "number" then panes[data.pane] else nil
		if not pane then
			return { error = "That pane shows no Bots block." }
		end
		pane.form = bot_form("assistant", pane.cx.cwd)
		pcall(function()
			pane.cx:render()
		end)
		return { ok = true }
	elseif data.op == "show" then
		-- A `tern-bots:bot/<handle>/<view>` link: says whether there is such a bot and such a view, and has
		-- the pane the window found (if it found one) pick the bot and show the view.
		local handle, view = data.handle, data.view
		if type(handle) ~= "string" or sources[handle] == nil then
			return { error = `There is no bot @{first_line(handle)}.` }
		elseif view ~= nil and not table.find(Page.TABS, view) then
			return { error = `Bots has no view "{first_line(view)}": it has chat, routines, memory, skills, activity and setup.` }
		end
		if data.pane ~= nil then
			local pane = if type(data.pane) == "number" then panes[data.pane] else nil
			if not pane then
				return { error = "That pane shows no Bots block." }
			end
			pane.form, pane.recipe, pane.confirm, pane.setup = nil, nil, nil, nil
			select_bot(pane, handle)
			if view then
				set_tab(pane, view)
			end
			pcall(function()
				pane.cx:render()
			end)
		end
		return { ok = true }
	elseif data.op == "pause_all" then
		state.paused = data.value == true
		commit()
		return { ok = true }
	end
	return { error = "unknown request" }
end)

---------------------------------------------------------------------------
-- Start

for _, dir in { BOTS_DIR, WAKE_DIR, TAKEN_DIR, TOLD_DIR, REQUESTS_DIR, ANSWERS_DIR } do
	pcall(tern.fs.mkdir, dir)
end
scan(now())
tern.timer(200, loop)
