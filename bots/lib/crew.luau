--!strict
-- The scheduler's rules, without any I/O: which check is due, what a finished check leads to, which wakes
-- wait and which go out, and what a window's answer changes. `host.luau` owns the files, the timer and the
-- processes and calls in here; the state table is what it writes to `state.json`, as it is. Times are epoch
-- seconds. No `tern` here.

local Cron = require("./cron")
local Def = require("./def")
local Text = require("./text")

type Bot = Def.Bot
type Clock = Cron.Clock

local Crew = {}

-- Bots working at once on their own initiative; a wake someone asked for never waits for a free turn.
Crew.MAX_TURNS = 2
-- How long a window has to say what it did with a wake before the wake is handed out again.
Crew.LEASE_S = 30
-- A window that gets to a wake later than this leaves it alone: the lease may run out under it.
Crew.DELIVER_S = 15
-- How long a wake the agent could not take yet (`busy`) waits before it is tried again.
Crew.RETRY_S = 10
-- A delivered wake counts as working this long even if no window has seen the agent work.
Crew.GRACE_S = 120
-- A pane a window just started may not be in the host's list yet: it is not called gone this soon.
Crew.NEW_PANE_S = 10
-- A check that has not answered after this long is taken for lost (check.py stops a command at 120 s).
Crew.CHECK_STALE_S = 180
-- Undelivered messages kept per bot; checks and schedules keep one wake each.
Crew.MESSAGES_KEPT = 20
-- A window polled this recently: wakes that wait are waiting for something else.
Crew.WINDOW_FRESH_S = 15
local SEEN_KEPT = 200
local PROBLEMS_KEPT = 8
local OUTPUT_KEPT = 4000

export type Wake = {
	-- What it replaces while it waits: `check:<n>` and `schedule:<n>` keep the newest only.
	key: string,
	trigger: string,
	text: string,
	at: number,
	-- Someone asked: it goes to a bot that is off and does not wait for a free turn.
	forced: boolean,
	-- The routine that made it, by id.
	routine: string?,
}

export type CheckState = {
	-- Its routine's id (a state from before routines had ids has none until the next sync).
	id: string?,
	command: string,
	next: number,
	-- Its last run, what it printed then, and the failure text while the last run failed.
	at: number?,
	output: string?,
	failure: string?,
	quietAt: number?,
	-- The owner asked for this run: it starts whatever the bot's hours and switches say.
	now: boolean?,
}

export type ScheduleState = { id: string?, spec: string, next: number?, last: number? }

export type Delivery = { id: string, window: string, at: number, forced: boolean, wakes: { Wake } }

-- The delivered wake an agent still works on: `started` when the delivery started the agent, `wakes` until
-- the agent was seen working (an agent that exits before that gets them back), `told` once the bot said
-- something to the owner in it.
export type Turn = {
	at: number,
	trigger: string,
	forced: boolean,
	seen: boolean,
	started: boolean?,
	wakes: { Wake }?,
	told: boolean?,
}

-- One step of what an agent does right now, as a window read it from its transcript.
export type Step = { title: string, target: string? }

export type BotState = {
	checks: { CheckState },
	schedules: { ScheduleState },
	checking: { index: number, at: number }?,
	quietAt: number?,
	-- Wakes that wait, oldest first.
	pending: { Wake },
	-- Wakes a window took and has not answered for yet.
	out: Delivery?,
	turn: Turn?,
	-- The last steps of its agent's turn, while it works and a pane shows its conversation.
	tail: { Step }?,
	-- Its last delivered wake and what triggered it.
	wake: { at: number, trigger: string }?,
	pane: number?,
	session: string?,
	-- The model its agent last reported.
	model: string?,
	-- Its agent's state as a window last saw it.
	agent: string?,
	-- Why its wakes are held until the owner looks.
	error: string?,
	retryAt: number?,
}

export type State = {
	v: number,
	-- "Pause everything".
	paused: boolean,
	seq: number,
	-- Ids of wake files already taken, newest last.
	seen: { string },
	problems: { { at: number, text: string } },
	bots: { [string]: BotState },
	-- What is only true while this host half runs; the host leaves it out of `state.json`.
	live: {
		-- When this host half started.
		since: number,
		-- When a window last asked for work.
		windowAt: number,
		-- When a window last listed each bot's pane among its agents, and which window, by handle.
		agentAt: { [string]: number },
		paneWindow: { [string]: string },
	},
}

export type AgentSeen = { pane: number, state: string, session: string?, last: string?, tail: { Step }?, model: string? }
-- A turn that ended: `done` with the agent idle again (and its last words), `gone` with its agent or pane.
export type TurnEnd = { handle: string, kind: "done" | "gone", turn: Turn, last: string? }
export type Job = {
	id: string,
	handle: string,
	name: string,
	text: string,
	pane: number?,
	deadline: number,
	start: { cwd: string, command: string, prompt: string }?,
}
export type Outcome = { id: string, result: string, pane: number?, error: string? }
export type CheckResult = { quiet: boolean, failed: boolean, text: string }

local function list(value: any): { any }
	return if type(value) == "table" then value else {}
end

local function bot_state(raw: any): BotState
	local bs: any = if type(raw) == "table" then raw else {}
	bs.checks = list(bs.checks)
	bs.schedules = list(bs.schedules)
	bs.pending = list(bs.pending)
	return bs
end

--- The state from a decoded `state.json` (anything else starts empty), for a host half starting at `now`.
function Crew.load(raw: any, now: number): State
	local state: any = if type(raw) == "table" and raw.v == 1 then raw else {}
	state.v = 1
	state.paused = state.paused == true
	state.seq = if type(state.seq) == "number" then state.seq else 0
	state.live = { since = now, windowAt = 0, agentAt = {}, paneWindow = {} }
	state.seen = list(state.seen)
	state.problems = list(state.problems)
	local bots: { [string]: BotState } = {}
	for handle, raw_bot in list(state.bots) do
		bots[tostring(handle)] = bot_state(raw_bot)
	end
	state.bots = bots
	return state
end

function Crew.of(state: State, handle: string): BotState
	local bs = state.bots[handle]
	if not bs then
		bs = bot_state(nil)
		state.bots[handle] = bs
	end
	return bs
end

--- Notes something the owner should see once (a wake file that was no wake).
function Crew.problem(state: State, text: string, now: number)
	local last = state.problems[#state.problems]
	if last and last.text == text then
		return
	end
	table.insert(state.problems, { at = now, text = text })
	while #state.problems > PROBLEMS_KEPT do
		table.remove(state.problems, 1)
	end
end

--- Whether a wake file's id was taken before; remembers it.
function Crew.taken(state: State, id: string): boolean
	if table.find(state.seen, id) then
		return true
	end
	table.insert(state.seen, id)
	while #state.seen > SEEN_KEPT do
		table.remove(state.seen, 1)
	end
	return false
end

--- Lines the stored checks and schedules up with a definition that was just read: a new or changed command
--- or spec starts its timing afresh, the others keep theirs. Also lets held wakes try again.
function Crew.sync(state: State, bot: Bot, now: number, clock: Clock)
	local bs = Crew.of(state, bot.handle)
	bs.error = nil
	-- What is stored for a routine: under its id, else (a state from before ids) in its place.
	local function stored(list: { any }, id: string, at: number): (any, number?)
		for i, item in list do
			if item.id == id then
				return item, i
			end
		end
		local item = list[at]
		if item and item.id == nil then
			return item, at
		end
		return nil, nil
	end
	local checks: { CheckState } = {}
	local checking = bs.checking
	bs.checking = nil
	for i, check in bot.checks do
		local every = check.every_minutes * 60
		local cs, was = stored(bs.checks, check.id, i)
		if cs and cs.command == check.command then
			cs.id = check.id
			if cs.next > now + every then
				cs.next = now + every
			end
			-- A run still out answers for its place: one that moved answers for nothing.
			if checking and checking.index == was and was == i then
				bs.checking = checking
			end
			checks[i] = cs
		else
			checks[i] = { id = check.id, command = check.command, next = now + every }
		end
	end
	bs.checks = checks
	local schedules: { ScheduleState } = {}
	for i, schedule in bot.schedules do
		local ss = stored(bs.schedules, schedule.id, i)
		if ss and ss.spec == schedule.spec then
			ss.id = schedule.id
			if ss.next == nil then
				local spec = Cron.parse(schedule.spec)
				ss.next = spec and Cron.next_fire(spec, now, clock)
			end
			schedules[i] = ss
		else
			local spec = Cron.parse(schedule.spec)
			schedules[i] = { id = schedule.id, spec = schedule.spec, next = spec and Cron.next_fire(spec, now, clock) }
		end
	end
	bs.schedules = schedules
end

-- Whether the bot acts on its own now.
local function on(state: State, bot: Bot): boolean
	return bot.enabled and not bot.paused and not state.paused
end

-- Whether its last wake is still waiting or working.
local function occupied(bs: BotState): boolean
	return #bs.pending > 0 or bs.out ~= nil or bs.turn ~= nil
end

local function is_message(wake: Wake): boolean
	return wake.trigger == "message" or wake.trigger == "owner"
end

-- Keeps at most MESSAGES_KEPT messages, dropping the oldest.
local function trim(bs: BotState)
	local messages = 0
	for _, wake in bs.pending do
		if is_message(wake) then
			messages += 1
		end
	end
	local i = 1
	while messages > Crew.MESSAGES_KEPT and i <= #bs.pending do
		if is_message(bs.pending[i]) then
			table.remove(bs.pending, i)
			messages -= 1
		else
			i += 1
		end
	end
end

--- Queues a wake. A check's or a schedule's newer wake replaces the one still waiting; messages gather.
function Crew.add(state: State, handle: string, wake: Wake)
	local bs = Crew.of(state, handle)
	if not is_message(wake) then
		for i, waiting in bs.pending do
			if waiting.key == wake.key then
				bs.pending[i] = wake
				return
			end
		end
	end
	table.insert(bs.pending, wake)
	trim(bs)
end

-- Puts wakes a window could not deliver back at the head of the queue, unless newer text of the same
-- check or schedule came meanwhile.
local function requeue(bs: BotState, wakes: { Wake })
	local back: { Wake } = {}
	for _, wake in wakes do
		local replaced = false
		if not is_message(wake) then
			for _, waiting in bs.pending do
				if waiting.key == wake.key then
					replaced = true
				end
			end
		end
		if not replaced then
			table.insert(back, wake)
		end
	end
	table.move(bs.pending, 1, #bs.pending, #back + 1, back)
	bs.pending = back
	trim(bs)
end

--- The owner asked for every check of the bot now.
function Crew.run_now(state: State, bot: Bot, now: number)
	local bs = Crew.of(state, bot.handle)
	for _, cs in bs.checks do
		cs.next = now
		cs.now = true
	end
end

--- The owner asked for one routine now, whatever the bot's hours and switches say: its check runs at the
--- next tick, or its wake goes out as one the owner asked for. False when the bot has no such routine.
function Crew.run_routine(state: State, bot: Bot, id: string, now: number): boolean
	local bs = Crew.of(state, bot.handle)
	for i, check in bot.checks do
		local cs = bs.checks[i]
		if check.id == id and cs then
			cs.next = now
			cs.now = true
			return true
		end
	end
	for i, schedule in bot.schedules do
		if schedule.id == id then
			local ss = bs.schedules[i]
			if ss then
				ss.last = now
			end
			Crew.add(state, bot.handle, {
				key = `schedule:{i}`,
				trigger = "schedule",
				text = Text.schedule_wake(schedule.spec, schedule.prompt, bot.routines[schedule.routine]),
				at = now,
				forced = true,
				routine = id,
			})
			return true
		end
	end
	return false
end

--- The check to start now, if one is due and nothing holds it back; marks it running. Never two checks of
--- one bot at once, none outside its hours or while it is off or paused, and none while its last wake still
--- waits or works: a command that remembers what it reported must not report into nothing.
function Crew.next_check(state: State, bot: Bot, now: number, clock: Clock): number?
	local bs = Crew.of(state, bot.handle)
	if bs.checking then
		if now - bs.checking.at < Crew.CHECK_STALE_S then
			return nil
		end
		bs.checking = nil
	end
	if occupied(bs) then
		return nil
	end
	local opens = if bot.hours == "office" then Cron.office_opens(now, clock) else nil
	local free = on(state, bot)
	for i, cs in bs.checks do
		local check = bot.checks[i]
		if check and cs.next <= now then
			if cs.now or (free and not opens and not check.paused) then
				bs.checking = { index = i, at = now }
				cs.next = now + check.every_minutes * 60
				return i
			elseif check.paused then
				-- A paused routine lets its turn pass.
				cs.next = now + check.every_minutes * 60
			elseif free and opens then
				-- Due outside its hours: it runs when they begin.
				cs.next = opens
			end
		end
	end
	return nil
end

--- Whether the check run started at `at` is the one the bot still waits for.
function Crew.is_checking(state: State, handle: string, index: number, at: number): boolean
	local checking = Crew.of(state, handle).checking
	return checking ~= nil and checking.index == index and checking.at == at
end

--- What a finished check leads to. Quiet: nothing starts and `quietAt` says when. Output: one wake with what
--- the command printed. A failure: a wake with it, once for the same failure in a row.
function Crew.check_done(state: State, bot: Bot, index: number, result: CheckResult, now: number)
	local bs = Crew.of(state, bot.handle)
	if bs.checking and bs.checking.index == index then
		bs.checking = nil
	end
	local cs, check = bs.checks[index], bot.checks[index]
	if not cs or not check then
		return
	end
	local asked = cs.now == true
	cs.now = nil
	cs.at = now
	cs.output = Text.cut(result.text, OUTPUT_KEPT)
	local repeated = result.failed and cs.failure == result.text
	cs.failure = if result.failed then result.text else nil
	if result.quiet then
		cs.quietAt = now
		bs.quietAt = now
		return
	end
	if repeated and not asked then
		return
	end
	Crew.add(state, bot.handle, {
		key = `check:{index}`,
		trigger = "check",
		text = Text.check_wake(check.command, result.text, bot.routines[check.routine]),
		at = now,
		forced = asked,
		routine = check.id,
	})
end

--- A check that could not give a result (its definition changed under it, or it turned out invalid).
function Crew.check_dropped(state: State, handle: string, index: number)
	local bs = Crew.of(state, handle)
	if bs.checking and bs.checking.index == index then
		bs.checking = nil
	end
end

--- Fires the schedules that are due. A time that passed while nothing ran fires once, and the next one is
--- counted from now. A bot that is off or paused lets its schedules pass.
function Crew.fire(state: State, bot: Bot, now: number, clock: Clock)
	local bs = Crew.of(state, bot.handle)
	for i, ss in bs.schedules do
		local schedule = bot.schedules[i]
		if schedule and ss.next and ss.next <= now then
			local spec = Cron.parse(ss.spec)
			ss.next = spec and Cron.next_fire(spec, now, clock)
			if on(state, bot) and not schedule.paused then
				ss.last = now
				Crew.add(state, bot.handle, {
					key = `schedule:{i}`,
					trigger = "schedule",
					text = Text.schedule_wake(schedule.spec, schedule.prompt, bot.routines[schedule.routine]),
					at = now,
					forced = false,
					routine = schedule.id,
				})
			end
		end
	end
end

-- Ends a turn whose agent exited or whose pane is gone. One that was never seen working, soon after its
-- delivery, did not get to its wakes: they wait again, and a start that ended this way is not tried again
-- until the owner looks (it would end the same way).
local function agent_gone(bs: BotState, now: number)
	local turn = bs.turn
	bs.turn = nil
	if turn and not turn.seen and turn.wakes and now - turn.at <= Crew.GRACE_S then
		requeue(bs, turn.wakes)
		if turn.started then
			bs.error = "Its agent exited right after it started."
		end
	end
end

-- When a window last listed the bot's pane; this host half's start counts, so a reload does not accuse.
local function listed_at(state: State, handle: string): number
	return math.max(state.live.agentAt[handle] or 0, state.live.since)
end

--- Takes in what window `window` sees of the agents and which panes the host still has: a bot whose pane is
--- gone has none, a turn ends when its agent is idle again, and the window that lists a bot's pane is the
--- one that delivers into it. Returns the turns that ended.
function Crew.observe(
	state: State,
	window: string,
	agents: { AgentSeen },
	alive: { [number]: boolean },
	now: number
): { TurnEnd }
	local by_pane: { [number]: AgentSeen } = {}
	for _, agent in agents do
		by_pane[agent.pane] = agent
	end
	local live = state.live
	local ended: { TurnEnd } = {}
	for handle, bs in state.bots do
		local had = bs.turn
		local kind: "done" | "gone" = "gone"
		local last: string? = nil
		if bs.pane and not alive[bs.pane] and not (bs.turn and now - bs.turn.at < Crew.NEW_PANE_S) then
			bs.pane, bs.agent = nil, nil
			live.paneWindow[handle] = nil
			agent_gone(bs, now)
		end
		local agent = bs.pane and by_pane[bs.pane]
		if agent then
			bs.agent = agent.state
			live.agentAt[handle], live.paneWindow[handle] = now, window
			if agent.session and agent.session ~= "" then
				bs.session = agent.session
			end
			if agent.model and agent.model ~= "" then
				bs.model = agent.model
			end
			local turn = bs.turn
			if turn then
				if agent.state == "working" or agent.state == "waiting_input" then
					turn.seen, turn.wakes = true, nil
					if agent.tail then
						bs.tail = agent.tail
					end
				elseif agent.state == "exited" then
					agent_gone(bs, now)
				elseif turn.seen or now - turn.at > Crew.GRACE_S then
					bs.turn = nil
					kind, last = "done", agent.last
				end
			end
		else
			if live.paneWindow[handle] == window then
				-- The window that had the pane no longer lists it.
				live.paneWindow[handle] = nil
			end
			if now - math.max(listed_at(state, handle), if bs.turn then bs.turn.at else 0) > Crew.GRACE_S then
				bs.agent, bs.turn = nil, nil
			end
		end
		if not bs.turn then
			bs.tail = nil
			if had then
				table.insert(ended, { handle = handle, kind = kind, turn = had, last = last })
			end
		end
	end
	table.sort(ended, function(a: TurnEnd, b: TurnEnd): boolean
		return a.handle < b.handle
	end)
	return ended
end

--- The bot said something to the owner: its turn, if one runs, needs no last words taken from its agent.
function Crew.told(state: State, handle: string)
	local turn = Crew.of(state, handle).turn
	if turn then
		turn.told = true
	end
end

-- Whether the host still has the bot's pane but no open window has listed it for a while: nothing can be
-- delivered into it, and starting a second agent beside it would be wrong.
local function unlisted(state: State, handle: string, bs: BotState, now: number): boolean
	return bs.pane ~= nil and now - listed_at(state, handle) > Crew.GRACE_S
end

--- Why the bot's wakes are held until the owner looks; nil when they are not.
function Crew.held(state: State, handle: string, now: number): string?
	local bs = Crew.of(state, handle)
	if bs.error then
		return bs.error
	elseif unlisted(state, handle, bs, now) then
		return "Its pane is in a Tern window that is not open."
	end
	return nil
end

-- Bots working on their own initiative: a delivered wake nobody asked for, or one a window holds.
local function working(state: State): number
	local n = 0
	for _, bs in state.bots do
		if (bs.turn and not bs.turn.forced) or (bs.out and not bs.out.forced) then
			n += 1
		end
	end
	return n
end

--- The wakes window `window` takes now, at most `limit` bots' worth: each bot's waiting wakes go as one
--- message. Nothing goes to a paused bot, to one whose last wake is still out or working, or past
--- MAX_TURNS bots working on their own initiative unless someone asked for the wake. A wake for a bot whose
--- pane is alive goes only to the window that lists that pane: no other window could deliver into it.
function Crew.take(state: State, bots: { [string]: Bot }, window: string, now: number, limit: number): { Job }
	state.live.windowAt = now
	local ready: { string } = {}
	for handle, bs in state.bots do
		local bot = bots[handle]
		if
			bot
			and #bs.pending > 0
			and not bs.out
			and not bs.turn
			and not bs.error
			and (not bs.pane or state.live.paneWindow[handle] == window)
			and not bot.paused
			and not state.paused
			and (bs.retryAt or 0) <= now
		then
			table.insert(ready, handle)
		end
	end
	-- Oldest first, so no bot starves behind the others.
	table.sort(ready, function(a: string, b: string): boolean
		local at_a, at_b = state.bots[a].pending[1].at, state.bots[b].pending[1].at
		if at_a ~= at_b then
			return at_a < at_b
		end
		return a < b
	end)
	local busy = working(state)
	local jobs: { Job } = {}
	for _, handle in ready do
		if #jobs >= limit then
			break
		end
		local bot, bs = bots[handle], state.bots[handle]
		local forced = false
		for _, wake in bs.pending do
			forced = forced or wake.forced
		end
		if not bot.enabled then
			-- Off: only what someone asked for reaches it; its own initiative is dropped.
			local asked: { Wake } = {}
			for _, wake in bs.pending do
				if wake.forced then
					table.insert(asked, wake)
				end
			end
			bs.pending = asked
		end
		if #bs.pending > 0 and (forced or busy < Crew.MAX_TURNS) then
			state.seq += 1
			local texts: { string } = {}
			for _, wake in bs.pending do
				table.insert(texts, wake.text)
			end
			local delivery: Delivery =
				{ id = `{now}-{state.seq}`, window = window, at = now, forced = forced, wakes = bs.pending }
			bs.out = delivery
			bs.pending = {}
			bs.retryAt = nil
			if not forced then
				busy += 1
			end
			table.insert(jobs, {
				id = delivery.id,
				handle = handle,
				name = bot.name,
				text = table.concat(texts, "\n\n"),
				pane = bs.pane,
				deadline = now + Crew.DELIVER_S,
			})
		end
	end
	return jobs
end

--- The delivery a window still owes an answer for, by id, and whose it is.
function Crew.delivery(state: State, id: string): (BotState?, Delivery?, string?)
	for handle, bs in state.bots do
		if bs.out and bs.out.id == id then
			return bs, bs.out, handle
		end
	end
	return nil, nil, nil
end

--- What a window did with a delivery. `asked` and `started`: the wake is with the agent. `busy`: it waits
--- and is tried again. `failed`: it waits until the owner looks. False for an answer nobody waits for.
function Crew.outcome(state: State, outcome: Outcome, now: number): boolean
	local bs, out, handle = Crew.delivery(state, outcome.id)
	if not bs or not out or not handle then
		return false
	end
	bs.out = nil
	if outcome.result == "asked" or outcome.result == "started" then
		local trigger = out.wakes[1].trigger
		if type(outcome.pane) == "number" then
			bs.pane = outcome.pane
			-- The window that delivered is the one that shows the pane.
			state.live.agentAt[handle], state.live.paneWindow[handle] = now, out.window
		end
		if outcome.result == "started" then
			bs.agent = nil
		end
		bs.turn = {
			at = now,
			trigger = trigger,
			forced = out.forced,
			seen = false,
			started = outcome.result == "started",
			wakes = out.wakes,
		}
		bs.wake = { at = now, trigger = trigger }
		bs.error = nil
	elseif outcome.result == "busy" then
		requeue(bs, out.wakes)
		bs.retryAt = now + Crew.RETRY_S
	else
		requeue(bs, out.wakes)
		bs.error = if type(outcome.error) == "string" and outcome.error ~= ""
			then outcome.error
			else "The wake could not be delivered."
	end
	return true
end

--- Takes back the wakes of windows that never answered (closed or reloaded before the wake reached them).
function Crew.expire(state: State, now: number)
	for _, bs in state.bots do
		local out = bs.out
		if out and now - out.at > Crew.LEASE_S then
			bs.out = nil
			requeue(bs, out.wakes)
		end
	end
end

--- Lets a bot's held wakes go again (the owner woke it, resumed it or turned it on).
function Crew.release(state: State, handle: string)
	local bs = Crew.of(state, handle)
	bs.error = nil
	bs.retryAt = nil
end

--- The bot's state in a word, and the tone to show it in. `bot` is nil for a definition that does not run.
function Crew.status(state: State, handle: string, bot: Bot?, now: number, clock: Clock): (string, string)
	local bs = Crew.of(state, handle)
	if not bot or Crew.held(state, handle, now) then
		return "needs you", "error"
	end
	if bs.pane and bs.agent == "waiting_input" then
		return "needs you", "warning"
	end
	if bs.turn or bs.out then
		return "working", "accent"
	end
	local paused = bot.paused or state.paused
	if #bs.pending > 0 then
		if paused then
			return "paused", "muted"
		elseif now - state.live.windowAt > Crew.WINDOW_FRESH_S then
			return "waiting for a window", "warning"
		end
		return "waiting its turn", "pending"
	end
	if bs.checking then
		return "checking", "info"
	end
	if not bot.enabled then
		return "off", "muted"
	end
	if paused then
		return "paused", "muted"
	end
	if bot.hours == "office" and Cron.office_opens(now, clock) then
		return "outside hours", "muted"
	end
	return "idle", "neutral"
end

--- When the bot next does something on its own: its earliest check or schedule.
function Crew.next_at(bs: BotState): number?
	local at: number? = nil
	for _, cs in bs.checks do
		at = if at then math.min(at, cs.next) else cs.next
	end
	for _, ss in bs.schedules do
		if ss.next then
			at = if at then math.min(at, ss.next) else ss.next
		end
	end
	return at
end

return Crew
