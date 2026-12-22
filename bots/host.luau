--!strict
-- The scheduler and the `crew` block. Every two seconds: read the bots' definitions, take in wake files and
-- what windows did with the wakes they took, fire the schedules that are due and start the checks that are
-- due. A window half asks for work with a `poll` message; exactly one window gets each wake.
--
-- The rules are in `lib/crew` (no I/O), the timing grammar in `lib/cron`, every word a bot reads in
-- `lib/text`. This file owns the files, the timer and the processes, and is the only writer of
-- `state.json` and `bots.json`.
--
-- Keys of the block: j/k move, w wake, p pause or resume, o on or off, c run its checks, e definition,
-- f folder, g (or enter) its pane.

local Crew = require("./lib/crew")
local Cron = require("./lib/cron")
local Def = require("./lib/def")
local Text = require("./lib/text")

type Bot = Def.Bot
type BotState = Crew.BotState

local ui = tern.ui

local TICK_MS = 2000
-- check.py stops a command at 120 s; this only ends a check.py that hangs itself.
local CHECK_PROCESS_MS = 150 * 1000
local DEFINITION_BYTES = 256 * 1024
local WAKE_BYTES = 64 * 1024
local WAKE_CHARS = 16000
-- A wake file that does not read as JSON may still be on its way: it gets this long before it is called broken.
local WAKE_SETTLE_S = 4
local LESSONS_SHOWN = 30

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

local function with(node: Node, props: { [string]: any }): Node
	local p: { [string]: any } = node.p or {}
	for k, v in props do
		p[k] = v
	end
	node.p = p
	return node
end

---------------------------------------------------------------------------
-- What is known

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

type Notes = { lessons: { Text.Lesson }, recipes: { Text.Recipe } }
type Pane = { cx: BlockCx, selected: string? }
local panes: { [number]: Pane } = {}
local notes: { [string]: Notes } = {}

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

-- Reads the definitions. One that does not validate is kept out of `bots` with its problem.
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
			local read, text = pcall(tern.fs.read, file, DEFINITION_BYTES)
			if not read then
				sources[name], parsed[name] = "", nil
				broken[name] = "bot.json cannot be read: " .. first_line(text)
			elseif text ~= sources[name] then
				sources[name], refused[name] = text, nil
				local decoded, raw = pcall(tern.json.decode, text)
				local bot: Bot?, problem: string? = nil, nil
				if decoded then
					bot, problem = Def.validate(raw, name, spec_problem)
				else
					problem = "bot.json is not valid JSON: " .. first_line(raw)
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
			bots[name], problems[name], notes[name] = nil, nil, nil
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

-- Writes what changed and shows it.
local function commit()
	persist()
	local listed = {}
	for _, handle in order do
		local bot = bots[handle]
		if bot then
			table.insert(listed, {
				handle = handle,
				name = bot.name,
				enabled = bot.enabled,
				paused = bot.paused or state.paused,
				pane = Crew.of(state, handle).pane,
			})
		end
	end
	put(DIRECTORY_FILE, tern.json.encode({ v = 1, bots = tern.json.array(listed) }, true))
	for _, pane in panes do
		pcall(function()
			pane.cx:render()
		end)
	end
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
	if not bot then
		Crew.check_dropped(state, handle, index)
	elseif reply and type(reply.problem) == "string" then
		-- Its "nothing new" pattern is no regular expression: the command did not run, and will not.
		refused[handle] = `checks[{index}].quiet: {reply.problem}`
		Crew.check_dropped(state, handle, index)
		scan(now())
	elseif reply and type(reply.text) == "string" then
		local result = { quiet = reply.quiet == true, failed = reply.failed == true, text = reply.text }
		Crew.check_done(state, bot, index, result, now())
	else
		local text = "The check command could not run: " .. (failure or "check.py gave no answer.")
		Crew.check_done(state, bot, index, { quiet = false, failed = true, text = text }, now())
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
	elseif raw.from ~= nil and type(raw.from) ~= "string" then
		return "has a sender that is not text"
	end
	if not Crew.taken(state, raw.id) then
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

-- Wake files that did not read as JSON, and when each was first seen that way.
local unread: { [string]: number } = {}

-- Takes every file in `wake/` once: a wake is queued, anything else is reported; both are deleted. A file
-- that does not read as JSON yet may be half written: it is looked at again, and is only called broken
-- when it still does not read after WAKE_SETTLE_S.
local function read_wakes(t: number)
	local ok, names = pcall(tern.fs.list, WAKE_DIR)
	if not ok then
		return
	end
	local done: { string } = {}
	local waiting: { [string]: number } = {}
	for _, name in names do
		if string.sub(name, -5) == ".json" and string.sub(name, 1, 1) ~= "." then
			local file = join(WAKE_DIR, name)
			local read, text = pcall(tern.fs.read, file, WAKE_BYTES)
			local decoded, raw = false, nil
			if read then
				decoded, raw = pcall(tern.json.decode, text)
			end
			local problem: string? = nil
			if decoded and type(raw) == "table" then
				problem = accept_wake(raw, t)
			elseif t - (unread[name] or t) < WAKE_SETTLE_S then
				waiting[name] = unread[name] or t
				continue
			else
				problem = if not read then "could not be read" else "is not a JSON object"
			end
			if problem then
				Crew.problem(state, `Wake file {name} {problem}; it was removed.`, t)
			end
			table.insert(done, file)
		end
	end
	unread = waiting
	if #done > 0 then
		-- The state first: a wake whose file is gone must not be gone with it.
		persist()
		for _, file in done do
			pcall(tern.fs.remove, file)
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
			local _, out = Crew.delivery(state, id)
			local keep = false
			if type(raw) == "table" and raw.id == id and type(raw.result) == "string" then
				Crew.outcome(state, raw, t)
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
-- The timer

local function tick()
	local t = now()
	scan(t)
	read_wakes(t)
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

local function poll(data: any, t: number): any
	read_outcomes(t)
	local agents: { Crew.AgentSeen } = {}
	for _, agent in if type(data.agents) == "table" then data.agents else {} do
		if type(agent) == "table" and type(agent.pane) == "number" and type(agent.state) == "string" then
			local session = if type(agent.session) == "string" then agent.session else nil
			table.insert(agents, { pane = agent.pane, state = agent.state, session = session })
		end
	end
	local window = if type(data.window) == "string" then data.window else ""
	Crew.observe(state, window, agents, alive_panes(), t)
	Crew.expire(state, t)
	-- One at a time: the window asks again as soon as it has answered for this one.
	local jobs = Crew.take(state, bots, window, t, 1)
	for _, job in jobs do
		prepare(job)
	end
	-- On disk before the answer leaves: a reload must not hand the same wake out again.
	commit()
	return { jobs = tern.json.array(jobs), line = summary(t) }
end

local function iso(at: number?): string?
	return if at then os.date("!%Y-%m-%dT%H:%M:%SZ", at) :: string else nil
end

local function listing(t: number): any
	local out = {}
	for _, handle in order do
		local bot, bs = bots[handle], Crew.of(state, handle)
		table.insert(out, {
			handle = handle,
			name = if bot then bot.name else handle,
			state = (Crew.status(state, handle, bot, t, clock)),
			problem = problems[handle] or Crew.held(state, handle, t),
			job = if bot then bot.job else nil,
			next = iso(Crew.next_at(bs)),
			quiet_at = iso(bs.quietAt),
			last_wake = if bs.wake then { at = iso(bs.wake.at), trigger = bs.wake.trigger } else nil,
			waiting = #bs.pending,
			pane = bs.pane,
		})
	end
	return tern.json.array(out)
end

-- The owner (or Carly for him) wakes a bot with a text.
local function wake(handle: any, text: any, t: number): any
	if type(handle) ~= "string" or sources[handle] == nil then
		return { error = `There is no bot @{first_line(handle)}.` }
	elseif blank(text) then
		return { error = "Say what the bot should do." }
	end
	Crew.add(state, handle, {
		key = "owner",
		trigger = "owner",
		text = Text.owner_wake(Text.cut(string.match(text, "^%s*(.-)%s*$") or text, WAKE_CHARS)),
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

-- Sets `enabled` or `paused` in the bot's definition file.
local function set_field(handle: string, key: string, value: boolean): string?
	local file = join(BOTS_DIR, handle, "bot.json")
	local raw = read_json(file, DEFINITION_BYTES)
	if type(raw) ~= "table" then
		return "bot.json is not valid JSON; fix it in the editor first."
	end
	raw[key] = value
	local ok, err = pcall(tern.fs.write :: any, file, Def.encode(raw))
	if not ok then
		return first_line(err)
	end
	Crew.release(state, handle)
	scan(now())
	return nil
end

local function new_bot(data: any, t: number): any
	local handle, cwd = data.handle, data.cwd
	if type(handle) ~= "string" or not Def.is_handle(handle) then
		return { error = "A handle is lowercase letters, digits and dashes (at most 32)." }
	elseif blank(cwd) then
		return { error = "Say which folder the bot works in." }
	end
	local folder = join(BOTS_DIR, handle)
	if tern.fs.exists(folder) then
		return { error = `@{handle} exists already.` }
	end
	local file = join(folder, "bot.json")
	local name = if blank(data.name) then handle else data.name
	local ok, err = pcall(function()
		tern.fs.mkdir(folder)
		tern.fs.write(file, Def.encode(Def.template(handle, name, cwd)))
	end)
	if not ok then
		return { error = first_line(err) }
	end
	scan(t)
	commit()
	return { path = file }
end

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
	elseif data.op == "new" then
		return new_bot(data, t)
	elseif data.op == "pause_all" then
		state.paused = data.value == true
		commit()
		return { ok = true }
	end
	return { error = "unknown request" }
end)

-- A check that outlived the VM that started it (a reload) answers here.
tern.on("process_exit", function(ev: ProcessExitEvent)
	local reply = check_answer(ev.stdout)
	if reply and type(reply.tag) == "string" then
		check_ended(reply.tag, reply, nil)
	end
end)

---------------------------------------------------------------------------
-- The block

local COLS: { Col } = {
	{ id = "bot", head = "Bot", grow = 2, priority = 5 },
	{ id = "state", head = "State", priority = 5 },
	{ id = "next", head = "Next", priority = 3 },
	{ id = "quiet", head = "Last quiet", priority = 1 },
	{ id = "wake", head = "Last wake", grow = 1, priority = 2 },
	{ id = "lessons", head = "Lessons", align = "end", priority = 0 },
}

local KEYS: { [string]: string } = {
	w = "wake",
	p = "toggle-pause",
	o = "toggle-power",
	c = "run-checks",
	e = "open-definition",
	f = "open-folder",
	g = "go-to-pane",
	enter = "go-to-pane",
}

local function selected_of(pane: Pane): string?
	if pane.selected and sources[pane.selected] then
		return pane.selected
	end
	return order[1]
end

local function muted(text: string): Node
	return ui.text({ ui.span(text, "muted") })
end

local function detail(handle: string, t: number): Node
	local bot, bs = bots[handle], Crew.of(state, handle)
	local body: { Node } = {}
	if problems[handle] then
		table.insert(body, ui.text({ ui.span(problems[handle], "error") }))
	end
	local held = Crew.held(state, handle, t)
	if held then
		local again = if bs.error then " Wake it or resume it to try again." else ""
		table.insert(body, ui.text({ ui.span(`Its wakes are held: {held}{again}`, "error") }))
	end
	if not bot then
		return with(ui.card(`@{handle}`, body), { key = "detail" })
	end

	local facts: { { Spans } } = {
		{ "Job", bot.job },
		{ "Folder", bot.cwd },
		{ "Hours", if bot.hours == "office" then "weekdays 09:00 to 18:00" else "always" },
		{ "Agent", (bot.command or "omp") .. (if bot.model then ` ({bot.model})` else "") },
	}
	if #bs.pending > 0 then
		table.insert(facts, { "Waiting", `{#bs.pending} wake(s), the oldest for {Text.span(t - bs.pending[1].at)}` })
	end
	table.insert(body, ui.kv(facts))

	local checks: { Node } = {}
	for i, check in bot.checks do
		local cs = bs.checks[i]
		local words = { `every {check.every_minutes} min` }
		if cs then
			table.insert(words, "next " .. Text.until_(cs.next, t))
			if cs.quietAt then
				table.insert(words, "quiet " .. Text.ago(cs.quietAt, t))
			end
		end
		table.insert(
			checks,
			with(
				ui.text({ ui.span(check.command, "code"), ui.span("  " .. table.concat(words, " · "), "muted") }),
				{ key = `c{i}` }
			)
		)
		if cs and cs.at and cs.output and cs.output ~= "" then
			local tone = if cs.failure then "error" else "muted"
			local said = `{Text.ago(cs.at, t)}: {Text.clip(cs.output, 400)}`
			table.insert(checks, with(ui.text({ ui.span(said, tone) }), { key = `o{i}` }))
		end
	end
	if #checks > 0 then
		table.insert(body, with(ui.section("Checks", checks), { key = "checks" }))
	end

	local schedules: { Node } = {}
	for i, schedule in bot.schedules do
		local ss = bs.schedules[i]
		local spec = Cron.parse(schedule.spec)
		local words = { if spec then spec.description else schedule.spec }
		if ss and ss.next then
			table.insert(words, "next " .. Text.until_(ss.next, t))
		end
		if schedule.prompt then
			table.insert(words, Text.clip(schedule.prompt, 120))
		end
		table.insert(schedules, with(muted(table.concat(words, " · ")), { key = `s{i}` }))
	end
	if #schedules > 0 then
		table.insert(body, with(ui.section("Schedules", schedules), { key = "schedules" }))
	end

	local known: Notes = notes[handle] or { lessons = {}, recipes = {} }
	local lessons: { Node } = {}
	for i = #known.lessons, math.max(1, #known.lessons - LESSONS_SHOWN + 1), -1 do
		local lesson = known.lessons[i]
		local remove = ui.button("Remove", { size = "sm", variant = "quiet", actions = { click = "forget=" .. lesson.id } })
		table.insert(lessons, with(ui.row({ ui.text(lesson.text), remove }), { key = "l" .. lesson.id }))
	end
	if #known.lessons > LESSONS_SHOWN then
		table.insert(lessons, ui.overflow(#known.lessons - LESSONS_SHOWN))
	end
	if #lessons > 0 then
		table.insert(body, with(ui.section(`Lessons ({#known.lessons})`, lessons), { key = "lessons" }))
	end

	local recipes: { Node } = {}
	for _, recipe in known.recipes do
		local counts = `  used {recipe.uses} times, worked {recipe.successes}`
		table.insert(
			recipes,
			with(
				ui.text({ ui.span(recipe.name, "strong"), ui.span(" " .. recipe.description), ui.span(counts, "muted") }),
				{ key = "r" .. recipe.name }
			)
		)
	end
	if #recipes > 0 then
		table.insert(body, with(ui.section(`Recipes ({#recipes})`, recipes), { key = "recipes" }))
	end
	return with(ui.card(`{bot.name} @{handle}`, body), { key = "detail" })
end

local function view(pane: Pane): BlockView
	local t = now()
	local rows: { TableRow } = {}
	for _, handle in order do
		local bot, bs = bots[handle], Crew.of(state, handle)
		local label, tone = Crew.status(state, handle, bot, t, clock)
		local menu = { "open-definition" }
		if bot then
			menu = {
				"wake",
				if bot.paused then "resume" else "pause",
				if bot.enabled then "turn-off" else "turn-on",
				"run-checks",
				"open-definition",
				"open-folder",
				"go-to-pane",
			}
		end
		local woke = ""
		if bs.wake then
			woke = `{Text.ago(bs.wake.at, t)} ({Text.TITLES[bs.wake.trigger] or bs.wake.trigger})`
		end
		local known = notes[handle]
		table.insert(rows, {
			id = handle,
			cells = {
				{ ui.span(if bot then bot.name else handle, "strong"), ui.span(` @{handle}`, "muted") },
				{ badge = { text = label, tone = tone, title = problems[handle] or Crew.held(state, handle, t) } },
				if bot and (bot.enabled or bs.checking) then Text.until_(Crew.next_at(bs), t) else "",
				Text.ago(bs.quietAt, t),
				woke,
				if known then tostring(#known.lessons) else "",
			},
			menu = menu,
		})
	end
	local selected = selected_of(pane)
	local main: { Node } = {
		with(
			ui.table(COLS, rows, {
				selectable = true,
				selected = selected,
				empty = { ui.span("No bots yet. Run “Bots: new bot” from the palette.", "muted") },
			}),
			{ key = "bots" }
		),
	}
	if state.paused then
		table.insert(main, 1, with(ui.badge("Everything is paused", "warning"), { key = "paused" }))
	end
	if selected then
		table.insert(main, detail(selected, t))
	end
	if #state.problems > 0 then
		local lines: { Node } = {}
		for i, problem in state.problems do
			lines[i] = muted(`{Text.ago(problem.at, t)}: {problem.text}`)
		end
		table.insert(main, with(ui.section("Wake files that were no wakes", lines), { key = "problems" }))
	end
	return {
		main = with(ui.col(main), { role = "bots.crew" }),
		dock = ui.col({
			muted("w wake · p pause or resume · o on or off · c run checks · e definition · f folder · g pane"),
		}),
	}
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

local function act(name: string, handle: string, cx: BlockCx)
	if name == "open-definition" then
		cx:open(join(BOTS_DIR, handle, "bot.json"))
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
		cx:open("tern-bots:wake/" .. handle)
	elseif name == "pause" or name == "resume" or name == "toggle-pause" then
		failed = set_field(handle, "paused", if name == "toggle-pause" then not bot.paused else name == "pause")
	elseif name == "turn-on" or name == "turn-off" or name == "toggle-power" then
		failed = set_field(handle, "enabled", if name == "toggle-power" then not bot.enabled else name == "turn-on")
	elseif name == "run-checks" then
		if #bot.checks == 0 then
			cx:toast("info", `@{handle} has no checks`)
		elseif bots[handle] then
			Crew.run_now(state, bot, now())
			start_due_checks(now())
		else
			cx:toast("warning", `@{handle} cannot run`, problems[handle])
		end
	elseif name == "open-folder" then
		cx:open(expand(bot.cwd))
	elseif name == "go-to-pane" then
		if bs.pane then
			cx:open(string.format("tern-bots:pane/%d", bs.pane))
		else
			cx:toast("info", `@{handle} has no pane yet`, "Its agent starts with its next wake.")
		end
	end
	if failed then
		cx:toast("error", `@{handle} was not changed`, failed)
	end
end

tern.block.define("crew", {
	font = "sans",

	init = function(cx: BlockCx, _args: { string }, saved: any): Pane
		local pane: Pane = { cx = cx, selected = nil }
		if type(saved) == "table" and type(saved.selected) == "string" then
			pane.selected = saved.selected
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

	view = function(pane: Pane, _cx: BlockCx): BlockView
		return view(pane)
	end,

	key = function(pane: Pane, key: Key, cx: BlockCx): boolean?
		if key.ctrl or key.alt or key.meta then
			return false
		end
		local at = table.find(order, selected_of(pane) or "")
		if key.name == "j" or key.name == "down" or key.name == "k" or key.name == "up" then
			local step = if key.name == "j" or key.name == "down" then 1 else -1
			pane.selected = order[math.clamp((at or 1) + step, 1, math.max(#order, 1))]
			return true
		end
		local name = KEYS[key.name]
		if not name or not at then
			return false
		end
		act(name, order[at], cx)
		commit()
		return true
	end,

	event = function(pane: Pane, ev: UiEvent, cx: BlockCx)
		local target = ev.item or selected_of(pane)
		if not target or not sources[target] then
			return
		end
		if ev.ev == "select" then
			pane.selected = target
		elseif ev.ev == "activate" then
			pane.selected = target
			act("go-to-pane", target, cx)
		elseif ev.ev == "action" and ev.act == "forget" and type(ev.value) == "string" then
			local chosen = selected_of(pane)
			if chosen then
				forget(chosen, ev.value)
				read_notes()
			end
		elseif ev.ev == "action" and ev.act then
			act(ev.act, target, cx)
			commit()
		end
	end,

	save = function(pane: Pane): any
		return { selected = pane.selected }
	end,
})

---------------------------------------------------------------------------
-- Start

for _, dir in { BOTS_DIR, WAKE_DIR, TAKEN_DIR } do
	pcall(tern.fs.mkdir, dir)
end
scan(now())
tern.timer(200, loop)
