--!strict
-- Talk's engine: who the agents are (the directory and their handles), the message store, the loop guard and
-- the queue of deliveries the windows carry out. The host half feeds it what happened and when, and writes
-- what it leaves behind (`store.dirty`, `dir_dirty`, `outcomes`, `notices`). Pure: no `tern`, no clock.

local Guard = require("./guard")
local Handles = require("./handles")
local Store = require("./store")

local Talk = {}
Talk.__index = Talk

--- A window that stopped asking is forgotten after this long, and its agents with it.
Talk.WINDOW_TTL_MS = 90000
--- A pane no window lists any more is gone after this long: what waits for it fails.
Talk.GONE_GRACE_MS = 10000
--- A busy receiver is asked again for this long.
Talk.BUSY_LIMIT_MS = 600000
--- A window has this long to say what became of a message it took.
Talk.HANDED_LIMIT_MS = 60000
--- A request older than this was left behind by a server that is gone.
Talk.REQUEST_TTL_MS = 60000
--- Deliveries handed to a window at once.
Talk.MAX_DELIVERIES = 8
--- A failed message stays in its sender's `undelivered` list this long.
Talk.FAILED_SHOWN_MS = 3600000
--- The longest wake text the `bots` plugin takes, in bytes.
Talk.WAKE_MAX_BYTES = 16000
--- A new pane waits this long for a window that knows its title before it gets a handle without one.
Talk.HANDLE_WAIT_MS = 10000
--- A held pair keeps at most this many messages for the owner; further ones are refused and not stored.
Talk.MAX_HELD = 20

-- How long a busy receiver is left alone before it is asked again, by how often it was busy.
local RETRY_MS = { 1000, 2000, 4000, 8000, 15000 }
-- The directory read from disk stands in for a window until a real one reports.
local RESTORED = "\0restored"

export type Agent = {
	--- The pane id in digits (`TERN_PANE` of what runs there).
	key: string,
	pane: number,
	--- `pane:<key>`.
	id: string,
	--- Empty until a window reported the pane's title (or `HANDLE_WAIT_MS` passed): nobody writes to it yet.
	handle: string,
	--- When a window first listed it.
	seen_at: number,
	title: string,
	folder: string,
	model: string,
	--- idle, working, waiting_input or exited.
	state: string,
	engine: string,
	last_message: string,
	--- Some window lists it now.
	live: boolean,
}
export type Bot = { handle: string, name: string, pane: string? }
--- One side of a message: an agent in a pane, or a bot.
type Side = { id: string, handle: string, title: string, engine: string, bot: boolean }
--- `attempt` counts the hand-outs of the message: the window's result names the one it answers.
export type Delivery = { id: number, attempt: number, pane: number, text: string, check: boolean, from_pane: number? }
--- The newest user message of a pane's transcript that the owner typed: where it is (0 when the transcript is
--- longer than what was read) and a hash of its text (`""` when there is none).
export type Mark = { at: number, hash: string }
export type Outcome = { ok: boolean, state: string, text: string, ref: string? }
export type Notice = { id: string, title: string?, body: string?, clear: boolean? }
export type Wake = { v: number, id: string, handle: string, text: string, from: string }
export type ThreadView = {
	key: string,
	a: string,
	b: string,
	last: Store.Row,
	count: number,
	pending: number,
	held: number,
}
type WindowRecord = { at: number, panes: { [string]: boolean } }

export type Options = {
	rows: { Store.Row }?,
	--- The decoded `agents.json` of the last run.
	directory: any?,
	--- The decoded `state.json` of the last run (`Talk.state`).
	state: any?,
	now: number,
	--- Writes a bot's wake file; an error text when it could not.
	wake: (wake: Wake) -> string?,
}

export type Engine = typeof(setmetatable(
	{} :: {
		store: Store.Store,
		agents: { [string]: Agent },
		windows: { [string]: WindowRecord },
		gone: { [string]: number },
		bots: { Bot },
		--- When the owner was last seen typing to an agent himself, by agent id.
		stepped: { [string]: number },
		--- What was last seen of each pane's transcript, by pane key.
		marks: { [string]: Mark },
		outcomes: { Outcome },
		notices: { Notice },
		dir_dirty: boolean,
		--- `stepped` or `marks` changed since `state()` was last written.
		state_dirty: boolean,
		wake: (wake: Wake) -> string?,
	},
	Talk
))

local function pane_key(pane: number): string
	-- `tostring` would round a large id to 14 digits.
	return string.format("%.0f", pane)
end

local function key_of(agent_id: string?): string?
	return if agent_id then string.match(agent_id, "^pane:(%d+)$") else nil
end

local function trim(text: string): string
	return (string.match(text, "^%s*(.-)%s*$")) or ""
end

--- What runs in a pane, as a receiver reads it in a message's second line.
local function engine_of(info: any): string
	local command = if type(info.command) == "string" then string.lower(info.command) else ""
	local program = string.match(command, "^%s*(%S+)") or ""
	program = string.match(program, "([^/\\]+)$") or program
	program = (string.gsub(program, "%.%w+$", ""))
	if info.omp == true or program == "omp" then
		return "omp"
	elseif string.find(command, "claude", 1, true) then
		return "Claude Code"
	elseif string.find(command, "codex", 1, true) then
		return "Codex"
	end
	return if program == "" then "agent" else program
end

local function text_of(value: any, max_bytes: number?): string
	if type(value) ~= "string" then
		return ""
	end
	return if max_bytes then Guard.clip_bytes(value, max_bytes) else value
end

--- The bots of a decoded `bots.json` (`{"v": 1, "bots": [{"handle", "name", "pane"?}]}`).
function Talk.bots_of(doc: any): { Bot }
	local bots: { Bot } = {}
	local list = if type(doc) == "table" then doc.bots else nil
	if type(list) ~= "table" then
		return bots
	end
	for _, entry in list do
		if type(entry) == "table" and type(entry.handle) == "string" and entry.handle ~= "" then
			table.insert(bots, {
				handle = entry.handle,
				name = if type(entry.name) == "string" and entry.name ~= "" then entry.name else entry.handle,
				pane = if type(entry.pane) == "number" then pane_key(entry.pane) else nil,
			})
		end
	end
	table.sort(bots, function(a, b)
		return a.handle < b.handle
	end)
	return bots
end

function Talk.new(options: Options): Engine
	local state = if type(options.state) == "table" then options.state else {}
	local self = setmetatable({
		store = Store.new(options.rows, if type(state.last_id) == "number" then state.last_id else nil),
		agents = {},
		windows = {},
		gone = {},
		bots = {},
		stepped = {},
		marks = {},
		outcomes = {},
		notices = {},
		dir_dirty = false,
		state_dirty = false,
		wake = options.wake,
	}, Talk)
	if type(state.stepped) == "table" then
		for id, at in state.stepped do
			if type(id) == "string" and type(at) == "number" then
				self.stepped[id] = at
			end
		end
	end
	if type(state.marks) == "table" then
		for key, mark in state.marks do
			if type(key) == "string" and type(mark) == "table" and type(mark.at) == "number" and type(mark.hash) == "string" then
				self.marks[key] = { at = mark.at, hash = mark.hash }
			end
		end
	end
	-- The last run's agents keep their handles; those listed stay listed until a window reports.
	local doc = options.directory
	if type(doc) == "table" then
		local restored: WindowRecord = { at = options.now, panes = {} }
		local function keep(entry: any, handle: any, live: boolean)
			local key = if type(entry.pane) == "string" then entry.pane else ""
			local pane = tonumber(key)
			if pane == nil or string.find(key, "^%d+$") == nil or type(handle) ~= "string" or handle == "" then
				return
			end
			self.agents[key] = {
				key = key,
				pane = pane,
				id = "pane:" .. key,
				handle = handle,
				seen_at = options.now,
				title = text_of(entry.title),
				folder = text_of(entry.folder),
				model = text_of(entry.model),
				state = text_of(entry.state),
				engine = if type(entry.engine) == "string" then entry.engine else "agent",
				last_message = text_of(entry.last_message),
				live = live,
			}
			if live then
				restored.panes[key] = true
			else
				self.gone[key] = options.now
			end
		end
		if type(doc.agents) == "table" then
			for _, entry in doc.agents do
				if type(entry) == "table" then
					keep(entry, entry.handle, true)
				end
			end
		end
		if type(doc.reserved) == "table" then
			for key, handle in doc.reserved do
				if self.agents[key] == nil then
					keep({ pane = key }, handle, false)
				end
			end
		end
		if next(restored.panes) ~= nil then
			self.windows[RESTORED] = restored
		end
	end
	return self
end

-- The directory.

local function bot_side(bot: Bot): Side
	return { id = "bot:" .. bot.handle, handle = bot.handle, title = bot.name, engine = "bot", bot = true }
end

local function agent_side(agent: Agent): Side
	return { id = agent.id, handle = agent.handle, title = agent.title, engine = agent.engine, bot = false }
end

--- The bot whose own agent runs in pane `key`.
local function bot_in(self: Engine, key: string): Bot?
	for _, bot in self.bots do
		if bot.pane == key then
			return bot
		end
	end
	return nil
end

--- The agents some window lists now, by handle. A bot's own pane is the bot, not one more agent.
function Talk.live(self: Engine): { Agent }
	local out: { Agent } = {}
	for key, agent in self.agents do
		if agent.live and agent.handle ~= "" and bot_in(self, key) == nil then
			table.insert(out, agent)
		end
	end
	table.sort(out, function(a, b)
		return a.handle < b.handle
	end)
	return out
end

-- Who a message can go to: the bots, then the live agents, `except` left out.
local function sides(self: Engine, except: string?): { Side }
	local out: { Side } = {}
	for _, bot in self.bots do
		table.insert(out, bot_side(bot))
	end
	for _, agent in Talk.live(self) do
		table.insert(out, agent_side(agent))
	end
	for i, side in out do
		if side.id == except then
			table.remove(out, i)
			break
		end
	end
	return out
end

-- Finds a side by its handle (a leading @ is fine), its pane id, or its title when that is unambiguous.
local function resolve(self: Engine, asked: string, except: string?): (Side?, string?)
	local all = sides(self, except)
	local name = trim((string.gsub(trim(asked), "^@", "")))
	if name == "" then
		-- An empty name would match an agent whose pane has no title.
		return nil, "to is empty."
	end
	local lower = string.lower(name)
	for _, side in all do
		if side.handle == lower then
			return side, nil
		end
	end
	for _, side in all do
		if side.id == "pane:" .. name or string.lower(side.title) == lower then
			return side, nil
		end
	end
	local named: { string } = {}
	local found: Side? = nil
	for _, side in all do
		if string.find(string.lower(side.title), lower, 1, true) then
			table.insert(named, side.handle)
			found = side
		end
	end
	if #named == 1 then
		return found, nil
	elseif #named > 1 then
		return nil, `"{asked}" matches more than one agent; use its handle: {table.concat(named, ", ")}.`
	end
	local list: { string } = {}
	for _, side in all do
		table.insert(list, `{side.handle} ({side.title})`)
	end
	return nil, `No agent called "{asked}". Agents: {if #list > 0 then table.concat(list, ", ") else "none"}.`
end

-- Who writes from pane `key`: the bot whose pane it is, else the agent Tern lists there.
local function sender(self: Engine, key: string): Side?
	local bot = bot_in(self, key)
	if bot then
		return bot_side(bot)
	end
	local agent = self.agents[key]
	return if agent and agent.handle ~= "" then agent_side(agent) else nil
end

local function taken(self: Engine): { [string]: boolean }
	local out: { [string]: boolean } = {}
	for _, agent in self.agents do
		if agent.handle ~= "" then
			out[agent.handle] = true
		end
	end
	for _, bot in self.bots do
		out[bot.handle] = true
	end
	return out
end

-- Which panes are listed now; a pane listed by no window keeps its handle while messages wait for it.
local function refresh(self: Engine, now: number)
	local live: { [string]: boolean } = {}
	for window, record in self.windows do
		if now - record.at > Talk.WINDOW_TTL_MS then
			self.windows[window] = nil
		else
			for key in record.panes do
				live[key] = true
			end
		end
	end
	for key, agent in self.agents do
		if live[key] then
			self.gone[key] = nil
			if not agent.live then
				agent.live = true
				self.dir_dirty = true
			end
		else
			if agent.live then
				agent.live = false
				self.dir_dirty = true
			end
			local since = self.gone[key] or now
			self.gone[key] = since
			if now - since > Talk.GONE_GRACE_MS and not self.store:waits(agent.id) then
				self.agents[key] = nil
				self.gone[key] = nil
				self.dir_dirty = true
				if self.marks[key] or self.stepped[agent.id] then
					self.marks[key] = nil
					self.stepped[agent.id] = nil
					self.state_dirty = true
				end
			end
		end
	end
	-- A pane gets its handle once a window that knows its title reported it: a window that only lists the
	-- pane must not name it. One nobody can title gets the handle of what it runs. The older pane first.
	local fresh: { Agent } = {}
	for _, agent in self.agents do
		if agent.handle == "" and (agent.title ~= "" or now - agent.seen_at >= Talk.HANDLE_WAIT_MS) then
			table.insert(fresh, agent)
		end
	end
	table.sort(fresh, function(a, b)
		return a.pane < b.pane
	end)
	for _, agent in fresh do
		agent.handle = Handles.free(Handles.base(agent.title, agent.engine), taken(self))
		self.dir_dirty = true
	end
end

--- A window's agents, all of them (`cx.agents:list()` rows, with the pane's title when that window knows it).
--- A new pane gets its handle once it has a title, and keeps it while it lives.
function Talk.report(self: Engine, window: string, list: { any }, now: number)
	local record: WindowRecord = { at = now, panes = {} }
	for _, info in list do
		if type(info) == "table" and type(info.pane) == "number" then
			local key = pane_key(info.pane)
			record.panes[key] = true
			local agent = self.agents[key]
			if agent == nil then
				agent = {
					key = key,
					pane = info.pane,
					id = "pane:" .. key,
					handle = "",
					seen_at = now,
					title = "",
					folder = "",
					model = "",
					state = "",
					engine = "",
					last_message = "",
					live = true,
				}
				self.agents[key] = agent
			end
			local state = text_of(info.state)
			if state ~= agent.state then
				-- It may be free now: ask it again at once.
				for _, row in self.store.rows do
					if row.state == "pending" and row.to_agent == agent.id and row.retry_at then
						self.store:set(row, { retry_at = false })
					end
				end
			end
			-- A window that does not show the pane has no title for it: the one known stays.
			local title = text_of(info.title, 200)
			local seen: { [string]: string } = {
				title = if title == "" then agent.title else title,
				folder = text_of(info.cwd, 400),
				model = text_of(info.model, 100),
				state = state,
				engine = engine_of(info),
				last_message = text_of(info.last_message, 4000),
			}
			local target = agent :: any
			for field, value in seen do
				if target[field] ~= value then
					target[field] = value
					self.dir_dirty = true
				end
			end
		end
	end
	self.windows[window] = record
	self.windows[RESTORED] = nil
	refresh(self, now)
end

--- A window asked again; false when the engine has no report of it (it should send one).
function Talk.touch(self: Engine, window: string, now: number): boolean
	local record = self.windows[window]
	if record == nil then
		return false
	end
	record.at = now
	return true
end

function Talk.set_bots(self: Engine, bots: { Bot })
	local function signature(list: { Bot }): string
		local parts: { string } = {}
		for _, bot in list do
			table.insert(parts, `{bot.handle}\0{bot.name}\0{bot.pane or ""}`)
		end
		return table.concat(parts, "\1")
	end
	if signature(bots) ~= signature(self.bots) then
		self.bots = bots
		self.dir_dirty = true
	end
end

--- What `agents.json` holds: the agents and bots a caller can write to, the handles kept for closed panes,
--- and per sender pane what it wrote that has not arrived.
function Talk.directory(self: Engine, now: number): { [string]: any }
	local agents: { any } = {}
	for _, agent in Talk.live(self) do
		table.insert(agents, {
			pane = agent.key,
			handle = agent.handle,
			title = agent.title,
			folder = agent.folder,
			model = agent.model,
			state = agent.state,
			engine = agent.engine,
			last_message = agent.last_message,
		})
	end
	local reserved: { [string]: string } = {}
	for key, agent in self.agents do
		if not agent.live and agent.handle ~= "" then
			reserved[key] = agent.handle
		end
	end
	local bots: { any } = {}
	for _, bot in self.bots do
		table.insert(bots, { handle = bot.handle, name = bot.name, pane = bot.pane })
	end
	local undelivered: { [string]: { any } } = {}
	for _, row in self.store.rows do
		-- A message a window took is still on its way as far as its sender is concerned.
		local state: string = if row.state == "handed" then "pending" else row.state
		local open = state == "pending" or state == "held"
		if row.kind == "message" and row.from_agent and (open or (state == "failed" and now - row.at < Talk.FAILED_SHOWN_MS)) then
			local key = key_of(row.from_agent)
			if key == nil then
				for _, bot in self.bots do
					if "bot:" .. bot.handle == row.from_agent then
						key = bot.pane
					end
				end
			end
			if key then
				local list = undelivered[key] or {}
				undelivered[key] = list
				table.insert(list, {
					to = row.to,
					state = state,
					note = row.note,
					at = row.at,
				})
			end
		end
	end
	return { v = 1, at = now, agents = agents, bots = bots, reserved = reserved, undelivered = undelivered }
end

--- What `state.json` holds: what the rows do not say and a reload must not forget. `last_id` keeps ids from
--- starting over, `stepped` and `marks` keep the loop guard's count where it was.
function Talk.state(self: Engine): { [string]: any }
	return { v = 1, last_id = self.store.seq, stepped = self.stepped, marks = self.marks }
end

-- Sending.

-- The handle a side of a thread goes by: its own now, else the one it last wrote or was written to with.
local function handle_of(self: Engine, id: string): string
	if id == Guard.OWNER then
		return Guard.OWNER
	end
	local key = key_of(id)
	local agent = if key then self.agents[key] else nil
	if agent then
		return agent.handle
	end
	for i = #self.store.rows, 1, -1 do
		local row = self.store.rows[i]
		if row.from_agent == id then
			return row.from
		elseif row.to_agent == id then
			return row.to
		end
	end
	return (string.gsub(id, "^bot:", ""))
end

local function answer(self: Engine, row: Store.Row, ok: boolean, state: string, text: string): Outcome
	local outcome: Outcome = { ok = ok, state = state, text = text, ref = row.ref }
	if row.ref then
		-- The sender's server still waits: it hears the first thing that became of the message.
		table.insert(self.outcomes, outcome)
		self.store:set(row, { ref = false })
	end
	self.dir_dirty = true
	return outcome
end

local function fail(self: Engine, row: Store.Row, note: string): Outcome
	self.store:set(row, { state = "failed", note = note, window = false, handed_at = false, retry_at = false })
	return answer(self, row, false, "failed", `Not delivered to @{row.to}: {note}`)
end

local function notice(self: Engine, thread: string, from: string, text: string, code: string, now: number)
	self.store:add({ at = now, thread = thread, kind = "notice", from = from, to = "", text = text, state = "delivered", note = code })
end

-- The text the receiver reads.
local function formatted(self: Engine, row: Store.Row): string
	local about: string? = nil
	if row.from_agent == nil and row.to_agent then
		local a, b = Guard.sides(row.thread)
		if a ~= Guard.OWNER and b ~= Guard.OWNER then
			about = handle_of(self, if a == row.to_agent then b else a)
		end
	end
	return Guard.format({ from = row.from, engine = row.from_engine, text = row.text, about = about })
end

local function wake_bot(self: Engine, row: Store.Row, now: number): Outcome
	local problem = self.wake({
		v = 1,
		id = string.format("talk-%.0f-%d", now, row.id),
		handle = row.to,
		text = Guard.clip_bytes(formatted(self, row), Talk.WAKE_MAX_BYTES),
		from = row.from,
	})
	if problem then
		return fail(self, row, `the bot's wake file could not be written ({problem}).`)
	end
	self.store:set(row, { state = "delivered", delivered_at = now, note = "Woke the bot." })
	return answer(self, row, true, "woken", `@{row.to} is a bot without a pane: it is being woken with your message.`)
end

-- Whether the loop guard holds one more message between the thread's two agents: a held thread holds every
-- new one; else `Guard.check` decides, and the message that trips it starts the hold (`first`).
local function hold(self: Engine, thread: string, now: number): { note: string, reason: string, first: boolean }?
	local held = self.store:held(thread)[1]
	if held then
		return { note = held.note or Guard.QUIET_NOTE, reason = "", first = false }
	end
	local a, b = Guard.sides(thread)
	local since = math.max(self.store:owner_since(thread), self.stepped[a] or 0, self.stepped[b] or 0)
	local verdict = Guard.check(self.store:agent_times(thread), now, since)
	if verdict.ok then
		return nil
	end
	local reason: string = verdict.reason or "quiet"
	return { note = verdict.note or Guard.QUIET_NOTE, reason = reason, first = true }
end

-- Stores a message and sets it on its way: held, to a bot's wake file, or pending for its receiver's window.
local function post(self: Engine, from: Side?, to: Side, text: string, now: number, ref: string?, thread: string?): Outcome
	local fields: { [string]: any } = {
		at = now,
		thread = thread or Guard.thread(if from then from.id else Guard.OWNER, to.id),
		kind = "message",
		from = if from then from.handle else Guard.OWNER,
		from_agent = if from then from.id else nil,
		from_engine = if from then from.engine else nil,
		to = to.handle,
		to_agent = to.id,
		to_engine = to.engine,
		text = Guard.clip(text),
		ref = ref,
	}
	if from then
		local held = hold(self, fields.thread, now)
		if held and #self.store:held(fields.thread) >= Talk.MAX_HELD then
			-- Enough waits for the owner already: the sender hears the same, and nothing more piles up.
			local refused: Outcome = { ok = false, state = "held", text = Guard.held_text(held.note), ref = ref }
			if ref then
				table.insert(self.outcomes, refused)
			end
			return refused
		end
		if held then
			fields.state, fields.note = "held", held.note
			local row = self.store:add(fields)
			if held.first then
				notice(self, row.thread, "talk", `Talk held this conversation: {held.note} It goes on when the owner lets it.`, "held:" .. held.reason, now)
				table.insert(self.notices, {
					id = "held:" .. row.thread,
					title = `@{row.from} and @{row.to} were held`,
					body = held.note .. " Open Talk to let them go on or to drop what waits.",
				})
			end
			return answer(self, row, false, "held", Guard.held_text(held.note))
		end
	end
	fields.state, fields.queued_at = "pending", now
	local row = self.store:add(fields)
	self.dir_dirty = true
	if to.bot then
		return wake_bot(self, row, now)
	end
	return { ok = true, state = "pending", text = `Queued for @{row.to}.` }
end

--- A request an agent's server left in the outbox: `{id, at, from_pane, to, text}`. What became of it follows
--- in `outcomes` under its id, at once or when a window reports.
function Talk.intake(self: Engine, request: any, now: number)
	if type(request) ~= "table" or type(request.id) ~= "string" or string.find(request.id, "^[%w%-]+$") == nil or #request.id > 80 then
		return
	end
	if type(request.at) ~= "number" or now - request.at > Talk.REQUEST_TTL_MS then
		return
	end
	local ref: string = request.id
	local function refuse(text: string)
		table.insert(self.outcomes, { ok = false, state = "failed", text = text, ref = ref })
	end
	local key = if type(request.from_pane) == "string" then request.from_pane else ""
	local from = sender(self, key)
	if from == nil then
		return refuse(`Tern lists no agent in your pane ({key}), so there is nobody to send as. agent_list and agent_read still work.`)
	end
	local text = if type(request.text) == "string" then trim(request.text) else ""
	if text == "" then
		return refuse("text is empty.")
	end
	local to, problem = resolve(self, if type(request.to) == "string" then request.to else "", from.id)
	if to == nil then
		return refuse(problem or "No such agent.")
	end
	post(self, from, to, text, now, ref, nil)
end

--- The owner writes as themself to an agent or a bot; with `thread`, a thread between that agent and another,
--- into it. Either way it starts the loop guard's count over for that agent's threads.
function Talk.owner_send(self: Engine, to: string, text: string, now: number, thread: string?): Outcome
	local body = trim(text)
	if body == "" then
		return { ok = false, state = "failed", text = "text is empty." }
	end
	local target, problem = resolve(self, to, nil)
	if target == nil then
		return { ok = false, state = "failed", text = problem or "No such agent." }
	end
	local pair: string? = nil
	if thread then
		local a, b = Guard.sides(thread)
		if a ~= Guard.OWNER and b ~= Guard.OWNER and (a == target.id or b == target.id) then
			pair = thread
		end
	end
	return post(self, nil, target, body, now, nil, pair)
end

-- Delivering.

--- The messages `window` should deliver now: those whose receiver it listed, one at a time per receiver, in
--- the order they were written. Each is handed out once; the caller stores that before it lets them go.
function Talk.take(self: Engine, window: string, now: number): { Delivery }
	local out: { Delivery } = {}
	local record = self.windows[window]
	if record == nil then
		return out
	end
	local behind: { [string]: boolean } = {}
	for _, row in self.store.rows do
		if row.state == "handed" and row.to_agent then
			behind[row.to_agent] = true
		end
	end
	for _, row in self.store.rows do
		if #out >= Talk.MAX_DELIVERIES then
			break
		end
		if row.state == "pending" and row.to_agent and not behind[row.to_agent] then
			-- Whether or not it can go now, later ones for the same receiver wait behind it.
			behind[row.to_agent] = true
			local key = key_of(row.to_agent)
			local agent = if key then self.agents[key] else nil
			if agent and record.panes[agent.key] and (row.retry_at or 0) <= now then
				local from_key = key_of(row.from_agent)
				local from = if from_key then self.agents[from_key] else nil
				local attempt = (row.attempt or 0) + 1
				self.store:set(row, { state = "handed", window = window, handed_at = now, attempt = attempt })
				table.insert(out, {
					id = row.id,
					attempt = attempt,
					pane = agent.pane,
					text = formatted(self, row),
					check = row.from_agent ~= nil,
					from_pane = if from then from.pane else nil,
				})
			end
		end
	end
	return out
end

--- Takes back what `take` handed out and could not be stored: nothing left the host.
function Talk.untake(self: Engine, deliveries: { Delivery })
	for _, delivery in deliveries do
		local row = self.store:get(delivery.id)
		if row and row.state == "handed" then
			self.store:set(row, { state = "pending", window = false, handed_at = false })
		end
	end
end

-- What a window saw of a pane's transcript when it delivered. The first sight of a pane is where counting
-- starts; a different owner-typed message later is the owner stepping in for that agent's conversations.
-- The same message seen again, however long its turn, is not.
local function look(self: Engine, seen: any, now: number)
	if type(seen) ~= "table" or type(seen.pane) ~= "number" or type(seen.hash) ~= "string" then
		return
	end
	local key = pane_key(seen.pane)
	local at: number = if type(seen.at) == "number" then seen.at else 0
	local last = self.marks[key]
	if last and last.hash == seen.hash and (last.at == at or last.at == 0 or at == 0) then
		return
	end
	self.marks[key] = { at = at, hash = seen.hash }
	self.state_dirty = true
	if last and seen.hash ~= "" then
		local bot = bot_in(self, key)
		self.stepped[if bot then "bot:" .. bot.handle else "pane:" .. key] = now
	end
end

--- What `window` says became of the messages it took: `{id, attempt, status, seen?, error?}` with `status`
--- as `cx.agents:try_ask` gave it and `seen` what it found in the two agents' transcripts (`{pane, at, hash}`
--- each). A result counts only for the hand-out it answers: the same window, the same attempt.
function Talk.settle(self: Engine, window: string, results: { any }, now: number)
	for _, result in results do
		local row = if type(result) == "table" and type(result.id) == "number" then self.store:get(result.id) else nil
		if row and row.state == "handed" and row.window == window and row.attempt == result.attempt then
			if type(result.seen) == "table" and row.from_agent and row.to_agent then
				for _, seen in result.seen do
					look(self, seen, now)
				end
			end
			local status = result.status
			if status == "accepted" or status == "queued" then
				self.store:set(row, { state = "delivered", delivered_at = now, window = false, handed_at = false, retry_at = false })
				answer(self, row, true, "delivered", `Sent to @{row.to}; it reads it once its current turn ends.`)
			elseif status == "busy" then
				local tries = (row.tries or 0) + 1
				self.store:set(row, {
					state = "pending",
					tries = tries,
					retry_at = now + RETRY_MS[math.min(tries, #RETRY_MS)],
					window = false,
					handed_at = false,
				})
				answer(self, row, true, "queued", `Queued for @{row.to}: it is busy and gets your message when its turn ends.`)
			elseif status == "exited" then
				fail(self, row, "it has exited or its pane is closed.")
			else
				fail(self, row, `Tern could not take it ({if type(result.error) == "string" then result.error else tostring(status)}).`)
			end
		end
	end
end

--- Time passed: a pane nobody lists any more fails what waits for it, a receiver busy for ten minutes too,
--- and a message a window took and never reported on is given up (it is not handed out again).
function Talk.tick(self: Engine, now: number)
	refresh(self, now)
	for _, row in self.store.rows do
		if row.state == "handed" then
			if now - (row.handed_at or now) > Talk.HANDED_LIMIT_MS then
				fail(self, row, "the window that took it never said what became of it; it may or may not have arrived.")
			end
		elseif row.state == "pending" and row.to_agent then
			local key = key_of(row.to_agent)
			if key then
				local since = self.gone[key]
				if self.agents[key] == nil or (since and now - since > Talk.GONE_GRACE_MS) then
					fail(self, row, "no Tern window lists it any more: it exited or its pane is closed.")
				elseif now - (row.queued_at or row.at) > Talk.BUSY_LIMIT_MS then
					fail(self, row, if row.tries then "it stayed busy for ten minutes." else "no Tern window delivered it within ten minutes.")
				end
			end
		end
	end
end

-- The owner.

local function release(self: Engine, thread: string)
	table.insert(self.notices, { id = "held:" .. thread, clear = true })
	self.dir_dirty = true
end

--- The owner lets a held thread go on: its held messages go out in order, and the count starts over.
function Talk.resume(self: Engine, thread: string, now: number): (boolean, string)
	local held = self.store:held(thread)
	if #held == 0 then
		return false, "Nothing in this conversation waits for you any more."
	end
	notice(self, thread, Guard.OWNER, "The owner let the conversation go on.", "resumed", now)
	release(self, thread)
	for _, row in held do
		self.store:set(row, { state = "pending", note = false, queued_at = now })
		if string.sub(row.to_agent or "", 1, 4) == "bot:" then
			wake_bot(self, row, now)
		end
	end
	return true, `{#held} held {if #held == 1 then "message" else "messages"} released.`
end

--- The owner drops what a held thread holds: nothing of it reaches the receiver.
function Talk.drop(self: Engine, thread: string, now: number): (boolean, string)
	local held = self.store:held(thread)
	if #held == 0 then
		return false, "Nothing in this conversation waits for you any more."
	end
	for _, row in held do
		self.store:set(row, { state = "dropped", note = "Dropped by the owner." })
	end
	notice(self, thread, Guard.OWNER, "The owner dropped the held messages.", "dropped", now)
	release(self, thread)
	return true, `{#held} held {if #held == 1 then "message" else "messages"} dropped.`
end

--- Lets every held thread go on; how many there were.
function Talk.resume_all(self: Engine, now: number): number
	local threads: { string } = {}
	for _, row in self.store.rows do
		if row.state == "held" and table.find(threads, row.thread) == nil then
			table.insert(threads, row.thread)
		end
	end
	for _, thread in threads do
		Talk.resume(self, thread, now)
	end
	return #threads
end

--- The threads by their latest row, newest first.
function Talk.threads(self: Engine, limit: number): { ThreadView }
	local by: { [string]: ThreadView } = {}
	local out: { ThreadView } = {}
	for i = #self.store.rows, 1, -1 do
		local row = self.store.rows[i]
		local view = by[row.thread]
		if view == nil then
			local a, b = Guard.sides(row.thread)
			view = { key = row.thread, a = handle_of(self, a), b = handle_of(self, b), last = row, count = 0, pending = 0, held = 0 }
			by[row.thread] = view
			table.insert(out, view)
		end
		if row.kind == "message" then
			view.count += 1
			if view.last.kind ~= "message" then
				view.last = row
			end
			if row.state == "held" then
				view.held += 1
			elseif row.state == "pending" or row.state == "handed" then
				view.pending += 1
			end
		end
	end
	for i = #out, limit + 1, -1 do
		out[i] = nil
	end
	return out
end

--- The agents a thread's sides are, by handle, that the owner can write to now.
function Talk.writable(self: Engine, thread: string?): { string }
	local out: { string } = {}
	local all = sides(self, nil)
	if thread then
		local a, b = Guard.sides(thread)
		for _, side in all do
			if side.id == a or side.id == b then
				table.insert(out, side.handle)
			end
		end
	end
	for _, side in all do
		if table.find(out, side.handle) == nil then
			table.insert(out, side.handle)
		end
	end
	return out
end

return Talk
