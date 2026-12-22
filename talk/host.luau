--!strict
-- Talk, host half: owns the agent directory, the message store, the loop guard and the delivery queue
-- (lib/talk.luau), and the `threads` block the owner reads and steers them in.
--
-- In:  the windows' `sync` messages (their agents, what became of the deliveries they took) and the requests
--      agents' MCP servers leave in `<data>/outbox/`.
-- Out: `<data>/agents.json` (the directory the MCP server reads), `<data>/messages.jsonl` (the store, written
--      to `messages.jsonl.new` first), `<data>/state.json` (the last id given and the loop guard's memory),
--      `<data>/results/<id>.json` (the answer a waiting MCP server reads) and, for a bot without a pane,
--      `<bots data>/wake/<id>.json`.
--
-- Everything but a hand-out is written once a tick. A message handed to a window is on disk before the answer
-- that carries it leaves, so a reload never hands it out twice.

local Guard = require("./lib/guard")
local Store = require("./lib/store")
local Talk = require("./lib/talk")

local ui = tern.ui

local TICK_MS = 500
-- In ticks: the bots list is read again every 10 s, old answers are swept every minute.
local BOTS_EVERY = 20
local SWEEP_EVERY = 120
local RESULT_TTL_MS = 600000
local THREADS_SHOWN = 50
local MESSAGES_SHOWN = 30

local SEP = if tern.runtime.os == "windows" then "\\" else "/"
local function join(...: string): string
	return table.concat({ ... }, SEP)
end

local DATA = tern.plugin.data
local MESSAGES = join(DATA, "messages.jsonl")
local MESSAGES_NEW = MESSAGES .. ".new"
local STATE = join(DATA, "state.json")
local DIRECTORY = join(DATA, "agents.json")
local OUTBOX = join(DATA, "outbox")
local RESULTS = join(DATA, "results")
-- The `bots` plugin's data folder is beside this one; its bots list and wake folder are all Talk knows of it.
local BOTS = join(string.match(DATA, "^(.*)[/\\][^/\\]+[/\\]?$") or DATA, "bots")
local HELPER = join(tern.plugin.dir, "talk_mcp.py")

--- Wall-clock milliseconds: message times outlive the VM, `tern.now` does not.
local function wall(): number
	return os.time() * 1000
end

local function encode(value: any): string
	return tern.json.encode(value)
end

--- Writes a file in place; an error text when it could not.
local function write(path: string, text: string): string?
	local ok, problem = pcall(function(): any
		tern.fs.write(path, text)
		return nil
	end)
	return if ok then nil else tostring(problem)
end

local function read_json(path: string, max_bytes: number): any
	local ok, text = pcall(tern.fs.read, path, max_bytes)
	if not ok then
		return nil
	end
	local decoded, value = pcall(tern.json.decode, text)
	return if decoded then value else nil
end

--- Writes a file another plugin reads through a temporary file and a rename. Tern's file API has no rename,
--- so the helper beside the MCP server does it; without a Python it is written in place.
local function put(path: string, text: string)
	local function in_place()
		local problem = write(path, text)
		if problem then
			tern.log.warn("talk: could not write", path, problem)
		end
	end
	for _, python in { tern.getenv("TERN_TALK_PYTHON") or "python", "python3" } do
		local started = pcall(function()
			tern.process.run(
				{ python, "-B", HELPER, "put", path },
				{ stdin = text, timeout_ms = 15000, env = { PYTHONIOENCODING = "utf-8" } },
				function(result)
					if result.status ~= 0 then
						in_place()
					end
				end
			)
		end)
		if started then
			return
		end
	end
	in_place()
end

local function wake(payload: Talk.Wake): string?
	local folder = join(BOTS, "wake")
	local ok, problem = pcall(function(): any
		tern.fs.mkdir(folder)
		return nil
	end)
	if not ok then
		return tostring(problem)
	end
	put(join(folder, payload.id .. ".json"), encode(payload))
	return nil
end

pcall(tern.fs.mkdir, OUTBOX)
pcall(tern.fs.mkdir, RESULTS)

local function read_text(path: string): string?
	if not tern.fs.exists(path) then
		return nil
	end
	local ok, text = pcall(tern.fs.read, path)
	if not ok then
		tern.log.warn("talk: could not read", path, tostring(text))
		return nil
	end
	return text
end

local engine = Talk.new({
	-- Whichever of the two files a crash left whole.
	rows = Store.load(read_text(MESSAGES), read_text(MESSAGES_NEW), tern.json.decode),
	directory = read_json(DIRECTORY, 4 * 1024 * 1024),
	state = read_json(STATE, 1024 * 1024),
	now = wall(),
	wake = wake,
})

local function load_bots()
	local path = join(BOTS, "bots.json")
	if not tern.fs.exists(path) then
		engine:set_bots({})
		return
	end
	-- The file is written in place: a torn read keeps the last list, the next read gets the whole file.
	local doc = read_json(path, 1024 * 1024)
	if doc ~= nil then
		engine:set_bots(Talk.bots_of(doc))
	end
end
load_bots()

-- The open `threads` blocks, by pane.
type View = {
	cx: BlockCx,
	selected: string?,
	--- The message the owner is writing, and to whom.
	compose: { to: string, text: string }?,
	--- What the last action answered.
	flash: string?,
}
local views: { [number]: View } = {}

--- Writes the store: the whole text to `messages.jsonl.new`, then to `messages.jsonl` (Tern's file API has no
--- rename). True once the first write succeeded: a reload then finds what was written, whichever of the two
--- a crash cut short.
local function save_store(): boolean
	local text = engine.store:dump(encode)
	local problem = write(MESSAGES_NEW, text)
	if problem then
		tern.log.warn("talk: could not write", MESSAGES_NEW, problem)
		return false
	end
	problem = write(MESSAGES, text)
	if problem then
		tern.log.warn("talk: could not write", MESSAGES, problem)
	else
		engine.store.dirty = false
	end
	return true
end

-- The last id `state.json` holds; -1 writes the file at the first tick.
local saved_last_id = -1
local function save_state()
	local problem = write(STATE, encode(engine:state()))
	if problem then
		tern.log.warn("talk: could not write", STATE, problem)
	else
		engine.state_dirty, saved_last_id = false, engine.store.seq
	end
end

local function save_directory()
	local doc = engine:directory(wall())
	doc.agents = tern.json.array(doc.agents)
	doc.bots = tern.json.array(doc.bots)
	for key, list in doc.undelivered do
		doc.undelivered[key] = tern.json.array(list)
	end
	local problem = write(DIRECTORY, encode(doc))
	if problem then
		tern.log.warn("talk: could not write", DIRECTORY, problem)
	else
		engine.dir_dirty = false
	end
end

--- Writes what the engine changed and draws the open panes again. Once a tick: a busy minute rewrites the
--- store a few times, not at every change.
local function flush()
	local changed = engine.store.dirty or engine.dir_dirty
	if engine.store.dirty then
		save_store()
	end
	if engine.state_dirty or engine.store.seq ~= saved_last_id then
		save_state()
	end
	if engine.dir_dirty then
		save_directory()
	end
	for _, outcome in engine.outcomes do
		if outcome.ref then
			local answer = { v = 1, id = outcome.ref, ok = outcome.ok, state = outcome.state, text = outcome.text }
			write(join(RESULTS, outcome.ref .. ".json"), encode(answer))
		end
	end
	table.clear(engine.outcomes)
	if changed then
		for _, view in views do
			pcall(function()
				view.cx:render()
			end)
		end
	end
end

-- The windows.

tern.on("message", function(ev: HostMessage, _cx: EffectCx): any
	local data = ev.data
	if type(data) ~= "table" then
		return { error = "not a talk message" }
	end
	local now = wall()
	if data.op == "sync" then
		local window = if type(data.window) == "string" then data.window else (ev.window or "")
		if type(data.agents) == "table" then
			engine:report(window, data.agents, now)
		end
		local known = engine:touch(window, now)
		if type(data.results) == "table" then
			engine:settle(window, data.results, now)
		end
		-- A message leaves only once the store says so: a reload after this never hands it out again.
		local deliveries = engine:take(window, now)
		if #deliveries > 0 and not save_store() then
			engine:untake(deliveries)
			deliveries = {}
		end
		local notices = engine.notices
		engine.notices = {}
		return { deliveries = tern.json.array(deliveries), notices = tern.json.array(notices), want = not known }
	elseif data.op == "agents" then
		local doc = engine:directory(now)
		return { agents = tern.json.array(doc.agents), bots = tern.json.array(doc.bots) }
	elseif data.op == "owner_send" then
		load_bots()
		local outcome = engine:owner_send(tostring(data.to or ""), tostring(data.text or ""), now, nil)
		return { ok = outcome.ok, text = outcome.text }
	elseif data.op == "resume_all" then
		return { count = engine:resume_all(now) }
	end
	return { error = "unknown op" }
end)

-- The outbox.

local function stamp_of(name: string): number?
	return tonumber(string.match(name, "^(%d+)%-"))
end

local function take_requests(now: number): { any }
	local requests: { any } = {}
	local ok, names = pcall(tern.fs.list, OUTBOX)
	if not ok then
		return requests
	end
	for _, name in names do
		if string.sub(name, -5) == ".json" then
			local path = join(OUTBOX, name)
			local stamp = stamp_of(name)
			if stamp and now - stamp > Talk.REQUEST_TTL_MS then
				pcall(tern.fs.remove, path)
				continue
			end
			local read, text = pcall(tern.fs.read, path, 256 * 1024)
			-- Removing the file is taking the request: its server takes it back the same way when nobody answers.
			if read and pcall(tern.fs.remove, path) then
				local decoded, request = pcall(tern.json.decode, text)
				if decoded then
					table.insert(requests, request)
				end
			end
		end
	end
	return requests
end

local function sweep_results(now: number)
	local ok, names = pcall(tern.fs.list, RESULTS)
	if not ok then
		return
	end
	for _, name in names do
		local stamp = stamp_of(name)
		if stamp == nil or now - stamp > RESULT_TTL_MS then
			pcall(tern.fs.remove, join(RESULTS, name))
		end
	end
end

local ticks = 0
local function tick()
	tern.timer(TICK_MS, tick)
	ticks += 1
	local now = wall()
	local requests = take_requests(now)
	if #requests > 0 or ticks % BOTS_EVERY == 0 then
		load_bots()
	end
	for _, request in requests do
		engine:intake(request, now)
	end
	if ticks % SWEEP_EVERY == 0 then
		sweep_results(now)
	end
	engine:tick(now)
	flush()
end
tern.timer(TICK_MS, tick)

-- The block.

local function with(node: Node, props: { [string]: any }): Node
	local p: { [string]: any } = node.p or {}
	for key, value in props do
		p[key] = value
	end
	node.p = p
	return node
end

local STATE_WORD: { [string]: string } = {
	pending = "on its way",
	handed = "on its way",
	delivered = "delivered",
	held = "held",
	dropped = "dropped",
	failed = "failed",
}
local STATE_TONE: { [string]: string } = {
	pending = "pending",
	handed = "pending",
	delivered = "success",
	held = "warning",
	dropped = "muted",
	failed = "error",
}
local ACT_RESUME = "Resume"
local ACT_DROP = "Drop held messages"
local ACT_WRITE = "Write to @"

local function clock(at: number): string
	return tostring(os.date("%H:%M", at // 1000))
end

local function one_line(text: string, max_chars: number): string
	local line = string.match(text, "^%s*([^\r\n]*)") or ""
	local cut = Guard.clip(line, max_chars)
	return if #cut < #text then cut .. "…" else cut
end

-- The thread the pane shows: the selected one while it exists, else the newest.
local function current(view: View, threads: { Talk.ThreadView }): Talk.ThreadView?
	for _, thread in threads do
		if thread.key == view.selected then
			return thread
		end
	end
	return threads[1]
end

local function head_line(threads: { Talk.ThreadView }): Node
	local live = engine:live()
	local spans: { Span | string } = {}
	if #live == 0 then
		table.insert(spans, ui.span("No agent runs in a pane of this Tern.", "muted"))
	end
	for i, agent in live do
		if i > 12 then
			table.insert(spans, ui.span(` · {#live - 12} more`, "muted"))
			break
		end
		table.insert(spans, ui.span((if i > 1 then " · @" else "@") .. agent.handle, "strong"))
		table.insert(spans, ui.span(" " .. agent.state, "muted"))
	end
	for _, bot in engine.bots do
		table.insert(spans, ui.span(" · @" .. bot.handle, "strong"))
		table.insert(spans, ui.span(" bot", "muted"))
	end
	local held = 0
	for _, thread in threads do
		if thread.held > 0 then
			held += 1
		end
	end
	if held > 0 then
		table.insert(spans, ui.span(`   {held} held: r lets the selected one go on`, "warning"))
	end
	return with(ui.text(spans), { key = "head" })
end

local function thread_table(threads: { Talk.ThreadView }, selected: Talk.ThreadView?): Node
	local table_rows: { TableRow } = {}
	for _, thread in threads do
		local state: Spans = ""
		if thread.held > 0 then
			state = { ui.span(`held · {thread.held} wait`, "warning") }
		elseif thread.pending > 0 then
			state = { ui.span(`{thread.pending} on the way`, "pending") }
		end
		local menu: { string } = {}
		if thread.held > 0 then
			table.insert(menu, ACT_RESUME)
			table.insert(menu, ACT_DROP)
		end
		for _, handle in { thread.a, thread.b } do
			if handle ~= Guard.OWNER then
				table.insert(menu, ACT_WRITE .. handle)
			end
		end
		table.insert(table_rows, {
			id = thread.key,
			cells = {
				{ ui.span("@" .. thread.a, "strong"), ui.span(" ⇄ ", "muted"), ui.span("@" .. thread.b, "strong") },
				one_line(thread.last.text, 120),
				tostring(thread.count),
				state,
			},
			menu = menu,
		})
	end
	return with(
		ui.table({
			{ id = "pair", head = "Agents" },
			{ id = "last", head = "Last message", grow = 1, priority = -1 },
			{ id = "count", head = "Messages", align = "end", priority = -2 },
			{ id = "state", head = "State" },
		}, table_rows, {
			selectable = true,
			selected = if selected then selected.key else nil,
			empty = "No agent has written to another yet.",
		}),
		{ key = "threads" }
	)
end

local function message_node(row: Store.Row): Node
	if row.kind == "notice" then
		return with(ui.text({ ui.span(`{clock(row.at)}  {row.text}`, "muted") }), { key = "m" .. row.id })
	end
	local meta = `{clock(row.at)} · {STATE_WORD[row.state] or row.state}`
	if row.note and row.state ~= "delivered" then
		meta ..= " · " .. row.note
	end
	local head: { Span | string } = { ui.span("@" .. row.from, "strong"), ui.span(" → @" .. row.to, "muted") }
	-- An agent's text is not the owner's: its shell blocks get no Run button.
	local body = ui.md(Guard.clip(row.text, 2000), { run = false })
	return with(ui.card(head, { body }, { meta = meta }), { key = "m" .. row.id, tone = STATE_TONE[row.state] })
end

local function dock(view: View): Node
	local compose = view.compose
	if compose then
		return ui.col({
			ui.text({
				ui.span(`To @{compose.to} as the owner: `, "accent"),
				ui.span(compose.text),
				ui.span("▏", "accent"),
			}),
			ui.text({ ui.span("enter sends · tab another agent · esc cancels", "dim") }),
		})
	end
	local spans: { Span | string } = {}
	if view.flash then
		table.insert(spans, ui.span(view.flash .. "   ", "info"))
	end
	table.insert(spans, ui.span("↑↓ thread · r resume · d drop held · w write as the owner", "dim"))
	return ui.col({ ui.text(spans) })
end

local function resume(view: View, thread: string?)
	if thread then
		local _, said = engine:resume(thread, wall())
		view.flash = said
	end
end

local function drop(view: View, thread: string?)
	if thread then
		local _, said = engine:drop(thread, wall())
		view.flash = said
	end
end

--- Starts a message from the owner: to `to`, else to the first agent of the shown thread.
local function start_writing(view: View, thread: string?, to: string?)
	local target = to or engine:writable(thread)[1]
	if target == nil then
		view.flash = "There is no agent to write to."
		return
	end
	view.compose, view.flash = { to = target, text = "" }, nil
end

local function send(view: View, thread: string?)
	local compose = view.compose
	if compose == nil or string.find(compose.text, "%S") == nil then
		return
	end
	load_bots()
	local outcome = engine:owner_send(compose.to, compose.text, wall(), thread)
	view.flash = outcome.text
	if outcome.ok then
		view.compose = nil
	end
end

-- Keys while the owner writes a message: the text grows by what is typed or pasted.
local function compose_key(view: View, key: Key, thread: string?): boolean
	local compose = view.compose :: { to: string, text: string }
	if key.name == "escape" then
		view.compose = nil
	elseif key.name == "enter" then
		send(view, thread)
	elseif key.name == "tab" then
		local all = engine:writable(thread)
		local at = table.find(all, compose.to) or 0
		compose.to = all[at % math.max(#all, 1) + 1] or compose.to
	elseif key.name == "backspace" then
		local stop = #compose.text
		while stop > 0 and bit32.band(string.byte(compose.text, stop), 0xC0) == 0x80 do
			stop -= 1
		end
		compose.text = string.sub(compose.text, 1, math.max(stop - 1, 0))
	elseif key.name == "paste" then
		compose.text ..= (string.gsub(key.text or "", "[\r\n]+", " "))
	elseif key.text and key.text >= " " then
		compose.text ..= key.text
	else
		return false
	end
	return true
end

local threads_block: BlockDef<View> = {
	init = function(cx: BlockCx, _args: { string }, saved: any): View
		local view: View = {
			cx = cx,
			selected = if type(saved) == "table" and type(saved.selected) == "string" then saved.selected else nil,
			compose = nil,
			flash = nil,
		}
		views[cx.pane] = view
		return view
	end,

	unmount = function(_view: View, cx: BlockCx)
		views[cx.pane] = nil
	end,

	title = function(_view: View): string?
		local held = 0
		for _, thread in engine:threads(THREADS_SHOWN) do
			if thread.held > 0 then
				held += 1
			end
		end
		return if held > 0 then `Talk · {held} held` else "Talk"
	end,

	view = function(view: View, _cx: BlockCx): BlockView
		local threads = engine:threads(THREADS_SHOWN)
		local shown = current(view, threads)
		local children: { Node } = { head_line(threads), thread_table(threads, shown) }
		if shown then
			for _, row in engine.store:latest(shown.key, MESSAGES_SHOWN) do
				table.insert(children, message_node(row))
			end
		end
		return { main = ui.col(children), dock = dock(view) }
	end,

	save = function(view: View): any
		return { selected = view.selected }
	end,

	event = function(view: View, ev: UiEvent, _cx: BlockCx)
		if ev.ev == "select" and type(ev.item) == "string" then
			view.selected = ev.item
		elseif ev.ev == "action" and type(ev.act) == "string" then
			local thread = if type(ev.item) == "string" then ev.item else view.selected
			view.selected = thread
			if ev.act == ACT_RESUME then
				resume(view, thread)
			elseif ev.act == ACT_DROP then
				drop(view, thread)
			elseif string.sub(ev.act, 1, #ACT_WRITE) == ACT_WRITE then
				start_writing(view, thread, string.sub(ev.act, #ACT_WRITE + 1))
			end
		end
	end,

	key = function(view: View, key: Key, _cx: BlockCx): boolean?
		local threads = engine:threads(THREADS_SHOWN)
		local shown = current(view, threads)
		local thread = if shown then shown.key else nil
		if view.compose then
			return compose_key(view, key, thread)
		end
		if key.ctrl or key.alt or key.meta then
			return false
		end
		local k = key.text or key.name
		if k == "j" or k == "k" or key.name == "down" or key.name == "up" then
			local at = if shown then table.find(threads, shown) or 1 else 1
			local to = threads[math.clamp(at + (if k == "k" or key.name == "up" then -1 else 1), 1, math.max(#threads, 1))]
			view.selected = if to then to.key else nil
		elseif k == "r" then
			resume(view, thread)
		elseif k == "d" then
			drop(view, thread)
		elseif k == "w" then
			start_writing(view, thread, nil)
		else
			return false
		end
		return true
	end,
}

tern.block.define("threads", threads_block)
