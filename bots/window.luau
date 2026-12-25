--!strict
-- Window half: asks the host half for wakes and hands each one to its bot's agent (the only place that can:
-- agents are reached through a window), and tells it what the bots' agents say and do. Plus the commands, the
-- status segment, the links (`tern-bots:pane/<id>`, `tern-bots:stop/<id>`, `tern-bots:bot/<handle>/<view>`,
-- `tern-bots:beside/<handle>`) and Carly's `bots()` and `wake(handle, text)`.
--
-- Nothing is kept here: which wakes wait, which are out and what became of them is the host half's, in
-- `state.json`. For each wake it takes, this half writes what it did to `taken/<id>.json` in the same call
-- that hands the wake over, so the host knows also when this VM is reloaded right after.
--
-- Bots live on this machine: that file is in this machine's data folder, so the window always talks to the
-- local host half, whatever host it shows, and only local panes are bots' panes.

local KIND = "bots.crew"
-- The session the bots' agents get their tabs in.
local SESSION = "Bots"
local POLL_MS = 2000
local ASK_MS = 5000
-- The host this window's own machine is, as `cx.hosts` names it.
local LOCAL = "local"
-- A pane id from here up carries a remote host's tag.
local REMOTE_PANES = 2 ^ 44
local SEP = if tern.runtime.os == "windows" then "\\" else "/"
local TAKEN_DIR = tern.plugin.data .. SEP .. "taken"

type Job = {
	id: string,
	handle: string,
	name: string,
	text: string,
	pane: number?,
	deadline: number,
	start: { cwd: string, command: string, prompt: string },
}
type Outcome = { v: number, id: string, result: string, pane: number?, error: string? }

-- What the host half hears of an agent's last words, and how many steps of a working agent it is shown.
local LAST_CHARS = 16000
local STEPS_SHOWN = 5

-- The status segment's text, as the host last gave it.
local line = ""
-- The bots' panes, as the host last named them: `true` for one whose agent's steps a pane shows.
local follow: { [number]: boolean } = {}
-- The Bots panes that show one bot alone, by pane: its handle.
local alone: { [number]: string } = {}
-- When the last poll left, while its answer is still out.
local asked_at: number? = nil

local function first_line(value: any): string
	return string.match(tostring(value), "^[^\r\n]*") or ""
end

local function send(cx: WindowCx, data: any, done: (answer: any, err: string?, cx: WindowCx) -> ())
	local ok, pending = pcall(function(): Awaitable<any>
		return cx.hosts:send(LOCAL, data, { timeout_ms = ASK_MS })
	end)
	if not ok then
		done(nil, first_line(pending), cx)
		return
	end
	pending:next(function(answer: any, err: string?, fresh: WindowCx?)
		if fresh then
			done(answer, err, fresh)
		end
	end)
end

---------------------------------------------------------------------------
-- Delivering a wake

-- Starts the bot's agent as its own tab in this machine's Bots session, and puts the session and the focus
-- back where they were: a bot starting must not take the owner away from what he is looking at.
local function start(cx: WindowCx, job: Job): number
	local shown = cx.sessions:current()
	local focused = cx.session:focused()
	local here: number? = nil
	for _, host in cx.hosts:list() do
		if host.kind == "local" then
			here = host.id
		end
	end
	local home: ManagedSession? = nil
	for _, session in cx.sessions:list() do
		if session.name == SESSION and session.host == here then
			home = session
			break
		end
	end
	local ok, result = pcall(function(): number
		local how: "tab" | "replace_if_alone" = "tab"
		if not home then
			if shown.host ~= here then
				-- A session is made on the host that is shown: this machine first.
				cx.hosts:switch(LOCAL)
			end
			-- A new session comes with one empty tab: the agent takes it.
			cx.sessions:create({ name = SESSION, cwd = job.start.cwd })
			how = "replace_if_alone"
		elseif home.id ~= shown.id then
			cx.sessions:switch(home.id)
		end
		local pane = cx.agents:start({
			prompt = job.start.prompt,
			cwd = job.start.cwd,
			command = job.start.command,
			how = how,
		})
		if pane >= REMOTE_PANES then
			-- Not on this machine after all: the host half here could never see it.
			pcall(function()
				cx.agents:stop(pane)
			end)
			error("Its agent would have started on a remote host.", 0)
		end
		local tab = cx.session:tab_of(pane)
		if tab then
			cx.layout:name_tab(tab, job.name)
		end
		return pane
	end)
	pcall(function()
		if cx.sessions:current().id ~= shown.id then
			cx.sessions:switch(shown.id)
		end
		if focused and cx.session:focused() ~= focused then
			cx.layout:focus(focused)
		end
	end)
	if not ok then
		error(result, 0)
	end
	return result
end

-- Hands one wake to its bot's agent; nil when it came too late to touch (the host hands it out again).
local function deliver(cx: WindowCx, job: Job): Outcome?
	if os.time() > job.deadline then
		return nil
	end
	local outcome: Outcome = { v = 1, id = job.id, result = "failed" }
	local ok, err = (pcall :: any)(function()
		local pane = job.pane
		if pane then
			local agent: AgentBlock? = nil
			for _, block in cx.agents:list() do
				if block.pane == pane then
					agent = block
				end
			end
			if not agent then
				-- This window listed the pane a moment ago and no longer does: the host half looks again.
				outcome.result = "busy"
				return
			elseif agent.state ~= "exited" then
				local status = cx.agents:try_ask(pane, job.text).status
				if status == "accepted" or status == "queued" then
					outcome.result, outcome.pane = "asked", pane
					return
				elseif status == "busy" then
					outcome.result = "busy"
					return
				end
			end
		end
		-- No pane, or its agent has exited: a new one.
		outcome.pane = start(cx, job)
		outcome.result = "started"
	end)
	if not ok then
		outcome.result, outcome.error = "failed", first_line(err)
	end
	return outcome
end

-- The last steps of an agent's turn, from its transcript (omp only): what it said, the tools it called.
local function steps_of(cx: WindowCx, pane: number): { any }?
	local ok, messages = pcall(function(): { AgentMessage }
		return cx.agents:transcript(pane, { last = 3 })
	end)
	if not ok then
		return nil
	end
	local steps: { any } = {}
	for _, message in messages do
		if message.role == "assistant" then
			local said = string.match(message.text, "[^\r\n]+")
			if said and not string.match(said, "^%s*$") then
				table.insert(steps, { title = string.sub(said, 1, 200) })
			end
			for _, tool in message.tools do
				local name, target = tool.name or tool.title, tool.target
				table.insert(steps, {
					title = if type(name) == "string" and name ~= "" then name else "tool",
					target = if type(target) == "string" then string.sub(target, 1, 200) else nil,
				})
			end
		end
	end
	local from = math.max(1, #steps - STEPS_SHOWN + 1)
	return tern.json.array(table.move(steps, from, #steps, 1, {}))
end

local function agents(cx: WindowCx): { any }
	local seen = {}
	for _, block in cx.agents:list() do
		-- Only this machine's panes: a remote host's are not the local host half's to know.
		if block.pane < REMOTE_PANES then
			local row: { [string]: any } = { pane = block.pane, state = block.state, session = block.omp_session_file }
			local shown = follow[block.pane]
			if shown ~= nil then
				-- A bot's pane: its last words end up in its conversation when its turn ends.
				row.model = block.model
				row.last = if block.last_message then string.sub(block.last_message, 1, LAST_CHARS) else nil
				if shown and block.state == "working" then
					row.tail = steps_of(cx, block.pane)
				end
			end
			table.insert(seen, row)
		end
	end
	return tern.json.array(seen)
end

local function poll(cx: WindowCx)
	-- One poll at a time; an answer that never came does not stop the next ones for good.
	if asked_at and os.time() - asked_at < 2 * ASK_MS / 1000 then
		return
	end
	asked_at = os.time()
	send(cx, { op = "poll", window = cx:window_key(), agents = agents(cx) }, function(answer: any, _err, fresh)
		asked_at = nil
		if type(answer) ~= "table" then
			return
		end
		if type(answer.line) == "string" and answer.line ~= line then
			line = answer.line
			tern.chrome.refresh()
		end
		follow = {}
		for _, entry in if type(answer.follow) == "table" then answer.follow else {} do
			if type(entry) == "table" and type(entry.pane) == "number" then
				follow[entry.pane] = entry.tail == true
			end
		end
		alone = {}
		for _, entry in if type(answer.alone) == "table" then answer.alone else {} do
			if type(entry) == "table" and type(entry.pane) == "number" and type(entry.handle) == "string" then
				alone[entry.pane] = entry.handle
			end
		end
		local answered = false
		for _, job in if type(answer.jobs) == "table" then answer.jobs else {} do
			local outcome = deliver(fresh, job)
			if outcome then
				-- Written before anything else happens: this file is how the host knows the wake went.
				local ok, err = pcall(function()
					tern.fs.mkdir(TAKEN_DIR)
					tern.fs.write(TAKEN_DIR .. SEP .. job.id .. ".json", tern.json.encode(outcome))
				end)
				if not ok then
					tern.log.warn("bots: cannot write what became of a wake", first_line(err))
				end
				if outcome.result == "failed" then
					fresh:toast("error", `@{job.handle} could not be woken`, outcome.error)
				end
				answered = true
			end
		end
		if answered then
			-- Lets the host read the answer now, and hand out the next wake.
			poll(fresh)
		end
	end)
end

local function tick(cx: WindowCx?)
	tern.timer(POLL_MS, tick)
	if cx then
		poll(cx)
	end
end
tern.timer(500, tick)

-- An agent that starts or ends a turn changes what may go out next.
tern.on("agent_state", function(_ev: AgentStateEvent, cx: WindowCx)
	poll(cx)
end)
tern.on("agent_finished", function(_ev: AgentFinishedEvent, cx: WindowCx)
	poll(cx)
end)

tern.chrome.status(function(_pane: StatusPaneInfo): { StatusSegment }?
	if line == "" then
		return nil
	end
	return { { text = line, command = "plugin.bots.open" } }
end)

---------------------------------------------------------------------------
-- Commands, links, Carly

-- Why a request to the host half did not do what it asked; nil when it did.
local function problem_of(answer: any, err: string?): string?
	if err then
		return err
	elseif type(answer) ~= "table" then
		return "The host half did not answer."
	end
	return if type(answer.error) == "string" then answer.error else nil
end

local function report(cx: WindowCx, what: string, answer: any, err: string?): boolean
	local problem = problem_of(answer, err)
	if problem then
		cx:toast("error", what, problem)
		return false
	end
	return true
end

-- The pane of this session that shows the Bots block, if one does: the one that shows `handle` alone, else the
-- one with every bot. A pane that shows another bot alone is left to it.
local function bots_pane(cx: WindowCx, handle: string?): number?
	local all: number? = nil
	for _, pane in cx.session:panes() do
		if pane.block == KIND and not pane.parked then
			local only = alone[pane.pane]
			if only == nil then
				all = all or pane.pane
			elseif only == handle then
				return pane.pane
			end
		end
	end
	return all
end

-- Adds the panes of a tab's split tree to `out`, left to right.
local function leaves(tree: any, out: { number })
	if tree.split then
		leaves(tree[1], out)
		leaves(tree[2], out)
	elseif tree.pane then
		table.insert(out, tree.pane)
	end
end

-- `tern-bots:beside/<handle>`: that bot alone in a pane of its own, right of the last bot or box in the tab. A
-- tab that holds nothing else shares its width evenly; any other keeps the widths the owner gave it.
local function open_beside(cx: WindowCx, handle: string)
	local kinds: { [number]: string } = {}
	for _, pane in cx.session:panes() do
		if pane.block and not pane.parked then
			kinds[pane.pane] = pane.block
			if pane.block == KIND and alone[pane.pane] == handle then
				cx.layout:focus(pane.pane)
				return
			end
		end
	end
	local focused = cx.session:focused()
	local tab = focused and cx.session:tab_of(focused)
	local layout = tab and cx.session:layout(tab)
	local tiled: { number } = {}
	if layout then
		leaves(layout.root, tiled)
	end
	local last, others = focused, false
	for _, pane in tiled do
		if kinds[pane] == KIND or kinds[pane] == "boxes.panel" then
			last = pane
		else
			others = true
		end
	end
	local opened = cx:new_block(KIND, { "only", handle }, "beside", { target = last, dir = "right" })
	if opened == nil then
		cx:toast("error", "Bots could not open", "Its host half is not loaded: see Preferences › Plugins.")
		return
	end
	alone[opened] = handle
	if tab and not others then
		cx.layout:even(tab)
	end
end

-- `tern-bots:bot/<handle>` and `tern-bots:bot/<handle>/<view>`, from any plugin's pane: the Bots pane with
-- that bot picked, on that view. The host half says whether there is such a bot and such a view, and tells
-- the pane that is open; with none open, one opens for that bot.
local function show_bot(cx: WindowCx, handle: string, view: string?)
	local there = bots_pane(cx, handle)
	send(cx, { op = "show", handle = handle, view = view, pane = there }, function(answer, err, fresh)
		local problem = problem_of(answer, err)
		if problem then
			fresh:toast("warning", "That link shows no bot", problem)
		elseif there then
			fresh.layout:focus(there)
		elseif fresh:new_block(KIND, if view then { "bot", handle, view } else { "bot", handle }, "beside") == nil then
			fresh:toast("error", "Bots could not open", "Its host half is not loaded: see Preferences › Plugins.")
		end
	end)
end

tern.route.link(function(link: LinkRequest, cx: WindowCx): RouteDecision?
	local shown = string.match(link.url, "^tern%-bots:bot/(.+)$")
	if shown then
		local handle, view = string.match(shown, "^([^/]*)/?(.*)$")
		show_bot(cx, handle or "", if view and view ~= "" then view else nil)
		return { handled = true }
	end
	local beside = string.match(link.url, "^tern%-bots:beside/([%w%-]+)$")
	if beside then
		open_beside(cx, beside)
		return { handled = true }
	end
	local working = tonumber(string.match(link.url, "^tern%-bots:stop/(%d+)$"))
	if working then
		-- Stop in the pane: the agent's turn ends, its block and its conversation stay.
		if not pcall(function()
			cx.agents:interrupt(working)
		end) then
			cx:toast("info", "That pane is not in this window")
		end
		return { handled = true }
	end
	local pane = tonumber(string.match(link.url, "^tern%-bots:pane/(%d+)$"))
	if pane then
		if not pcall(function()
			cx.layout:focus(pane)
		end) then
			cx:toast("info", "That pane is not in this window")
		end
		return { handled = true }
	end
	return nil
end)

-- Shows the Bots block, opening it (with `args`) when this session has none. Returns its pane and whether
-- it was there already; nil when it could not open.
local function show(cx: WindowCx, args: { string }?): (number?, boolean)
	local there = bots_pane(cx)
	if there then
		cx.layout:focus(there)
		return there, true
	end
	local opened = cx:new_block(KIND, args, "beside")
	if opened == nil then
		cx:toast("error", "Bots could not open", "Its host half is not loaded: see Preferences › Plugins.")
	end
	return opened, false
end

tern.command({
	id = "open",
	title = "Bots: open",
	icon = "sparkle",
	run = function(cx: WindowCx)
		show(cx)
	end,
})

tern.command({
	id = "new",
	title = "Bots: new bot",
	icon = "sparkle",
	run = function(cx: WindowCx)
		-- A block opened now starts with the form; one that was there is told to show it.
		local pane, there = show(cx, { "new" })
		if pane and there then
			send(cx, { op = "form", pane = pane }, function(answer, err, fresh)
				report(fresh, "The form did not open", answer, err)
			end)
		end
	end,
})

local function pause_all(value: boolean): (cx: WindowCx) -> ()
	return function(cx: WindowCx)
		send(cx, { op = "pause_all", value = value }, function(answer, err, fresh)
			if report(fresh, "Bots did not answer", answer, err) then
				fresh:toast("info", if value then "Every bot is paused" else "The bots go on")
				poll(fresh)
			end
		end)
	end
end

tern.command({ id = "pause-all", title = "Bots: pause everything", icon = "sparkle", run = pause_all(true) })
tern.command({ id = "resume-all", title = "Bots: resume everything", icon = "sparkle", run = pause_all(false) })

-- An export gets its arguments, then a fresh cx and the call.
local function export_tail(...: any): (WindowCx, ExportCall)
	local n = select("#", ...)
	return (select(n - 1, ...)), (select(n, ...))
end

tern.carly.export("bots", {
	sig = "bots(): { { handle: string, name: string, role: string?, folder: string?, enabled: boolean?, paused: boolean?, state: string, problem: string?, job: string?, next: string?, quiet_at: string?, last_wake: { at: string, trigger: string }?, waiting: number, pane: number?, ask: { id: string, text: string, choices: { string }?, at: string }?, working_since: string? } }",
	doc = "The owner's bots: each one's role and folder, its state (off, paused, outside hours, idle, checking, waiting its turn, waiting for a window, working, needs you) and since when it works, when it next checks or fires, when its check last found nothing, its last wake and why, and the question it waits on the owner for (ask). A bot whose definition does not validate has a problem and no job. Times are UTC.",
}, function(...: any): any
	local cx, call = export_tail(...)
	send(cx, { op = "bots" }, function(answer, err, _fresh)
		local problem = problem_of(answer, err)
		if problem then
			call:fail(problem)
		else
			call:reply(answer.bots)
		end
	end)
	return call:wait(2 * ASK_MS)
end)

tern.carly.export("wake", {
	sig = "wake(handle: string, text: string): string",
	doc = "Wakes the bot @handle with a message from the owner: what it should do, in his words. It reaches a bot that is off, and does not wait for other bots to finish; a paused bot gets it when it is resumed.",
}, function(...: any): any
	local handle, text = ...
	local cx, call = export_tail(...)
	if type(handle) ~= "string" or type(text) ~= "string" then
		error("wake(handle, text) takes two strings.", 0)
	end
	send(cx, { op = "wake", handle = handle, text = text }, function(answer, err, fresh)
		local problem = problem_of(answer, err)
		if problem then
			call:fail(problem)
			return
		end
		local waits = answer.waits
		call:reply(if waits then `Queued for @{handle}; it waits because {waits}.` else `@{handle} is being woken.`)
		poll(fresh)
	end)
	return call:wait(2 * ASK_MS)
end)
