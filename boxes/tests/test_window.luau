--!strict
-- The window half under a stub runtime: the status segment, the commands, Carly's tools.
local check = require("./check")
local stub = require("./stub")

local ROOT = "boxes"
local has = stub.has
local KEY = string.rep("0123456789abcdef", 4)

-- The newest message to the host half that still waits for its answer.
local function waiting(w: stub.Window, op: string, name: string?): stub.Sent
	for i = #w.sent, 1, -1 do
		local sent = w.sent[i]
		if not sent.done and sent.data.op == op and (name == nil or sent.data.name == name) then
			return sent
		end
	end
	error(`no "{name or op}" message waits for the host half`)
end

local function count(w: stub.Window, name: string): number
	local n = 0
	for _, sent in w.sent do
		if sent.data.op == "rpc" and sent.data.name == name then
			n += 1
		end
	end
	return n
end

-- The status segment follows the host half's summary and opens the pane
do
	local w = stub.window(ROOT)
	local status = w.status :: (any) -> any
	check.eq(status({ pane = 1 }), nil, "no segment before the host half answered")

	w.advance(300)
	w.reply(waiting(w, "summary"), { ok = true, text = "Boxes 2/4 · 1 fault", tone = "error", context = "Boxes (ESP boards): 2 of 4 online." })
	check.same(status({ pane = 1 }), { { text = "Boxes 2/4 · 1 fault", icon = "box", tone = "error", command = "plugin.boxes.open" } }, "the segment")
	check.eq(w.refreshes, 1, "the chrome is redrawn when the text changes")
	check.eq((w.context :: any)(w.cx()), "Boxes (ESP boards): 2 of 4 online.", "Carly's context line")

	w.advance(10000)
	w.reply(waiting(w, "summary"), { ok = true, text = "Boxes 2/4 · 1 fault", tone = "error" })
	check.eq(w.refreshes, 1, "an unchanged summary redraws nothing")

	w.advance(10000)
	w.reply(waiting(w, "summary"), nil, "the plugin is not running on this host")
	check.eq(status({ pane = 1 })[1].text, "Boxes: no answer", "a host half that stopped answering is not shown as an old count")
end

-- Boxes: open focuses the open pane, or opens one beside
do
	local w = stub.window(ROOT)
	w.panes = { { pane = 3, block = "omp-usage.accounts" }, { pane = 7, block = "boxes.panel", parked = true }, { pane = 9, block = "boxes.panel" } }
	w.commands.open.run(w.cx())
	check.same(w.focused, { 9 }, "the open pane gets the focus")
	check.eq(#w.opened, 0, "no second pane")

	w.panes = {}
	w.new_block = 12
	w.commands.open.run(w.cx())
	check.same(w.opened, { { kind = "boxes.panel" } }, "else a pane opens")
	check.eq(#w.toasts, 0, "quietly")

	w.new_block = nil
	w.commands.open.run(w.cx())
	check.eq(w.toasts[1].level, "error", "a host half that is not loaded is said")
end

-- Add a box with its id and key: a wrong key never leaves the window
do
	local w = stub.window(ROOT)
	local function add(key: string)
		w.commands.add.run(w.cx())
		local pick = w.picks[#w.picks]
		w.choose(pick, pick.opts.items[1])
		w.choose(w.prompts[#w.prompts], "Greenhouse")
		w.choose(w.prompts[#w.prompts], "fa-12345678")
		w.choose(w.prompts[#w.prompts], key)
	end
	add("not a key")
	check.eq(count(w, "add"), 0, "a key that is not 64 hex characters is not sent")
	check.truthy(has(w.toasts[1].sub or "", "64 hexadecimal characters"), "and the window says why")

	add(" " .. string.upper(KEY) .. " ")
	check.same(waiting(w, "rpc", "add").data.args, { id = "fa-12345678", label = "Greenhouse", key = string.upper(KEY) }, "id, label and key reach the helper")
	w.reply(waiting(w, "rpc", "add"), { ok = false, error = "fa-12345678 is already a box." })
	check.eq(w.toasts[#w.toasts].sub, "fa-12345678 is already a box.", "the helper's refusal is shown")
end

-- Generate: the key is shown once, copied only when asked, and written nowhere
do
	local w = stub.window(ROOT)
	w.commands.add.run(w.cx())
	w.choose(w.picks[1], w.picks[1].opts.items[2])
	w.choose(w.prompts[1], "Greenhouse")
	w.choose(w.prompts[2], "")
	check.same(waiting(w, "rpc", "generate").data.args, { label = "Greenhouse" }, "no id: the helper makes one")
	w.reply(waiting(w, "rpc", "generate"), { ok = true, data = { id = "fa-0badcafe", key = KEY } })

	local shown = w.picks[#w.picks]
	check.eq(shown.opts.items[1].label, KEY, "the key is shown")
	for _, toast in w.toasts do
		check.eq(has(toast.text .. (toast.sub or ""), KEY), false, "never in a toast")
	end
	check.eq(#w.copied, 0, "and not copied unasked")
	w.choose(shown, shown.opts.items[1])
	check.same(w.copied, { KEY }, "enter copies it")
	for _, toast in w.toasts do
		check.eq(has(toast.text .. (toast.sub or ""), KEY), false, "the toast that follows does not repeat it")
	end
	check.eq(w.picks[#w.picks], shown, "once copied, the key is not shown again")
end

-- A key picker that closes by itself does not take the key with it
do
	local w = stub.window(ROOT)
	w.commands.add.run(w.cx())
	w.choose(w.picks[1], w.picks[1].opts.items[2])
	w.choose(w.prompts[1], "Greenhouse")
	w.choose(w.prompts[2], "")
	w.reply(waiting(w, "rpc", "generate"), { ok = true, data = { id = "fa-0badcafe", key = KEY } })

	local first = w.picks[#w.picks]
	w.choose(first, nil)
	local second = w.picks[#w.picks]
	check.truthy(second ~= first, "Escape, a click outside or another question: the key is shown again")
	check.eq(second.opts.items[1].label, KEY, "with the key")
	w.choose(second, nil)
	local third = w.picks[#w.picks]
	check.truthy(third ~= second, "as often as it takes")
	check.eq(#w.copied, 0, "nothing is copied meanwhile")

	w.choose(third, third.opts.items[2])
	check.eq(w.picks[#w.picks], third, "only “Close without copying” ends it")
	check.eq(#w.copied, 0, "and copies nothing")
	check.eq(count(w, "generate"), 1, "the box was generated once")
end

-- Import and settings pass what was typed to the helper
do
	local w = stub.window(ROOT)
	w.commands.import.run(w.cx())
	w.choose(w.prompts[1], "C:\\made-up\\devices.json")
	check.same(waiting(w, "rpc", "import").data.args, { path = "C:\\made-up\\devices.json" }, "the path")
	w.reply(waiting(w, "rpc", "import"), { ok = true, data = { ids = { "fa-00000001", "fa-00000002" } } })
	check.eq(w.toasts[1].text, "Imported 2 boxes", "how many came in")

	w.advance(300)
	w.reply(waiting(w, "summary"), { ok = true, text = "Boxes 0/2", homes = "C:\\boxes", releases = "C:\\releases" })
	w.commands.settings.run(w.cx())
	check.eq(w.prompts[2].opts.value, "C:\\boxes", "the homes folder starts as it is")
	w.choose(w.prompts[2], "D:\\boxes")
	check.eq(w.prompts[3].opts.value, "C:\\releases", "the releases folder too")
	w.choose(w.prompts[3], "")
	w.choose(w.prompts[4], "")
	check.same(waiting(w, "rpc", "settings").data.args, { homes = "D:\\boxes" }, "only what was given is changed")

	w.commands.settings.run(w.cx())
	w.choose(w.prompts[5], "C:\\boxes")
	w.choose(w.prompts[6], "C:\\releases")
	w.choose(w.prompts[7], "C:\\made-up\\signing.pem")
	check.same(waiting(w, "rpc", "settings").data.args, { signingKeyPath = "C:\\made-up\\signing.pem" }, "the signing key goes as a path, never as text")

	w.commands.settings.run(w.cx())
	w.choose(w.prompts[8], nil)
	check.eq(count(w, "settings"), 2, "a dismissed question changes nothing")
end

-- Carly: reads answer at once, a changing command waits for the user
do
	local w = stub.window(ROOT)
	local list = w.call("list")
	check.eq(list.returned, "wait", "the answer comes later")
	w.reply(waiting(w, "rpc", "list"), {
		ok = true,
		data = {
			{
				id = "fa-0000aaaa",
				label = "Bench",
				aliases = {},
				online = true,
				lastSeen = "2027-01-15T10:00:00.000Z",
				info = { firmware = "0.8.2", rssi = -58, status = { esp = { heap = 91000 } } },
				faults = { { code = "F01", name = "stm_silent", title = "The STM32 is silent", count = 3 } },
				events = { { name = "online", at = "2027-01-15T09:00:00.000Z", text = "Bench is online." } },
			},
		},
	})
	local box = list.replied[1][1]
	check.eq(box.label, "Bench", "the box")
	check.eq(box.firmware, "0.8.2", "its firmware")
	check.eq(box.faults[1].title, "The STM32 is silent", "its fault")
	check.eq(box.info, nil, "without the raw status")
	check.eq(box.events, nil, "and without the event list")

	local read = w.call("command", "Bench", "STM RF STATUS")
	check.same(waiting(w, "rpc", "classify").data.args, { cmd = "STM RF STATUS" }, "the helper says what kind of line it is")
	w.reply(waiting(w, "rpc", "classify"), { ok = true, data = { allowed = true, readOnly = true } })
	check.eq(#w.picks, 0, "a read asks nobody")
	check.same(waiting(w, "rpc", "command").data.args, { box = "Bench", cmd = "STM RF STATUS" }, "and is sent")
	w.reply(waiting(w, "rpc", "command"), { ok = true, data = { mode = "rx" } })
	check.same(read.replied, { { mode = "rx" } }, "the board's reply goes back to Carly")

	local change = w.call("command", "Bench", "GPIO WRITE 4 1")
	w.reply(waiting(w, "rpc", "classify"), { ok = true, data = { allowed = true, readOnly = false } })
	check.eq(count(w, "command"), 1, "a changing command is not sent before the user confirms")
	local question = w.picks[1]
	check.truthy(has(question.opts.items[2].label, 'Send "GPIO WRITE 4 1" to Bench'), "the user sees exactly what would be sent")
	w.choose(question, question.opts.items[2])
	check.eq(count(w, "command"), 2, "confirmed, it is sent once")
	w.reply(waiting(w, "rpc", "command"), { ok = false, error = "Bench is offline." })
	check.same(change.failed, { "Bench is offline." }, "the helper's refusal reaches Carly")

	local refused = w.call("command", "Bench", "GPIO WRITE 4 0")
	w.reply(waiting(w, "rpc", "classify"), { ok = true, data = { allowed = true, readOnly = false } })
	w.choose(w.picks[2], nil)
	check.eq(count(w, "command"), 2, "a dismissed question sends nothing")
	check.truthy(has(refused.failed[1], "was not sent"), "and Carly is told")

	-- Carly's call ended (her wait ran out) while the question stood: confirming sends nothing.
	local late = w.call("command", "Bench", "GPIO WRITE 4 1")
	w.reply(waiting(w, "rpc", "classify"), { ok = true, data = { allowed = true, readOnly = false } })
	late.call.cancelled = true
	w.choose(w.picks[3], w.picks[3].opts.items[2])
	check.eq(count(w, "command"), 2, "a confirmation after the call ended sends nothing to the board")
	local toast = w.toasts[#w.toasts]
	check.eq(toast.level, "warning", "the user is told")
	check.truthy(has(toast.text, "expired") and has(toast.sub or "", '"GPIO WRITE 4 1" was not sent to Bench'), "that it expired and was not sent")

	local unknown = w.call("command", "Bench", "REBOOT")
	w.reply(waiting(w, "rpc", "classify"), { ok = true, data = { allowed = false, readOnly = false } })
	check.eq(count(w, "command"), 2, "a line the firmware does not accept is not sent")
	check.truthy(has(unknown.failed[1], "does not accept"), "and Carly is told why")
end

-- Carly: events, news and open
do
	local w = stub.window(ROOT)
	local events = w.call("events", "Bench", nil)
	check.same(waiting(w, "rpc", "events").data.args, { box = "Bench" }, "the limit is the helper's when none is given")
	w.reply(waiting(w, "rpc", "events"), { ok = true, data = { events = { { name = "offline", at = "2027-01-15T09:00:00.000Z", text = "Bench is offline." } } } })
	check.eq(events.replied[1][1].name, "offline", "the events come back as a list")

	local news = w.call("news", "carly")
	check.same(waiting(w, "rpc", "news").data.args, { cursor = "carly" }, "the cursor")
	w.reply(waiting(w, "rpc", "news"), { ok = true, data = { lines = {} } })
	check.same(news.replied, { {} }, "no news is an empty list, not an error")

	w.panes = { { pane = 9, block = "boxes.panel" } }
	check.eq(w.call("open", "Roof").returned, true, "open answers at once")
	check.same(w.focused, { 9 }, "the pane is focused")
	check.same(waiting(w, "select").data, { op = "select", box = "Roof", pane = 9 }, "and that pane is told which box to select")

	check.eq(pcall(w.call, "status", nil), false, "a call without a box is an error, not a call to the helper")
	check.eq(count(w, "status"), 0, "nothing was sent")
end

---------------------------------------------------------------------------
-- The boxes' agents

-- The window reports its agents, watches what a Chat view shows, and does what the host half asks
do
	local w = stub.window(ROOT)
	w.agents = {
		{ pane = 7, state = "working", cwd = "C:\\boxes\\Bench", command = "omp", model = "big", last_message = "Reading its status.", omp_session_file = "C:\\sessions\\bench.jsonl" },
		{ pane = 2 ^ 44 + 3, state = "idle", cwd = "/srv/app" },
	}
	w.transcripts[7] = {
		{ role = "user", text = "Hello", tools = {} },
		{ role = "assistant", text = "It is idle.", tools = { { name = "device_status", target = "Bench", status = "done" }, { name = "bash", target = "bun test", status = "error" } } },
	}
	w.advance(700)
	local first = waiting(w, "agents")
	check.eq(first.data.window, "w1", "the window names itself")
	check.same(first.data.agents, { { pane = 7, state = "working", cwd = "C:\\boxes\\Bench", command = "omp", model = "big", last = "Reading its status.", session = "C:\\sessions\\bench.jsonl" } }, "its agents, this machine's only")
	check.same(first.data.transcripts, {}, "no conversation is read before the host half asks for one")

	-- The host half asks for pane 7's conversation: a Chat view shows it.
	w.reply(first, { ok = true, chatting = true, watch = { 7, 8 }, jobs = {}, homes = "C:\\boxes" })
	w.advance(2500)
	local second = waiting(w, "agents")
	check.eq(second.data.transcripts["8"], false, "a conversation that cannot be read is said to be so")
	check.same(second.data.transcripts["7"], {
		{ role = "user", text = "Hello", tools = {} },
		{ role = "assistant", text = "It is idle.", tools = { "device_status Bench", "bash bun test · failed" } },
	}, "the watched conversation, each tool call folded to a line")

	-- A message for a running agent: tried once, and the host half hears at once what became of it.
	w.ask_status = "busy"
	w.reply(second, { ok = true, chatting = true, watch = { 7 }, jobs = { { id = "j1", kind = "ask", pane = 7, text = "And now?" } } })
	check.same(w.asked, { { pane = 7, text = "And now?" } }, "the text is handed to the agent's pane")
	local third = waiting(w, "agents")
	check.same(third.data.results, { { id = "j1", status = "busy" } }, "busy is reported as busy, at once")

	-- An outcome the host half did not hear goes again.
	w.reply(third, nil, "timed out")
	w.advance(1000)
	local fourth = waiting(w, "agents")
	check.same(fourth.data.results, { { id = "j1", status = "busy" } }, "an outcome that was not heard is sent again")

	-- Stop, show, a terminal, and a thing it does not know.
	w.reply(fourth, { ok = true, chatting = true, watch = {}, jobs = {
		{ id = "j2", kind = "interrupt", pane = 7 },
		{ id = "j3", kind = "focus", pane = 7 },
		{ id = "j4", kind = "terminal", cwd = "C:\\boxes\\Bench" },
		{ id = "j5", kind = "dance", pane = 7 },
		{ id = "j6", kind = "ask" },
	} })
	check.same(w.interrupted, { 7 }, "interrupt stops the agent's turn")
	check.eq(w.focused[#w.focused], 7, "focus shows its pane")
	check.same(w.terminals, { { host = "local", cwd = "C:\\boxes\\Bench" } }, "a terminal opens in the home, on this machine")
	local fifth = waiting(w, "agents")
	check.same(fifth.data.results, {
		{ id = "j2" },
		{ id = "j3" },
		{ id = "j4" },
		{ id = "j5", error = 'The window half does not know "dance".' },
		{ id = "j6", error = "The job names no pane." },
	}, "each job's outcome, a failure in words")
end

-- Starting a box's agent: its own tab in the Boxes session, and the owner stays where he was
do
	local w = stub.window(ROOT)
	w.advance(700)
	w.reply(waiting(w, "agents"), { ok = true, chatting = true, watch = {}, jobs = {
		{ id = "s1", kind = "start", cwd = "C:\\boxes\\Bench", prompt = "BRIEFING\n\nHello", name = "Bench" },
	} })
	check.eq(w.sessions[2].name, "Boxes", "a Boxes session is made the first time")
	check.same(w.started[1], { prompt = "BRIEFING\n\nHello", cwd = "C:\\boxes\\Bench", how = "replace_if_alone" }, "the agent takes the new session's empty tab, in the box's home")
	check.eq(w.tab_names[141], "Bench", "its tab is named after the box")
	check.eq(w.shown, 1, "and the session the owner was in is shown again")
	local told = waiting(w, "agents")
	check.same(told.data.results, { { id = "s1", pane = 41 } }, "the host half hears which pane it is")

	-- The next box joins the session as another tab; a resumed omp keeps its command.
	w.reply(told, { ok = true, chatting = true, watch = {}, jobs = {
		{ id = "s2", kind = "start", cwd = "C:\\boxes\\Roof", prompt = "Go on", name = "Roof", command = "omp --resume C:/sessions/roof.jsonl" },
		{ id = "s3", kind = "start", cwd = "C:\\boxes\\Roof" },
	} })
	check.eq(#w.sessions, 2, "no second Boxes session")
	check.same(w.started[2], { prompt = "Go on", cwd = "C:\\boxes\\Roof", command = "omp --resume C:/sessions/roof.jsonl", how = "tab" }, "a tab beside the first")
	check.eq(w.shown, 1, "the owner's session again")
	check.same(waiting(w, "agents").data.results, { { id = "s2", pane = 42 }, { id = "s3", error = "The start has no folder or no message." } }, "a start without a message is refused")
end

-- BOXES_AGENTS: made-up agents for the tests; with them nothing is ever started or asked
do
	local path = stub.DIR .. "\\tests\\agents.json"
	local w = stub.window(ROOT, { BOXES_AGENTS = "tests\\agents.json" }, {
		[path] = stub.encode({
			agents = { { pane = 901, state = "idle", cwd = "$HOMES\\bench", session = "$HOMES\\bench\\s.jsonl" } },
			transcripts = { ["901"] = { { role = "assistant", text = "Made up.", tools = {} } } },
		}),
	})
	w.agents = { { pane = 7, state = "working", cwd = "C:\\Work" } }
	w.advance(700)
	local first = waiting(w, "agents")
	check.same(first.data.agents, {}, "before the homes folder is known no agent is reported")
	w.reply(first, { ok = true, chatting = true, watch = { 901 }, homes = "D:\\Boxes", jobs = {
		{ id = "f1", kind = "start", cwd = "D:\\Boxes\\bench", prompt = "Hello" },
		{ id = "f2", kind = "ask", pane = 901, text = "Hello" },
	} })
	check.eq(#w.started + #w.asked, 0, "a fixture's agents are never started or asked")
	local second = waiting(w, "agents")
	check.same(second.data.agents, { { pane = 901, state = "idle", cwd = "D:\\Boxes\\bench", session = "D:\\Boxes\\bench\\s.jsonl" } }, "the made-up agents, in the homes folder")
	check.same(second.data.transcripts, { ["901"] = { { role = "assistant", text = "Made up.", tools = {} } } }, "and their conversations")
	check.truthy(has(second.data.results[1].error, "fixture"), "each job says why nothing happened")
end
