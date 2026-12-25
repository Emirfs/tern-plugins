--!strict
-- What other plugins and programs rely on (README, "For other plugins and programs"): the directory
-- `bots.json`, a wake file the owner wrote elsewhere, a request to make a bot, the links that show a bot, and
-- the files of a made-up crew as a reader finds them (`tests/contract/`).
local fs = require("@lune/fs")
local process = require("@lune/process")
local serde = require("@lune/serde")

local check = require("./check")
local stub = require("./stub")

local ROOT = "bots"

local function encode(value: any): string
	return serde.encode("json", value)
end

local function decode(text: string): any
	return serde.decode("json", text)
end

-- Writes a version 2 definition; `fields` override a bot that is on, always, with no routine.
local function put_bot(world: stub.World, handle: string, fields: { [string]: any }?)
	local def: { [string]: any } = {
		version = 2,
		handle = handle,
		name = string.upper(string.sub(handle, 1, 1)) .. string.sub(handle, 2),
		job = `Look after the {handle} things.`,
		cwd = "/work",
		enabled = true,
		paused = false,
		hours = "always",
		routines = {},
	}
	for key, value in fields or {} :: { [string]: any } do
		def[key] = value
	end
	world.dirs["/work"] = true
	world.dirs[def.cwd] = true
	world.files[`/data/bots/{handle}/bot.json`] = encode(def)
end

local function entries(world: stub.World, handle: string, name: string): { any }
	local out: { any } = {}
	for line in string.gmatch(world.files[`/data/bots/{handle}/{name}`] or "", "[^\n]+") do
		table.insert(out, decode(line))
	end
	return out
end

-- The directory as another program reads it, by handle.
local function directory(world: stub.World): ({ [string]: any }, any)
	local read = decode(world.files["/data/bots.json"])
	local by_handle: { [string]: any } = {}
	for _, bot in read.bots do
		by_handle[bot.handle] = bot
	end
	return by_handle, read
end

local function poll(h: stub.Host, key: string): { any }
	local agents = {}
	for _, agent in h.world.agents do
		local seen: any = agent
		table.insert(agents, { pane = agent.pane, state = agent.state, last = seen.last })
	end
	return h.send({ op = "poll", window = key, agents = agents }).jobs
end

-- The window found no pane and started the bot's agent.
local function started(world: stub.World, job: any): number
	world.next_pane += 1
	local pane = world.next_pane
	world.panes[pane] = true
	table.insert(world.agents, { pane = pane, state = "working", cwd = "/work" })
	world.files[`/data/taken/{job.id}.json`] = encode({ v = 1, id = job.id, result = "started", pane = pane })
	return pane
end

local function agent_of(world: stub.World, pane: number): any
	for _, agent in world.agents do
		if agent.pane == pane then
			return agent
		end
	end
	error("no such agent")
end

local function key(name: string, mods: { [string]: boolean }?): any
	local k: any = { name = name, text = if #name == 1 then name else nil, ctrl = false, alt = false, meta = false, shift = false }
	if name == "space" then
		k.text = " "
	end
	for mod in mods or {} :: { [string]: boolean } do
		k[mod] = true
	end
	return k
end

local function has(text: any, part: string): boolean
	return type(text) == "string" and string.find(text, part, 1, true) ~= nil
end

local function iso(at: number): string
	return os.date("!%Y-%m-%dT%H:%M:%SZ", at) :: string
end

---------------------------------------------------------------------------
-- 1. The directory
do
	local world = stub.world()
	world.dirs["/home/owner/boxes/bench"] = true
	put_bot(world, "bench", { cwd = "~/boxes/bench", role = "Looks after the box Bench" })
	put_bot(world, "loose")
	world.files["/data/bots/nights/bot.json"] = encode({ version = 2, handle = "nights", name = "Nights", job = "x", cwd = " /work ", hours = "nights" })
	world.files["/data/bots/torn/bot.json"] = '{"handle": "torn", '
	world.files["/data/bots/nowhere/bot.json"] = encode({ version = 2, handle = "nowhere", job = "x" })
	local h = stub.host(ROOT, world)
	h.tick()

	local bots, read = directory(world)
	check.eq(read.v, 1, "the directory keeps its version")
	check.eq(#read.bots, 5, "and lists every bot, also one that cannot run")
	local bench = bots.bench
	check.eq(bench.folder, "/home/owner/boxes/bench", "a bot's folder is its cwd with ~ expanded")
	check.eq(bench.role, "Looks after the box Bench", "its role is there")
	check.same({ bench.name, bench.enabled, bench.paused, bench.state, bench.waiting }, { "Bench", true, false, "idle", 0 }, "beside what was always there")
	check.eq(bench.job, "Look after the bench things.", "and its job")
	check.eq(bench.ask, nil, "no question waits")
	check.eq(bench.working_since, nil, "and it does not work")
	check.eq(bots.loose.role, nil, "a bot without a role line has no role")
	check.eq(bots.loose.folder, "/work", "an absolute folder stays as the definition wrote it")

	-- A definition that does not validate is listed with its problem, and with its folder when it names one.
	check.eq(bots.nights.state, "needs you", "a bot whose definition does not validate needs the owner")
	check.truthy(has(bots.nights.problem, '"hours"'), "its problem is in the directory")
	check.eq(bots.nights.folder, "/work", "and so is its folder, so a reader knows whose bot needs fixing")
	check.same({ bots.nights.enabled, bots.nights.paused, bots.nights.job }, {}, "it has no switches and no job")
	check.eq(bots.nights.name, "nights", "and goes by its handle")
	check.eq(bots.torn.folder, nil, "a file that is no JSON names no folder")
	check.eq(bots.nowhere.folder, nil, "nor does a definition without a cwd")
	check.truthy(has(bots.nowhere.problem, '"cwd" is missing.'), "which is its problem")

	-- Carly reads the same entries.
	check.same(h.send({ op = "bots" }).bots, read.bots, "bots() returns what the directory holds")

	-- A question the bot asked is there while it waits.
	world.files["/data/told/n1.json"] = encode({ v = 1, handle = "bench", kind = "ask", id = "7c2e", text = "Reboot it now?", choices = { "Reboot", "Wait" }, at = world.now })
	world.files["/data/told/n2.json"] = encode({ v = 1, handle = "loose", kind = "ask", id = "open1", text = "Which one?", at = world.now })
	local asked_at = world.now
	world.now += 30
	h.tick()
	bots = directory(world)
	check.same(bots.bench.ask, { id = "7c2e", text = "Reboot it now?", choices = { "Reboot", "Wait" }, at = iso(asked_at) }, "the open question, with its choices and when it was asked")
	check.same(bots.loose.ask, { id = "open1", text = "Which one?", at = iso(asked_at) }, "a question without choices has none")

	-- The owner answers from elsewhere: the question is gone, the bot works, and the directory says since when.
	world.files["/data/wake/boxes-1.json"] = encode({ v = 1, id = "boxes-1", handle = "bench", text = "Wait", owner = true, ask = "7c2e" })
	h.tick()
	bots = directory(world)
	check.eq(bots.bench.ask, nil, "an answered question is no longer in the directory")
	check.eq(bots.bench.waiting, 1, "the answer waits for a window")
	local jobs = poll(h, "a")
	local agent_pane = started(world, jobs[1])
	local woke_at = world.now
	poll(h, "a")
	world.now += 20
	h.tick()
	bots = directory(world)
	check.eq(bots.bench.state, "working", "the bot works")
	check.eq(bots.bench.working_since, iso(woke_at), "since its agent took the wake")
	check.eq(bots.bench.pane, agent_pane, "in its pane")
	agent_of(world, agent_pane).state = "idle"
	world.now += 40
	poll(h, "a")
	h.tick()
	bots = directory(world)
	check.eq(bots.bench.state, "idle", "its turn over, it is idle")
	check.eq(bots.bench.working_since, nil, "and works since nothing")

	-- The file is written when what it says changed, not at every tick.
	world.files["/data/bots.json"] = "as it was"
	h.tick()
	check.eq(world.files["/data/bots.json"], "as it was", "a tick that changes nothing does not write the directory")
end

---------------------------------------------------------------------------
-- 2. The owner writes from elsewhere
do
	-- The same words, once in the pane's message box and once in a wake file.
	local function fresh(): (stub.World, stub.Host)
		local world = stub.world()
		put_bot(world, "bench")
		local h = stub.host(ROOT, world)
		h.tick()
		return world, h
	end
	local in_pane, pane_host = fresh()
	local crew = pane_host.blocks.crew
	local pane = crew.init(pane_host.cx, {}, nil)
	crew.key(pane, key("enter"), pane_host.cx)
	for _, char in string.split("Why did it drop off?", "") do
		crew.key(pane, key(if char == " " then "space" else char), pane_host.cx)
	end
	crew.key(pane, key("enter"), pane_host.cx)

	local world, h = fresh()
	world.files["/data/wake/boxes-7f3a.json"] = encode({ v = 1, id = "boxes-7f3a", handle = "bench", text = "Why did it drop off?", owner = true, from = "@boxes" })
	h.tick()
	check.eq(world.files["/data/wake/boxes-7f3a.json"], nil, "the file is gone once it was taken")
	check.eq(world.files["/data/bots/bench/chat.jsonl"], in_pane.files["/data/bots/bench/chat.jsonl"], "the conversation holds what the message box would have written, to the byte")
	local chat = entries(world, "bench", "chat.jsonl")
	check.same(chat, { { at = world.now, kind = "owner", text = "Why did it drop off?" } }, "one entry of the owner's")
	local from_file, from_pane = poll(h, "a"), poll(pane_host, "a")
	check.eq(from_file[1].text, from_pane[1].text, "and the bot is woken with the same words")
	check.truthy(has(from_file[1].text, "[Message from the owner] Why did it drop off?"), "the owner's, whatever `from` said")
	check.eq(has(from_file[1].text, "@boxes"), false, "(`from` is ignored)")

	-- The same id is taken once.
	world.files["/data/wake/again.json"] = encode({ v = 1, id = "boxes-7f3a", handle = "bench", text = "Why did it drop off?", owner = true })
	h.tick()
	check.eq(world.files["/data/wake/again.json"], nil, "a file with an id that was taken is deleted")
	check.eq(#entries(world, "bench", "chat.jsonl"), 1, "and says nothing a second time")

	-- With `ask` naming the open question it is the answer.
	started(world, from_file[1])
	world.files["/data/told/q.json"] = encode({ v = 1, handle = "bench", kind = "ask", id = "q1", text = "Keep it or reboot it?", choices = { "Keep it and wait", "Reboot" }, at = world.now })
	h.tick()
	world.now += 60
	world.files["/data/wake/boxes-7f3b.json"] = encode({ v = 1, id = "boxes-7f3b", handle = "bench", text = "Keep it and wait", owner = true, ask = "q1" })
	h.tick()
	chat = entries(world, "bench", "chat.jsonl")
	check.same(chat[#chat], { at = world.now, kind = "answer", ask = "q1", text = "Keep it and wait" }, "an owner's wake that names the open question is its answer")
	local pending = h.state().bots.bench.pending
	check.eq(pending[#pending].text, "[Answer from the owner] You asked: Keep it or reboot it?\nThe owner answers: Keep it and wait", "and wakes the bot with the question and the answer")
	local record = entries(world, "bench", "activity.jsonl")
	check.eq(record[#record].kind, "answer", "the answer is on the record")

	-- An `ask` that names no open question (answered already, or never asked) is a message.
	world.files["/data/wake/late.json"] = encode({ v = 1, id = "late", handle = "bench", text = "Reboot after all", owner = true, ask = "q1" })
	world.files["/data/wake/never.json"] = encode({ v = 1, id = "never", handle = "bench", text = "And tell me when", owner = true, ask = "zzz" })
	h.tick()
	chat = entries(world, "bench", "chat.jsonl")
	check.eq(chat[#chat - 1].kind, "owner", "a question that was answered takes no second answer: it is a message")
	check.eq(chat[#chat].kind, "owner", "so is an answer to a question that was never asked")
	check.eq(chat[#chat].ask, nil, "with no question named")

	-- Without `owner` a wake file is what it always was: another agent's message, not the owner's words.
	local before = #chat
	world.files["/data/wake/talk.json"] = encode({ v = 1, id = "talk-1", handle = "bench", text = "Is it up?", from = "@planner" })
	h.tick()
	check.eq(#entries(world, "bench", "chat.jsonl"), before, "another agent's message is no entry of the owner's")
	pending = h.state().bots.bench.pending
	check.truthy(has(pending[#pending].text, "[Message from @planner] Is it up?"), "it wakes the bot as before")

	-- A file that is wrong is deleted and named, as ever.
	world.files["/data/wake/odd.json"] = encode({ v = 1, id = "odd", handle = "bench", text = "x", owner = "yes" })
	world.files["/data/wake/odd2.json"] = encode({ v = 1, id = "odd2", handle = "bench", text = "x", owner = true, ask = 7 })
	h.tick()
	check.eq(world.files["/data/wake/odd.json"], nil, "an owner that is no true or false makes the file no wake")
	check.eq(#entries(world, "bench", "chat.jsonl"), before, "nothing is said")
	local problems = encode(h.state().problems)
	check.truthy(has(problems, "Wake file odd.json has an") and has(problems, "that is not true or false; it was removed."), "and the pane names it")
	check.truthy(has(problems, "odd2.json names a question that is not text"), "as it does a question that is no text")

	-- As long as the owner's words: what the message box would cut, a wake file has cut too.
	world.files["/data/wake/long.json"] = encode({ v = 1, id = "long", handle = "bench", text = string.rep("x", 20000), owner = true })
	h.tick()
	chat = entries(world, "bench", "chat.jsonl")
	check.truthy(#chat[#chat].text < 20000 and #chat[#chat].text >= 16000, "a text past the limit is cut as the message box cuts it")
end

---------------------------------------------------------------------------
-- 3. Another program makes a bot
do
	local world = stub.world()
	world.dirs["/work"] = true
	world.dirs["C:/boxes/homes/bench"] = true
	local h = stub.host(ROOT, world)
	h.tick()
	local function request(id: string, body: { [string]: any }): any
		body.v = 1
		world.files[`/data/requests/{id}.json`] = encode(body)
		h.tick()
		check.eq(world.files[`/data/requests/{id}.json`], nil, "a request is taken in once")
		return decode(world.files[`/data/answers/{id}.json`])
	end
	local wanted = {
		op = "create",
		by = "Boxes",
		name = "Bench",
		role = "Looks after the box Bench",
		job = "Look after the bench box and say what it needs.",
		instructions = "Never flash it.",
		cwd = "C:/boxes/homes/bench",
	}
	local made = request("c1", table.clone(wanted))
	check.same(made, { v = 1, request = "c1", ok = true, handle = "bench" }, "the answer names the bot that was made")
	local def = decode(world.files["/data/bots/bench/bot.json"])
	check.same(def, {
		version = 2,
		handle = "bench",
		name = "Bench",
		role = "Looks after the box Bench",
		job = "Look after the bench box and say what it needs.",
		instructions = "Never flash it.",
		cwd = "C:/boxes/homes/bench",
		enabled = true,
		paused = false,
		hours = "always",
		routines = {},
	}, "its definition is what the form would have written: version 2, on, not paused, no routines")
	local record = entries(world, "bench", "activity.jsonl")
	check.eq(record[1].kind, "setup", "its activity starts with its making")
	check.eq(record[1].text, "Boxes made this bot", "and says who made it")
	local bots = directory(world)
	check.eq(bots.bench.folder, "C:/boxes/homes/bench", "the directory lists it with its folder")
	check.eq(bots.bench.state, "idle", "ready to be written to")

	-- A name that is taken gets a handle of its own.
	check.eq(request("c2", table.clone(wanted)).handle, "bench-2", "a second Bench gets a free handle")
	check.eq(decode(world.files["/data/bots/bench-2/bot.json"]).name, "Bench", "under the same name")

	-- What is wrong is said as a definition's problem is, and nothing is made.
	local function refused(id: string, change: { [string]: any }): string
		local body: { [string]: any } = table.clone(wanted)
		for name, value in change do
			body[name] = if value == "none" then nil else value
		end
		local answer = request(id, body)
		check.eq(answer.ok, false, `{id} is refused`)
		check.eq(answer.handle, nil, "and names no bot")
		return answer.error
	end
	check.eq(refused("c3", { cwd = "none" }), '"cwd" is missing.', "a bot needs a folder")
	check.eq(refused("c4", { cwd = "C:/boxes/homes/attic" }), "Its folder C:/boxes/homes/attic does not exist.", "one that exists")
	check.eq(refused("c5", { job = "  " }), '"job" is empty.', "and a job")
	check.eq(refused("c6", { name = "none" }), '"name" is missing.', "and a name")
	check.eq(refused("c7", { role = 7 }), '"role" must be text.', "a role is text")
	check.truthy(has(refused("c8", { name = "!!!" }), "A name needs a letter or a digit"), "a handle has to come out of the name")
	check.eq(world.files["/data/bots/bench-3/bot.json"], nil, "a refused request makes nothing")
	check.eq(#decode(world.files["/data/bots.json"]).bots, 2, "and the directory still lists two")

	-- Without `by` it is the owner's own.
	local own = request("c9", { op = "create", name = "Porch", job = "Watch the porch.", cwd = "/work" })
	check.eq(own.handle, "porch", "a request that says no maker is made too")
	check.eq(entries(world, "porch", "activity.jsonl")[1].text, "You made this bot", "as the owner's")
end

-- Under TERN_BOTS_SEED the plugin only shows: what the owner wrote and the bot that was asked for go into
-- the files, but no wake is handed to a window and no command runs.
do
	local world = stub.world()
	put_bot(world, "bench", { routines = { { id = "r1", what = "Look.", when = { command = "./news.sh", every_minutes = 1 } } } })
	world.env.TERN_BOTS_SEED = "tests/fixture"
	local h = stub.host(ROOT, world)
	h.tick()
	world.files["/data/wake/w1.json"] = encode({ v = 1, id = "w1", handle = "bench", text = "Hello", owner = true })
	world.files["/data/requests/c1.json"] = encode({ v = 1, op = "create", by = "Boxes", name = "Porch", job = "Watch it.", cwd = "/work" })
	world.now += 600
	h.tick()
	check.eq(entries(world, "bench", "chat.jsonl")[1].text, "Hello", "looked at only, the owner's words still go into the conversation")
	check.eq(decode(world.files["/data/answers/c1.json"]).handle, "porch", "and a bot that was asked for is made")
	check.eq(#poll(h, "a"), 0, "but no wake is handed to a window")
	check.eq(#h.procs, 0, "and no command runs")
end

---------------------------------------------------------------------------
-- 4. Links that show a bot
do
	local world = stub.world()
	put_bot(world, "bench")
	put_bot(world, "porch")
	local h = stub.host(ROOT, world)
	h.tick()
	local window = stub.window(ROOT, world, "a", function()
		return h
	end)

	-- No Bots pane is open: one opens for that bot, on that view.
	check.same(window.link("tern-bots:bot/porch/activity"), { handled = true }, "the link is this plugin's")
	check.eq(#window.new_blocks, 1, "with no Bots pane open, one opens")
	check.eq(window.new_blocks[1].kind, "bots.crew", "the Bots block")
	check.same(window.new_blocks[1].args, { "bot", "porch", "activity" }, "told which bot and which view")
	local crew = h.blocks.crew
	local opened = crew.init(h.cx, window.new_blocks[1].args, nil)
	check.same({ opened.selected, opened.tab }, { "porch", "activity" }, "the fresh pane starts there")
	check.same({ crew.init(h.cx, { "bot", "bench" }, nil).selected, crew.init(h.cx, { "bot", "bench" }, nil).tab }, { "bench", "chat" }, "without a view it is the conversation")
	check.eq(crew.init(h.cx, { "bot", "ghost", "setup" }, nil).tab, "chat", "a pane opened for a bot that is gone is an ordinary pane")

	-- A Bots pane is open: it is focused and told.
	local pane = crew.init(h.cx, {}, nil)
	pane.form = { kind = "bot" } :: any
	window.block_panes = { { pane = 3, block = "boxes.fleet" }, { pane = h.cx.pane, block = "bots.crew" } }
	window.new_blocks = {}
	window.focus = 3
	check.same(window.link("tern-bots:bot/porch/routines"), { handled = true }, "the link is handled")
	check.eq(#window.new_blocks, 0, "the pane that is open is used")
	check.eq(window.focus, h.cx.pane, "it gets the focus")
	check.same({ pane.selected, pane.tab }, { "porch", "routines" }, "and shows that bot on that view")
	check.eq(pane.form, nil, "whatever lay over it is put away")
	window.link("tern-bots:bot/bench")
	check.same({ pane.selected, pane.tab }, { "bench", "routines" }, "a link without a view picks the bot and leaves the view")

	-- A bot or a view that is not there: a toast, nothing opens, nothing moves.
	window.focus = 3
	check.same(window.link("tern-bots:bot/ghost"), { handled = true }, "a link to a bot that is not there is still handled")
	check.truthy(has(window.toasts[#window.toasts], "There is no bot @ghost."), "and says that there is none")
	check.same(window.link("tern-bots:bot/porch/inbox"), { handled = true }, "so is one to a view that is none")
	check.truthy(has(window.toasts[#window.toasts], 'Bots has no view "inbox"'), "which is said too")
	check.same({ pane.selected, pane.tab, window.focus, #window.new_blocks }, { "bench", "routines", 3, 0 }, "neither moved anything")
	window.block_panes = {}
	window.link("tern-bots:bot/ghost/chat")
	check.eq(#window.new_blocks, 0, "nor does a link to no bot open a pane")

	-- Other links are not this plugin's.
	check.eq(window.link("https://example.com/tern-bots:bot/bench"), nil, "another link is left to Tern")

	-- `tern-bots:beside/<handle>`: that bot alone in a pane of its own, right of the last one, all of one width.
	window.block_panes = { { pane = h.cx.pane, block = "bots.crew" }, { pane = 4, block = "boxes.panel" } }
	window.new_blocks, window.focus = {}, h.cx.pane
	check.same(window.link("tern-bots:beside/porch"), { handled = true }, "the link is handled")
	check.same(window.new_blocks[1].args, { "only", "porch" }, "a pane opens for that bot alone")
	check.same(window.new_blocks[1].opts, { target = 4, dir = "right" }, "right of the last bot or box")
	check.eq(#window.evened, 1, "and the tab's panes share its width")
	local beside: number = window.new_blocks[1].pane
	local lone = crew.init({ pane = beside, cols = 78, rows = 60, cwd = "/work", frame = function() end, render = function() end } :: any, window.new_blocks[1].args, nil)
	window.link("tern-bots:beside/porch")
	check.same({ #window.new_blocks, window.focus }, { 1, beside }, "a bot that is open beside is focused, not opened twice")
	window.commands.open.run(window.cx)
	check.eq(window.focus, h.cx.pane, "Bots: open goes to the pane with every bot")
	window.link("tern-bots:bot/porch")
	check.eq(window.focus, beside, "a link to that bot goes to its own pane")
	table.insert(window.block_panes, { pane = 6 })
	window.link("tern-bots:beside/bench")
	check.same({ #window.new_blocks, #window.evened }, { 2, 1 }, "beside a terminal too, but nothing is resized")

	-- The pane itself: that bot, picked with a select, without the list and the head row.
	local view = crew.view(lone, h.cx)
	check.eq(stub.find(view, "main.head"), nil, "no head row")
	check.eq(stub.find(view, "main.body.side"), nil, "no list, however wide")
	check.eq(stub.find(view, "main.body.strip"), nil, "and no strip")
	check.eq(stub.find(view, "main.body.detail.who.actions.pick").p.value, "porch", "a select names the bot")
	crew.event(lone, { ev = "change", id = "main.body.detail.who.actions.pick", value = "bench" }, h.cx)
	check.eq(lone.selected, "bench", "and picks another")
	local answer = h.send({ op = "poll", window = "a", agents = {} })
	check.same(answer.alone, { { pane = beside, handle = "bench" } }, "the window hears which pane shows which bot alone")
	check.same(crew.save(lone), { selected = "bench", tab = "chat", alone = true }, "a restart keeps it")
	local back = crew.init(h.cx, { "only", "porch" }, crew.save(lone))
	check.same({ back.selected, back.alone }, { "bench", true }, "on the bot it showed last")
	crew.event(lone, { ev = "action", id = "main.body.detail.who.actions.more", act = "show-all" }, h.cx)
	check.truthy(stub.find(crew.view(lone, h.cx), "main.head"), "Show every bot here makes it the whole pane")
end

---------------------------------------------------------------------------
-- 5. The files of a made-up crew, as a reader finds them
--
-- `tests/contract/` holds `bots.json` and one bot's `chat.jsonl` and `activity.jsonl`, written by this very
-- run of the host half over a fixed clock. A test of a plugin that reads them (Boxes) takes them from there.
do
	local world = stub.world()
	for _, name in { "bench", "porch", "attic" } do
		world.dirs[`C:/boxes/homes/{name}`] = true
	end
	put_bot(world, "attic", { role = "Looks after the box Attic", cwd = "C:/boxes/homes/attic" })
	put_bot(world, "bench", { role = "Looks after the box Bench", cwd = "C:/boxes/homes/bench" })
	put_bot(world, "porch", { role = "Looks after the box Porch", cwd = "C:/boxes/homes/porch" })
	local h = stub.host(ROOT, world)
	h.tick()
	local function owner(id: string, handle: string, text: string, ask: string?): number
		world.files[`/data/wake/{id}.json`] = encode({ v = 1, id = id, handle = handle, text = text, owner = true, ask = ask })
		h.tick()
		local pane: number? = nil
		for _, job in poll(h, "a") do
			pane = job.pane
			if pane then
				world.files[`/data/taken/{job.id}.json`] = encode({ v = 1, id = job.id, result = "asked", pane = pane })
				agent_of(world, pane).state = "working"
			else
				pane = started(world, job)
			end
		end
		poll(h, "a")
		return pane :: number
	end
	local function told(id: string, note: { [string]: any })
		note.v, note.at = 1, world.now
		world.files[`/data/told/{id}.json`] = encode(note)
		h.tick()
	end
	local function turn_over(pane: number, last: string)
		agent_of(world, pane).state = "idle"
		agent_of(world, pane).last = last
		poll(h, "a")
		h.tick()
	end

	-- Bench: a short conversation, a question answered, then idle.
	local bench = owner("boxes-1", "bench", "Why did it drop off Wi-Fi this morning?")
	world.now += 45
	told("t1", { handle = "bench", kind = "tell", text = "The access point restarted at 07:12; the box was back after 40 seconds. Nothing is wrong with the box." })
	world.now += 5
	turn_over(bench, "Told the owner.")
	world.now += 300
	bench = owner("boxes-2", "bench", "Should it reboot when that happens again?")
	world.now += 30
	told("t2", { handle = "bench", kind = "ask", id = "a1", text = "A reboot costs two minutes of readings. Reboot it when Wi-Fi drops again?", choices = { "Reboot it", "Leave it" } })
	turn_over(bench, "Asked the owner.")
	world.now += 120
	bench = owner("boxes-3", "bench", "Leave it", "a1")
	world.now += 20
	told("t3", { handle = "bench", kind = "tell", text = "Noted: I leave it running and tell you when it drops." })
	turn_over(bench, "Done.")

	-- Porch: asked, and waits for the answer.
	world.now += 60
	local porch = owner("boxes-4", "porch", "Is its firmware current?")
	world.now += 40
	told("t4", { handle = "porch", kind = "ask", id = "b7", text = "It runs 0.8.2 and 0.9.0 is out. Update it now?", choices = { "Update now", "Tonight", "Not yet" } })
	turn_over(porch, "Asked the owner.")

	-- Attic: at work.
	world.now += 90
	owner("boxes-5", "attic", "Find out what frame 0x21 means.")
	world.now += 75
	h.tick()

	local files = {
		["bots.json"] = world.files["/data/bots.json"],
		["chat.jsonl"] = world.files["/data/bots/bench/chat.jsonl"],
		["activity.jsonl"] = world.files["/data/bots/bench/activity.jsonl"],
	}
	local bots = directory(world)
	-- A bot that asked is idle in the directory's words; that it waits on the owner is its `ask`.
	check.same({ bots.bench.state, bots.porch.state, bots.attic.state }, { "idle", "idle", "working" }, "the crew: one idle, one that asked, one at work")
	check.eq(bots.bench.ask, nil, "the idle one waits on nobody")
	check.eq(bots.porch.ask.id, "b7", "the one that asked has its question in the directory")
	check.truthy(bots.attic.working_since, "the one at work says since when")
	check.eq(bots.bench.folder, "C:/boxes/homes/bench", "each in its box's home folder")

	local folder = `{ROOT}/tests/contract`
	local regenerate = "BOTS_CONTRACT_WRITE=1 lune run bots/tests/run.luau"
	if process.env.BOTS_CONTRACT_WRITE == "1" then
		if not fs.isDir(folder) then
			fs.writeDir(folder)
		end
		for name, text in files do
			fs.writeFile(`{folder}/{name}`, text)
		end
		print(`wrote {folder}/ (bots.json, chat.jsonl, activity.jsonl)`)
	end
	for name, text in files do
		local kept = if fs.isFile(`{folder}/{name}`) then fs.readFile(`{folder}/{name}`) else nil
		check.truthy(kept ~= nil, `{folder}/{name} is there (make it with: {regenerate})`)
		check.truthy(
			kept == text,
			`{folder}/{name} is what the host half writes, byte for byte. When the change is meant, write the files anew with: {regenerate}`
		)
	end
end
