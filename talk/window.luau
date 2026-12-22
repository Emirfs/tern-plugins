--!strict
-- Talk, window half: tells the host half which agents this window sees, carries out the deliveries the host
-- hands it (`cx.agents:try_ask`) and says what became of each. Also the commands and Carly's exports.
--
-- Nothing here decides anything: the host half owns the store, the guard and the queue, and hands a message to
-- one window once. This half keeps only what the host has not confirmed yet.

local Guard = require("./lib/guard")

local KIND = "talk.threads"
local TICK_MS = 1000
-- The agents are reported when they changed, and at least this often.
local REPORT_MS = 30000
local SEND_TIMEOUT_MS = 5000
-- How far back the newest message the owner typed to an agent is looked for. A transcript shorter than this
-- is read whole, so a message's place in it is its place for good.
local TRANSCRIPT_LAST = 200

--- What a pane's transcript shows of the owner: the newest user message that is not Talk's, as its place
--- (0 when the transcript is longer than what was read) and a hash of its text (`""` when there is none).
type Seen = { pane: number, at: number, hash: string }
type Result = { id: number, attempt: number, status: string, seen: { Seen }?, error: string? }

local last_signature = ""
local last_report = -math.huge
-- The host has no report of this window (it started again): send one whatever changed.
local wanted = true
local in_flight = false
-- What became of deliveries, until the host has heard it.
local unconfirmed: { [number]: Result } = {}

--- This window's agents as the host wants them, and what a change is told by. An agent's last message is
--- sent along but is no change by itself: it would report every second while an agent writes.
local function agents(cx: WindowCx): ({ any }, string)
	local list: { any } = {}
	local parts: { string } = {}
	for _, agent in cx.agents:list() do
		-- A pane this window does not show has no title here: none is sent, the host keeps what another
		-- window told it.
		local title: string? = (agent :: any).title
		if type(title) ~= "string" then
			local ok, info = pcall(function()
				return cx.session:pane(agent.pane)
			end)
			title = if ok and info then info.title else nil
		end
		if title == "" then
			title = nil
		end
		local omp = agent.omp_session_file ~= nil
		table.insert(list, {
			pane = agent.pane,
			title = title,
			cwd = agent.cwd,
			model = agent.model,
			state = agent.state,
			command = agent.command,
			omp = omp,
			last_message = agent.last_message,
		})
		table.insert(parts, string.format("%.0f\0%s\0%s\0%s\0%s\0%s\0%s", agent.pane, title or "", agent.cwd, agent.model or "", agent.state, agent.command or "", tostring(omp)))
	end
	table.sort(parts)
	return list, table.concat(parts, "\1")
end

--- The newest message the owner typed in `pane`'s transcript; nil for an agent without one (only omp has a
--- transcript). The host half compares it with what it saw last: the same prompt, still the newest for a whole
--- long turn, is the owner stepping in once, not at every delivery.
local function seen_in(cx: WindowCx, pane: number): Seen?
	local ok, messages = pcall(function()
		return cx.agents:transcript(pane, { last = TRANSCRIPT_LAST })
	end)
	if not ok or #messages == 0 then
		return nil
	end
	for i = #messages, 1, -1 do
		local message = messages[i]
		if message.role == "user" and not Guard.is_talk(message.text) then
			return { pane = pane, at = if #messages < TRANSCRIPT_LAST then i else 0, hash = tern.sha256(message.text) }
		end
	end
	return { pane = pane, at = 0, hash = "" }
end

local function deliver(cx: WindowCx, delivery: any): Result
	local seen: { Seen }? = nil
	if delivery.check == true then
		local found: { Seen } = {}
		for _, pane in { delivery.pane, delivery.from_pane } do
			local one = if type(pane) == "number" then seen_in(cx, pane) else nil
			if one then
				table.insert(found, one)
			end
		end
		seen = if #found > 0 then found else nil
	end
	local attempt: number = if type(delivery.attempt) == "number" then delivery.attempt else 0
	local ok, answer = pcall(function()
		return cx.agents:try_ask(delivery.pane, delivery.text)
	end)
	if not ok then
		return { id = delivery.id, attempt = attempt, status = "error", seen = seen, error = tostring(answer) }
	end
	return { id = delivery.id, attempt = attempt, status = answer.status, seen = seen }
end

local function talk_pane(cx: WindowCx): number?
	for _, pane in cx.session:panes() do
		if pane.block == KIND and not pane.parked then
			return pane.pane
		end
	end
	return nil
end

local function notify(cx: WindowCx, notice: any)
	if type(notice.id) ~= "string" then
		return
	end
	if notice.clear == true then
		cx:remove_notification(notice.id)
	elseif type(notice.title) == "string" then
		local body = if type(notice.body) == "string" then notice.body else nil
		-- Nothing posts while Tern is in front: say it there instead.
		if not cx:notify({ title = notice.title, body = body, id = notice.id, pane = talk_pane(cx) }) then
			cx:toast("warning", notice.title, body)
		end
	end
end

local function sync(cx: WindowCx)
	if in_flight then
		return
	end
	local list, signature = agents(cx)
	local now = tern.now()
	local reporting = wanted or signature ~= last_signature or now - last_report >= REPORT_MS
	local results: { Result } = {}
	for _, result in unconfirmed do
		table.insert(results, result)
	end
	local message = {
		op = "sync",
		window = cx:window_key(),
		agents = if reporting then tern.json.array(list) else nil,
		results = if #results > 0 then results else nil,
	}
	local ok, pending = pcall(function()
		return cx.hosts:send(nil, message, { timeout_ms = SEND_TIMEOUT_MS })
	end)
	if not ok then
		return
	end
	in_flight = true
	pending:next(function(answer: any, problem: string?, fresh: WindowCx?)
		in_flight = false
		if problem ~= nil or type(answer) ~= "table" or answer.error ~= nil then
			-- The host half is away (a reload, a host without the plugin): try again, with everything.
			wanted = true
			return
		end
		if reporting then
			last_signature, last_report = signature, now
		end
		wanted = answer.want == true
		for _, result in results do
			if unconfirmed[result.id] == result then
				unconfirmed[result.id] = nil
			end
		end
		if fresh == nil then
			return
		end
		if type(answer.notices) == "table" then
			for _, notice in answer.notices do
				notify(fresh, notice)
			end
		end
		local delivered = false
		if type(answer.deliveries) == "table" then
			for _, delivery in answer.deliveries do
				if type(delivery) == "table" and type(delivery.id) == "number" and type(delivery.pane) == "number" and type(delivery.text) == "string" then
					unconfirmed[delivery.id] = deliver(fresh, delivery)
					delivered = true
				end
			end
		end
		if delivered or (wanted and not reporting) then
			-- The sender waits for the outcome, the host for this window's agents: now, not at the next tick.
			sync(fresh)
		end
	end)
end

local function tick(cx: WindowCx?)
	tern.timer(TICK_MS, tick)
	if cx then
		sync(cx)
	end
end
tern.timer(TICK_MS, tick)

-- A receiver that became free takes what waits for it at once.
tern.on("agent_state", function(_ev: any, cx: WindowCx)
	sync(cx)
end)

-- Commands.

tern.command({
	id = "open",
	title = "Talk: open",
	icon = "sparkle",
	run = function(cx: WindowCx)
		local pane = talk_pane(cx)
		if pane then
			cx.layout:focus(pane)
		elseif cx:new_block(KIND, nil, "beside") == nil then
			cx:toast("error", "Talk is not loaded on this host", "Reload the plugins, then try again.")
		end
	end,
})

tern.command({
	id = "resume-all",
	title = "Talk: resume everything held",
	icon = "sparkle",
	run = function(cx: WindowCx)
		cx.hosts:send(nil, { op = "resume_all" }, { timeout_ms = SEND_TIMEOUT_MS }):next(function(answer: any, problem: string?, fresh: WindowCx?)
			if fresh == nil then
				return
			elseif problem ~= nil or type(answer) ~= "table" or type(answer.count) ~= "number" then
				fresh:toast("error", "Talk did not answer", problem)
			elseif answer.count == 0 then
				fresh:toast("info", "Talk holds nothing")
			else
				fresh:toast("success", `Talk let {answer.count} {if answer.count == 1 then "conversation" else "conversations"} go on`)
			end
		end)
	end,
})

-- Carly.

-- An export gets its arguments, then a fresh cx and the call: Carly may pass fewer arguments than the
-- signature names.
local function split(...: any): ({ any }, WindowCx, ExportCall)
	local all = table.pack(...)
	local args: { any } = {}
	for i = 1, all.n - 2 do
		args[i] = all[i]
	end
	return args, all[all.n - 1], all[all.n]
end

-- Asks the host half and answers the call with `pick(answer)`, later.
local function ask(cx: WindowCx, call: ExportCall, message: any, pick: (answer: any) -> (any, string?)): any
	cx.hosts:send(nil, message, { timeout_ms = SEND_TIMEOUT_MS }):next(function(answer: any, problem: string?)
		if problem ~= nil or type(answer) ~= "table" then
			call:fail(problem or "Talk's host half did not answer.")
			return
		end
		local value, refused = pick(answer)
		if refused then
			call:fail(refused)
		else
			call:reply(value)
		end
	end)
	return call:wait(SEND_TIMEOUT_MS + 1000)
end

tern.carly.export("agents", {
	sig = "agents() -> { agents: { {handle, title, folder, model, state, engine} }, bots: { {handle, name} } }",
	doc = "The agents running in Tern panes and the bots, each with the handle others write to it by.",
}, function(...: any): any
	local _, cx, call = split(...)
	return ask(cx, call, { op = "agents" }, function(answer)
		return { agents = answer.agents, bots = answer.bots }, nil
	end)
end)

tern.carly.export("send", {
	sig = "send(to: string, text: string) -> string",
	doc = "Writes to an agent (its handle, as agents() lists it) as the owner. The agent reads it once its current turn ends; a bot without a pane is woken. Writing as the owner starts the loop guard's count over for that agent's conversations.",
}, function(...: any): any
	local args, cx, call = split(...)
	if type(args[1]) ~= "string" or type(args[2]) ~= "string" then
		error("send(to, text): both are strings.", 0)
	end
	return ask(cx, call, { op = "owner_send", to = args[1], text = args[2] }, function(answer)
		if answer.ok == true then
			return answer.text, nil
		end
		return nil, if type(answer.text) == "string" then answer.text else "Talk refused the message."
	end)
end)
