--!strict
-- The host half end to end under a stub Tern: outbox in, directory, store, answers and wake files out, and the
-- owner's pane.
local serde = require("@lune/serde")

local check = require("./check")
local stub = require("./host_stub")

local ROOT = "talk"
local NOW = 1_800_000_000

local function agent(pane: number, title: string, state: string?): any
	return { pane = pane, title = title, cwd = "C:/work/app", model = "sonnet", state = state or "idle", omp = true }
end

local function sync(h: any, window: string, agents: any?, results: any?): any
	return h.send({ op = "sync", window = window, agents = agents, results = results })
end

local function result_of(h: any, id: string): any
	return h.read(`results\\{id}.json`)
end

-- What a window reports of a delivery it took.
local function accepted(delivery: any): any
	return { id = delivery.id, attempt = delivery.attempt, status = "accepted" }
end

-- How often file `name` was written since `disk.written` was last emptied.
local function writes(disk: stub.Disk, name: string): number
	local count = 0
	for _, written in disk.written do
		if written == name then
			count += 1
		end
	end
	return count
end

-- The directory the MCP server reads: handles, what an agent is, and nothing that is not live
do
	local h = stub.host(ROOT, stub.disk(), NOW)
	local first = sync(h, "", nil)
	check.eq(first.want, true, "a window the host does not know is asked for its agents")
	local answer = sync(h, "", { agent(11, "[work] Fix the login", "working"), agent(12, "[work] Fix the login") })
	check.eq(answer.want, false, "then it is known")
	h.tick(1)
	local doc = h.read("agents.json")
	check.eq(#doc.agents, 2, "both agents are listed")
	check.same(
		{ doc.agents[1].pane, doc.agents[1].handle, doc.agents[1].title, doc.agents[1].folder, doc.agents[1].model, doc.agents[1].state, doc.agents[1].engine },
		{ "11", "fix-the-login", "[work] Fix the login", "C:/work/app", "sonnet", "working", "omp" },
		"with pane, handle, title, folder, model, state and engine"
	)
	check.eq(doc.agents[2].handle, "fix-the-login-2", "the namesake has its own handle")
	check.eq(h.send({ op = "agents" }).agents[2].handle, "fix-the-login-2", "Carly's agents() reads the same directory")
end

-- A message from the outbox reaches its receiver's window once, and its sender hears what became of it
do
	local disk = stub.disk()
	local h = stub.host(ROOT, disk, NOW)
	sync(h, "", { agent(1, "Docs"), agent(2, "Tests") })
	sync(h, "2", { agent(3, "Deploy") })
	local id = h.request(2, "deploy", "Ship it.")
	h.request(2, "docs", "And you, read it.")
	disk.written = {}
	h.tick(1)
	check.eq(disk.files[`{stub.DATA}\\outbox\\{id}.json`], nil, "the request is taken out of the outbox")
	check.eq(writes(disk, "messages.jsonl"), 1, "a tick writes the store once, however much changed")
	check.truthy(table.find(disk.written, "messages.jsonl.new") < table.find(disk.written, "messages.jsonl"), "the .new file first")
	check.eq(result_of(h, id), nil, "no answer before a window delivered it")
	disk.written = {}
	local elsewhere = sync(h, "", nil).deliveries
	check.eq(#elsewhere, 1, "the other window gets only its own receiver's message")
	check.eq(elsewhere[1].pane, 1, "not Deploy's")
	local answer = sync(h, "2", nil)
	check.eq(#answer.deliveries, 1, "the receiver's window gets it")
	check.eq(answer.deliveries[1].pane, 3, "for the receiver's pane")
	check.eq(h.read("messages.jsonl")[1].state, "handed", "the hand-out is on disk before the window has it")
	check.eq(h.read("messages.jsonl.new")[1].state, "handed", "in both files")
	check.eq(#sync(h, "2", nil).deliveries, 0, "it is handed out once")
	disk.written = {}
	sync(h, "", nil, { accepted(elsewhere[1]) })
	check.eq(writes(disk, "messages.jsonl") + writes(disk, "messages.jsonl.new"), 0, "a report alone waits for the tick to be written")
	h.tick(1)
	check.eq(h.read("messages.jsonl")[2].state, "delivered", "which writes it")

	-- The host half goes down before the window reports, in the middle of writing the store's second file.
	local main = `{stub.DATA}\\messages.jsonl`
	disk.files[main] = string.sub(disk.files[main], 1, #disk.files[main] // 3)
	local reloaded = stub.host(ROOT, disk, NOW + 2)
	check.eq(#sync(reloaded, "2", { agent(3, "Deploy") }).deliveries, 0, "a reloaded host does not hand it out again")
	sync(reloaded, "2", nil, { accepted(answer.deliveries[1]) })
	reloaded.tick(1)
	check.same(
		result_of(reloaded, id),
		{ v = 1, id = id, ok = true, state = "delivered", text = "Sent to @deploy; it reads it once its current turn ends." },
		"the sender's answer is written once the window reported"
	)
	check.eq(reloaded.read("messages.jsonl")[1].state, "delivered", "and the store says delivered")
	check.eq(#reloaded.read("messages.jsonl"), 2, "with both messages: the torn file was made whole again")

	-- Both store files are lost: the next message still gets an id nobody had.
	disk.files[main], disk.files[main .. ".new"] = nil, nil
	local emptied = stub.host(ROOT, disk, NOW + 4)
	sync(emptied, "", { agent(1, "Docs"), agent(2, "Tests") })
	emptied.request(2, "docs", "After the loss.")
	emptied.tick(1)
	check.eq(emptied.read("messages.jsonl")[1].id, 3, "ids do not start over")
end

-- A hand-out that cannot be stored does not leave the host
do
	local disk = stub.disk()
	local h = stub.host(ROOT, disk, NOW)
	sync(h, "", { agent(1, "Docs"), agent(2, "Tests") })
	h.request(2, "docs", "Careful.")
	disk.refuse = "messages.jsonl"
	h.tick(1)
	check.eq(#sync(h, "", nil).deliveries, 0, "nothing is handed out while the store cannot be written")
	disk.refuse = nil
	check.eq(#sync(h, "", nil).deliveries, 1, "it goes out once the store is written again")
end

-- An unknown handle is answered with the handles there are; a request nobody took in time is thrown away
do
	local disk = stub.disk()
	local h = stub.host(ROOT, disk, NOW)
	sync(h, "", { agent(1, "Docs"), agent(2, "Tests") })
	local id = h.request(2, "nobody", "Hello")
	h.tick(1)
	check.same(
		result_of(h, id),
		{ v = 1, id = id, ok = false, state = "failed", text = 'No agent called "nobody". Agents: docs (Docs).' },
		"refused with the list"
	)
	local stale = h.request(2, "docs", "From a server that is gone")
	h.tick(120)
	sync(h, "", { agent(1, "Docs"), agent(2, "Tests") })
	check.eq(disk.files[`{stub.DATA}\\outbox\\{stale}.json`], nil, "an old request is removed")
	check.eq(#sync(h, "", nil).deliveries, 0, "and not delivered")
end

-- A bot without a pane: one wake file in the bots plugin's folder, through a temporary file and a rename
do
	local disk = stub.disk()
	disk.dirs[stub.BOTS] = true
	disk.files[stub.BOTS .. "\\bots.json"] = serde.encode("json", { v = 1, bots = { { handle = "watchdog", name = "Watchdog", enabled = true, paused = false } } })
	local h = stub.host(ROOT, disk, NOW)
	sync(h, "", { agent(2, "Tests") })
	local id = h.request(2, "watchdog", "The build is red.")
	h.tick(1)
	check.eq(result_of(h, id).state, "woken", "the sender hears the bot is being woken")
	check.eq(#h.procs, 1, "exactly one wake file is written")
	local proc = h.procs[1]
	check.same({ proc.argv[2], proc.argv[3], proc.argv[4] }, { "-B", "C:\\plugins\\talk\\talk_mcp.py", "put" }, "by the helper that renames")
	local folder, name = string.match(proc.argv[5], "^(.*)\\([^\\]+)%.json$")
	check.eq(folder, stub.BOTS .. "\\wake", "into the bots plugin's wake folder")
	local wake = serde.decode("json", proc.opts.stdin)
	check.same(
		wake,
		{ v = 1, id = name, handle = "watchdog", from = "tests", text = '[talk] Message from @tests; to answer: agent_send to="tests".\n@tests (omp) says: The build is red.' },
		"of the documented shape, named after its id"
	)
	h.tick(1)
	h.tick(1)
	check.eq(#h.procs, 1, "and it is not written again")
	-- Without a Python the file is written in place rather than not at all.
	proc.done({ status = 9009, stdout = "", stderr = "", timed_out = false })
	check.same(serde.decode("json", disk.files[proc.argv[5]]), wake, "a failed helper falls back to a plain write")
	check.same(h.read("agents.json").bots, { { handle = "watchdog", name = "Watchdog" } }, "the directory lists the bot")
end

-- The owner's pane: threads, a held pair, resume by key, writing as the owner
do
	local h = stub.host(ROOT, stub.disk(), NOW)
	sync(h, "", { agent(1, "Docs"), agent(2, "Tests") })
	local block = h.blocks.threads
	local cx = h.cx(40)
	local view = block.init(cx, {}, nil)
	local function text(): string
		local drawn = block.view(view, cx)
		return stub.text(drawn.main) .. "\n" .. stub.text(drawn.dock)
	end
	check.truthy(string.find(text(), "No agent has written to another yet.", 1, true), "an empty pane says so")

	local held: string? = nil
	for i = 1, 7 do
		held = h.request(2, "docs", `Message {i}`)
		h.tick(1)
		local answer = sync(h, "", nil)
		local results = {}
		for _, delivery in answer.deliveries do
			table.insert(results, accepted(delivery))
		end
		local after = sync(h, "", nil, results)
		if i == 7 then
			check.eq(#answer.notices + #after.notices, 1, "the window is handed one notification for the pair")
		end
	end
	check.truthy(string.find(result_of(h, held :: string).text, "Do not retry", 1, true), "the seventh message's sender is told not to retry")
	check.truthy(h.renders > 0, "the pane is drawn again as messages arrive")
	local shown = text()
	check.truthy(string.find(shown, "@docs", 1, true) and string.find(shown, "@tests", 1, true), "the thread names its two agents")
	check.truthy(string.find(shown, "held · 1 wait", 1, true), "and shows it is held")
	check.truthy(string.find(shown, "Message 7", 1, true), "with the held message")
	check.eq(block.title(view), "Talk · 1 held", "the title counts held pairs")

	check.truthy(block.key(view, stub.key("r", "r"), cx) ~= false, "r is taken")
	check.eq(string.find(text(), "held · 1 wait", 1, true), nil, "r lets the pair go on")
	local released = sync(h, "", nil).deliveries
	check.eq(#released, 1, "the held message goes out")
	check.truthy(string.find(released[1].text, "Message 7", 1, true), "as it was written")
	check.eq(block.title(view), "Talk", "nothing is held any more")

	-- Writing as the owner: w, the text, enter.
	block.key(view, stub.key("w", "w"), cx)
	for _, char in { "S", "t", "o", "p", "space", "ş" } do
		block.key(view, stub.key(char, if char == "space" then " " else char), cx)
	end
	block.key(view, stub.key("backspace"), cx)
	block.key(view, stub.key("paste", "now,\nplease"), cx)
	check.truthy(string.find(text(), "To @docs as the owner: ", 1, true), "the dock shows who is written to")
	block.key(view, stub.key("tab"), cx)
	check.truthy(string.find(text(), "To @tests as the owner: ", 1, true), "tab picks the thread's other agent")
	block.key(view, stub.key("enter"), cx)
	local from_owner = sync(h, "", nil, { accepted(released[1]) }).deliveries
	check.eq(#from_owner, 1, "the owner's message is queued for the agent")
	check.eq(from_owner[1].pane, 2, "the one he picked")
	check.truthy(string.find(from_owner[1].text, "The owner says (about your conversation with @docs): Stop now, please", 1, true), "with the text he typed")
	check.eq(block.key(view, stub.key("x", "x"), cx), false, "after sending, keys are commands again")

	-- A menu action from the table row, and the resume-everything command's message.
	block.event(view, { ev = "action", act = "Write to @docs", item = "pane:1|pane:2" }, cx)
	check.truthy(string.find(text(), "To @docs as the owner: ", 1, true), "the row menu starts a message too")
	block.key(view, stub.key("escape"), cx)
	check.eq(h.send({ op = "resume_all" }).count, 0, "resume everything: nothing held now")
	check.same(block.save(view), { selected = "pane:1|pane:2" }, "the selection is what a restart keeps")
end
