--!strict
-- Window half: the palette commands, the status segment, Carly's tools, and the boxes' agents.
--
-- It never talks to the helper itself: everything goes to the host half (`cx.hosts:send`), which holds
-- the one link to it. What the status segment and Carly's context line say is the host's summary, asked
-- for every few seconds, because a formatter cannot wait for an answer.
--
-- Agents are reached only from a window, so this half is the pane's hands there: about once a second it
-- tells the host half which agents it sees (and what the ones a Chat view shows have said), and does what
-- the answer asks: start a box's agent as a tab of the "Boxes" session, hand an agent a message, stop its
-- turn, show its pane, open a terminal in a home folder.

local Chat = require("./lib/chat")

local KIND = "boxes.panel"
local OPEN = "plugin.boxes.open"
local SUMMARY_MS = 10000
local RPC_MS = 30000
-- A board answers within a minute; a person may take longer to confirm.
local BOARD_MS = 60000
local CARLY_MS = 120000

type Args = { [string]: any }
type Summary = {
	text: string,
	tone: string?,
	context: string?,
	problem: string?,
	homes: string?,
	releases: string?,
	signingKey: boolean?,
}

local summary: Summary? = nil

---------------------------------------------------------------------------
-- Asking the host half

-- One helper call through the host half: `done(data, nil, cx)` or `done(nil, error, cx)`.
local function rpc(cx: WindowCx, name: string, args: Args?, timeout_ms: number?, done: (data: any, err: string?, cx: WindowCx) -> ())
	local limit = timeout_ms or RPC_MS
	cx.hosts:send(nil, { op = "rpc", name = name, args = args, timeout_ms = limit }, { timeout_ms = limit + 5000 }):next(function(answer, err, fresh)
		if not fresh then
			return
		end
		if err then
			done(nil, "The Boxes host half did not answer: " .. err, fresh)
		elseif type(answer) ~= "table" or answer.ok ~= true then
			done(nil, if type(answer) == "table" and type(answer.error) == "string" then answer.error else "The Boxes host half gave no answer.", fresh)
		else
			done(answer.data, nil, fresh)
		end
	end)
end

local function refresh(cx: WindowCx)
	cx.hosts:send(nil, { op = "summary" }):next(function(answer, err)
		local before = summary
		if not err and type(answer) == "table" and type(answer.text) == "string" then
			summary = answer
		elseif before then
			-- It answered before and does not now: say so instead of showing an old count.
			summary = {
				text = "Boxes: no answer",
				tone = "error",
				problem = err,
				homes = before.homes,
				releases = before.releases,
				signingKey = before.signingKey,
			}
		end
		local now = summary
		if now and (not before or before.text ~= now.text or before.tone ~= now.tone) then
			tern.chrome.refresh()
		end
	end)
end

local function poll(cx: WindowCx?)
	tern.timer(SUMMARY_MS, poll)
	if cx then
		refresh(cx)
	end
end
tern.timer(300, poll)

---------------------------------------------------------------------------
-- The boxes' agents

local AGENTS_MS = 1000
-- Slower while no pane shows a Chat view: nothing is waiting to be seen.
local AGENTS_IDLE_MS = 2500
local AGENTS_ASK_MS = 5000
-- The host this window's own machine is, as `cx.hosts` names it; a pane id from 2^44 up is a remote host's.
local LOCAL = "local"
local REMOTE_PANES = 2 ^ 44

type Job = {
	id: string,
	kind: string,
	pane: number?,
	text: string?,
	name: string?,
	cwd: string?,
	prompt: string?,
	command: string?,
}

-- What the host half last asked this window to watch, and the outcomes it has not heard yet.
local watch: { number } = {}
local results: { any } = {}
local chatting = false
local session_name = Chat.SESSION
local messages_kept = Chat.MESSAGES
local agents_asked: number? = nil

-- A file of made-up agents and conversations (`BOXES_AGENTS`, a path relative to the plugin's folder unless
-- absolute): what a test shows instead of this window's agents. With it nothing is started, asked or
-- stopped. `$HOMES` in an agent's folder stands for the homes folder, which the host half names.
local fixture: { agents: { any }, transcripts: { [string]: any } }? = nil
local homes_dir: string? = nil
do
	local path = tern.getenv("BOXES_AGENTS")
	if path and path ~= "" then
		if not (string.find(path, "^%a:[/\\]") or string.find(path, "^[/\\]")) then
			path = tern.plugin.dir .. (if tern.runtime.os == "windows" then "\\" else "/") .. path
		end
		local ok, doc = pcall(function(): any
			return tern.json.decode(tern.fs.read(path :: string))
		end)
		if not ok then
			tern.log.warn("boxes: the agents fixture could not be read", tostring(doc))
		end
		fixture = {
			agents = if ok and type(doc) == "table" and type(doc.agents) == "table" then doc.agents else {},
			transcripts = if ok and type(doc) == "table" and type(doc.transcripts) == "table" then doc.transcripts else {},
		}
	end
end

local function first_line(value: any): string
	return string.match(tostring(value), "^[^\r\n]*") or ""
end

local function agents_listed(cx: WindowCx): { any }
	local seen: { any } = {}
	if fixture then
		local homes = homes_dir
		local made_up: { any } = if homes then fixture.agents else {}
		for _, agent in made_up do
			local copy = table.clone(agent)
			for _, field in { "cwd", "session" } do
				if type(copy[field]) == "string" then
					copy[field] = string.gsub(copy[field], "^%$HOMES", function(): string
						return homes :: string
					end)
				end
			end
			table.insert(seen, copy)
		end
		return tern.json.array(seen)
	end
	for _, block in cx.agents:list() do
		-- Only this machine's panes: the homes are on this machine.
		if block.pane < REMOTE_PANES then
			table.insert(seen, {
				pane = block.pane,
				state = block.state,
				cwd = block.cwd,
				command = block.command,
				model = block.model,
				last = if block.last_message then Chat.cut(block.last_message, Chat.TEXT_CHARS) else nil,
				session = block.omp_session_file,
				error = block.delivery_error,
			})
		end
	end
	return tern.json.array(seen)
end

-- The conversations of the watched panes, their tool calls folded to a line each; `false` for one that
-- cannot be read.
local function transcripts(cx: WindowCx): { [string]: any }
	local out: { [string]: any } = {}
	for _, pane in watch do
		if fixture then
			out[tostring(pane)] = fixture.transcripts[tostring(pane)] or false
			continue
		end
		local ok, said = pcall(function(): { AgentMessage }
			return cx.agents:transcript(pane, { last = messages_kept })
		end)
		if ok then
			local messages = {}
			for _, message in said do
				local tools: { string } = {}
				for _, tool in message.tools do
					table.insert(tools, Chat.tool_line(tool))
				end
				table.insert(messages, { role = message.role, text = Chat.cut(message.text, Chat.TEXT_CHARS), tools = tern.json.array(tools) })
			end
			out[tostring(pane)] = tern.json.array(messages)
		else
			-- Said, so the pane stops waiting for it.
			out[tostring(pane)] = false
		end
	end
	return out
end

-- Starts a box's agent as its own tab in this machine's Boxes session, and puts the session and the focus
-- back where they were: an agent starting must not take the owner away from what he is looking at.
local function start_agent(cx: WindowCx, job: Job): number
	local cwd, prompt = job.cwd, job.prompt
	if not cwd or not prompt then
		error("The start has no folder or no message.", 0)
	end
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
		if session.name == session_name and session.host == here then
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
			cx.sessions:create({ name = session_name, cwd = cwd })
			how = "replace_if_alone"
		elseif home.id ~= shown.id then
			cx.sessions:switch(home.id)
		end
		local pane = cx.agents:start({ prompt = prompt, cwd = cwd, command = job.command, how = how })
		if pane >= REMOTE_PANES then
			-- Not on this machine after all: the home folder is not there.
			pcall(function()
				cx.agents:stop(pane)
			end)
			error("Its agent would have started on a remote host.", 0)
		end
		local tab = cx.session:tab_of(pane)
		if tab and job.name then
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

-- Does one thing the host half asked for and says how it went.
local function do_job(cx: WindowCx, job: Job): any
	local result: { [string]: any } = { id = job.id }
	if fixture then
		result.error = "The agents here are a fixture (BOXES_AGENTS): nothing was sent"
		return result
	end
	local ok, err = (pcall :: any)(function()
		local pane = job.pane
		if job.kind == "start" then
			result.pane = start_agent(cx, job)
		elseif job.kind == "terminal" then
			cx.hosts:terminal(LOCAL, { cwd = job.cwd })
		elseif not pane then
			error("The job names no pane.", 0)
		elseif job.kind == "ask" then
			result.status = cx.agents:try_ask(pane, job.text or "").status
		elseif job.kind == "interrupt" then
			cx.agents:interrupt(pane)
		elseif job.kind == "focus" then
			cx.layout:focus(pane)
		else
			error(`The window half does not know "{job.kind}".`, 0)
		end
	end)
	if not ok then
		result.error = first_line(err)
	end
	return result
end

local function sync(cx: WindowCx)
	-- One exchange at a time; an answer that never came does not stop the next ones for good.
	if agents_asked and os.time() - agents_asked < 2 * AGENTS_ASK_MS / 1000 then
		return
	end
	agents_asked = os.time()
	local sent = results
	results = {}
	local message = {
		op = "agents",
		window = cx:window_key(),
		agents = agents_listed(cx),
		transcripts = transcripts(cx),
		results = tern.json.array(sent),
	}
	local ok, pending = pcall(function(): Awaitable<any>
		return cx.hosts:send(nil, message, { timeout_ms = AGENTS_ASK_MS })
	end)
	if not ok then
		agents_asked = nil
		table.move(sent, 1, #sent, #results + 1, results)
		return
	end
	pending:next(function(answer: any, _err: string?, fresh: WindowCx?)
		agents_asked = nil
		if type(answer) ~= "table" or answer.ok ~= true then
			-- The host half did not hear the outcomes: they go again.
			table.move(sent, 1, #sent, #results + 1, results)
			return
		end
		watch = if type(answer.watch) == "table" then answer.watch else {}
		homes_dir = if type(answer.homes) == "string" then answer.homes else homes_dir
		chatting = answer.chatting == true
		if type(answer.session) == "string" and answer.session ~= "" then
			session_name = answer.session
		end
		if type(answer.last) == "number" then
			messages_kept = answer.last
		end
		local did = false
		for _, job in if type(answer.jobs) == "table" then answer.jobs else {} do
			if fresh and type(job) == "table" and type(job.id) == "string" and type(job.kind) == "string" then
				table.insert(results, do_job(fresh, job))
				did = true
			end
		end
		if did and fresh then
			-- The host half hears at once what became of it.
			sync(fresh)
		end
	end)
end

local function agents_tick(cx: WindowCx?)
	tern.timer(if chatting or #results > 0 then AGENTS_MS else AGENTS_IDLE_MS, agents_tick)
	if cx then
		sync(cx)
	end
end
tern.timer(600, agents_tick)

-- An agent that starts or ends a turn shows in the pane at once.
tern.on("agent_state", function(_ev: AgentStateEvent, cx: WindowCx)
	sync(cx)
end)
tern.on("agent_finished", function(_ev: AgentFinishedEvent, cx: WindowCx)
	sync(cx)
end)

tern.chrome.status(function(_pane: StatusPaneInfo): { StatusSegment }?
	local s = summary
	if not s then
		return nil
	end
	return { { text = s.text, icon = "box", tone = s.tone, command = OPEN } }
end)

---------------------------------------------------------------------------
-- The pane

-- Focuses the open pane or opens one beside the focused pane; `box` is selected in it.
local function open_pane(cx: WindowCx, box: string?): boolean
	for _, pane in cx.session:panes() do
		if pane.block == KIND and not pane.parked then
			cx.layout:focus(pane.pane)
			if box then
				cx.hosts:send(nil, { op = "select", box = box, pane = pane.pane })
			end
			return true
		end
	end
	if cx:new_block(KIND, if box then { box } else nil, "beside") == nil then
		cx:toast("error", "Boxes could not open its pane", "Its host half is not loaded: see Preferences › Plugins.")
		return false
	end
	return true
end

tern.command({
	id = "open",
	title = "Boxes: open",
	icon = "box",
	run = function(cx: WindowCx)
		open_pane(cx)
	end,
})

---------------------------------------------------------------------------
-- Commands that ask for a line or two

local function fail(cx: WindowCx, what: string, err: string)
	cx:toast("error", what, err)
end

-- The key leaves the helper once: it is shown here and nowhere else, and never written down. A picker
-- that closes without a choice (Escape, a click outside, another question taking its place) would lose
-- it for good, so it shows again until the key is copied or "Close without copying" is chosen.
local function show_key(cx: WindowCx, id: string, key: string)
	cx:pick({
		placeholder = `The key of {id}: shown this once`,
		action = "copy",
		items = {
			{ label = key, detail = "enter copies it", copy = true },
			{ label = "Close without copying", detail = "it cannot be read again" },
		},
	}):next(function(choice, _err, fresh)
		if not fresh then
			return
		end
		if not choice then
			show_key(fresh, id, key)
		elseif choice.copy then
			fresh:copy(key)
			fresh:toast("success", `The key of {id} is on the clipboard`, "Flash it into the board. Boxes keeps its own copy in the credential store.")
		end
	end)
end

local function add_known(cx: WindowCx, label: string)
	cx:prompt({ placeholder = `The id of {label} (as flashed into the board)`, action = "next" }):next(function(id, _err, cx2)
		if not id or id == "" or not cx2 then
			return
		end
		cx2:prompt({ placeholder = `The key of {id}: 64 hexadecimal characters`, action = "add the box" }):next(function(key, _err2, cx3)
			if not key or not cx3 then
				return
			end
			local hex = string.gsub(key, "%s", "")
			if #hex ~= 64 or string.find(hex, "%X") then
				return fail(cx3, "The box was not added", "A key is 64 hexadecimal characters.")
			end
			rpc(cx3, "add", { id = id, label = label, key = hex }, nil, function(_data, err, cx4)
				if err then
					fail(cx4, "The box was not added", err)
				else
					cx4:toast("success", `{label} was added`, `It shows as online once {id} is heard.`)
					refresh(cx4)
				end
			end)
		end)
	end)
end

local function add_generated(cx: WindowCx, label: string)
	cx:prompt({ placeholder = "Its id (empty: a new fa-… id)", action = "generate the key" }):next(function(id, _err, cx2)
		if id == nil or not cx2 then
			return
		end
		rpc(cx2, "generate", { label = label, id = if id ~= "" then id else nil }, nil, function(data, err, cx3)
			if err or type(data) ~= "table" or type(data.key) ~= "string" then
				return fail(cx3, "No box was generated", err or "The helper sent no key.")
			end
			show_key(cx3, tostring(data.id), data.key)
		end)
	end)
end

tern.command({
	id = "add",
	title = "Boxes: add a box",
	icon = "box",
	run = function(cx: WindowCx)
		cx:pick({
			placeholder = "Add a box",
			items = {
				{ label = "A box that has its id and key", detail = "type them in", generate = false },
				{ label = "A new box", detail = "generate its id and key; the key is shown once", generate = true },
			},
		}):next(function(choice, _err, cx2)
			if not choice or not cx2 then
				return
			end
			cx2:prompt({ placeholder = "A name for the box", action = "next" }):next(function(label, _err2, cx3)
				if not label or label == "" or not cx3 then
					return
				end
				if choice.generate then
					add_generated(cx3, label)
				else
					add_known(cx3, label)
				end
			end)
		end)
	end,
})

tern.command({
	id = "import",
	title = "Boxes: import devices.json",
	icon = "box",
	run = function(cx: WindowCx)
		cx:prompt({ placeholder = "Path of a devices.json (ids, labels and keys)", action = "import" }):next(function(path, _err, cx2)
			if not path or path == "" or not cx2 then
				return
			end
			rpc(cx2, "import", { path = path }, nil, function(data, err, cx3)
				if err then
					return fail(cx3, "Nothing was imported", err)
				end
				local ids: { any } = if type(data) == "table" and type(data.ids) == "table" then data.ids else {}
				cx3:toast("success", `Imported {#ids} {if #ids == 1 then "box" else "boxes"}`, table.concat(ids, ", "))
				refresh(cx3)
			end)
		end)
	end,
})

tern.command({
	id = "restart",
	title = "Boxes: restart helper",
	icon = "box",
	run = function(cx: WindowCx)
		cx.hosts:send(nil, { op = "restart" }, { timeout_ms = 120000 }):next(function(answer, err, fresh)
			if not fresh then
				return
			end
			if err or type(answer) ~= "table" or answer.ok ~= true then
				fail(fresh, "The Boxes helper did not come back", err or tostring(answer and answer.error))
			else
				fresh:toast("success", "The Boxes helper restarted")
			end
			refresh(fresh)
		end)
	end,
})

tern.command({
	id = "settings",
	title = "Boxes: settings",
	icon = "box",
	run = function(cx: WindowCx)
		local s = summary
		local homes_now, releases_now = if s then s.homes else nil, if s then s.releases else nil
		local ask_homes: PromptOptions = { value = homes_now, placeholder = "Homes folder: one folder per box is kept here", action = "next" }
		local ask_releases: PromptOptions = {
			value = releases_now,
			placeholder = "Releases folder: signed firmware images (empty: leave as it is)",
			action = "next",
		}
		local ask_key: PromptOptions = {
			placeholder = if s and s.signingKey
				then "Firmware signing key: a PEM file to replace the stored key (empty: keep it)"
				else "Firmware signing key: its PEM file (empty: none; updates stay off)",
			action = "save",
		}
		cx:prompt(ask_homes):next(function(homes, _err, cx2)
			if homes == nil or not cx2 then
				return
			end
			cx2:prompt(ask_releases):next(function(releases, _err2, cx3)
				if releases == nil or not cx3 then
					return
				end
				cx3:prompt(ask_key):next(function(key_path, _err3, cx4)
					if key_path == nil or not cx4 then
						return
					end
					-- A folder left as it was shown is not written again.
					local args: Args = {
						homes = if homes ~= "" and homes ~= homes_now then homes else nil,
						releases = if releases ~= "" and releases ~= releases_now then releases else nil,
						signingKeyPath = if key_path ~= "" then key_path else nil,
					}
					if next(args) == nil then
						return
					end
					rpc(cx4, "settings", args, nil, function(data, err, cx5)
						if err then
							return fail(cx5, "The settings were not saved", err)
						end
						local saved: Args = if type(data) == "table" then data else {}
						local key = if saved.signingKey == true then "stored" elseif saved.signingKey == false then "none" else "?"
						cx5:toast(
							"success",
							"Boxes settings saved",
							`Homes: {saved.homesDir or "?"} · Releases: {saved.releasesDir or "not set"} · Signing key: {key}`
						)
						refresh(cx5)
					end)
				end)
			end)
		end)
	end,
})

---------------------------------------------------------------------------
-- Carly

-- A box as Carly needs it: who it is and how it is doing, without the raw status and event lists.
local function brief(device: any): Args
	local info: Args = if type(device.info) == "table" then device.info else {}
	local faults: { Args } = {}
	for _, fault in if type(device.faults) == "table" then device.faults else {} do
		table.insert(faults, { code = fault.code, title = fault.title, since = fault.since, detail = fault.detail })
	end
	return {
		id = device.id,
		label = device.label,
		aliases = tern.json.array(if type(device.aliases) == "table" then device.aliases else {}),
		board = device.board,
		online = device.online,
		lastSeen = device.lastSeen,
		firmware = info.firmware,
		rssi = info.rssi,
		faults = tern.json.array(faults),
		job = device.job,
	}
end

-- Answers a Carly call with one helper call.
local function answer(call: ExportCall, cx: WindowCx, name: string, args: Args, timeout_ms: number, shape: ((data: any) -> any)?): ExportWait
	rpc(cx, name, args, timeout_ms, function(data, err)
		if err then
			call:fail(err)
		else
			local value = if shape then shape(data) else data
			call:reply(if value == nil then tern.json.null else value)
		end
	end)
	return call:wait(math.min(timeout_ms + 10000, CARLY_MS))
end

local function box_name(box: any, what: string): string
	if type(box) ~= "string" or box == "" then
		error(`{what}: name the box by its id, label or alias`, 0)
	end
	return box
end

-- Only desktop windows have Carly.
local carly = (tern :: any).carly
if carly then
	carly.export("list", {
		sig = "() -> {{id: string, label: string, aliases: {string}, board: string?, online: boolean, lastSeen: string?, "
			.. "firmware: string?, rssi: number?, faults: {{code: string, title: string, since: string?, detail: string?}}, job: table?}}",
		doc = "The ESP boxes: which are online, when each was last seen, its firmware, signal, active faults and a running firmware update.",
	}, function(cx: WindowCx, call: ExportCall): any
		return answer(call, cx, "list", {}, RPC_MS, function(data)
			local out: { Args } = {}
			for _, device in if type(data) == "table" then data else {} do
				table.insert(out, brief(device))
			end
			return tern.json.array(out)
		end)
	end)

	carly.export("status", {
		sig = "(box: string) -> {at: string, esp: table, stm: table?, stmError: string?}",
		doc = "Reads a box's status now (STATUS and STM STATUS on the board). The box is named by id, label or alias and must be online. Reads only.",
	}, function(box: any, cx: WindowCx, call: ExportCall): any
		return answer(call, cx, "status", { box = box_name(box, "status(box)") }, BOARD_MS)
	end)

	carly.export("events", {
		sig = "(box: string, limit: number?) -> {{name: string, at: string, text: string, data: table}}",
		doc = "A box's events, newest first, from its home folder: online, offline, faults, firmware, restarts. "
			.. "limit defaults to 50, at most 500. Heartbeats are left out.",
	}, function(box: any, limit: any, cx: WindowCx, call: ExportCall): any
		local args: Args = { box = box_name(box, "events(box, limit?)"), limit = if type(limit) == "number" then limit else nil }
		return answer(call, cx, "events", args, RPC_MS, function(data)
			return tern.json.array(if type(data) == "table" and type(data.events) == "table" then data.events else {})
		end)
	end)

	carly.export("command", {
		sig = "(box: string, line: string) -> any",
		doc = "Sends one command line of the firmware's list to a box (STATUS, STM STATUS, GPIO LIST, PING 1, STM RF STATUS, …) "
			.. "and returns the board's reply. A line that only reads runs at once; a line that changes the board is shown to "
			.. "the user first and is sent only if they confirm.",
	}, function(box: any, line: any, cx: WindowCx, call: ExportCall): any
		local name = box_name(box, "command(box, line)")
		if type(line) ~= "string" or line == "" then
			error("command(box, line): the line is one command, such as STATUS", 0)
		end
		local function send(fresh: WindowCx)
			rpc(fresh, "command", { box = name, cmd = line }, BOARD_MS, function(reply, err)
				if err then
					call:fail(err)
				else
					call:reply(if reply == nil then tern.json.null else reply)
				end
			end)
		end
		rpc(cx, "classify", { cmd = line }, nil, function(kind, err, cx2)
			if err then
				call:fail(err)
			elseif type(kind) ~= "table" or kind.allowed ~= true then
				call:fail(`The board does not accept "{line}".`)
			elseif kind.readOnly == true then
				send(cx2)
			else
				cx2:pick({
					placeholder = `Carly asks to send a command that changes {name}`,
					action = "decide",
					items = {
						{ label = "Do not send", detail = "nothing reaches the board" },
						{ label = `Send "{line}" to {name}`, detail = "it changes something on the board", send = true },
					},
				}):next(function(choice, _err, cx3)
					if not (choice and choice.send and cx3) then
						call:fail(`The user did not confirm "{line}": it was not sent.`)
					elseif call.cancelled then
						-- Carly's call ended while the question stood: nobody would hear the board's reply.
						cx3:toast("warning", "Carly's request expired", `"{line}" was not sent to {name}.`)
					else
						send(cx3)
					end
				end)
			end
		end)
		return call:wait(CARLY_MS)
	end)

	carly.export("news", {
		sig = "(cursor: string) -> {string}",
		doc = "What happened on the boxes since this cursor last asked, oldest first, one line per event; empty when "
			.. "nothing did. A new cursor name starts from now. Repeats of the same trouble are thinned.",
	}, function(cursor: any, cx: WindowCx, call: ExportCall): any
		if type(cursor) ~= "string" or cursor == "" then
			error("news(cursor): give the cursor a name, such as carly", 0)
		end
		return answer(call, cx, "news", { cursor = cursor }, RPC_MS, function(data)
			return tern.json.array(if type(data) == "table" and type(data.lines) == "table" then data.lines else {})
		end)
	end)

	carly.export("open", {
		sig = "(box: string?) -> boolean",
		doc = "Opens the Boxes pane (or focuses the open one) and selects the named box in it.",
	}, function(box: any, cx: WindowCx, _call: ExportCall): any
		return open_pane(cx, if type(box) == "string" and box ~= "" then box else nil)
	end)

	carly.context(function(_cx: WindowCx): string?
		return if summary then summary.context else nil
	end)
end
