--!strict
-- The pane and what stands behind it, over a stand-in Tern: version 1 definitions upgraded in place, the
-- conversation with a bot, its questions, its routines (made in the pane and by its own tool), memory, setup,
-- the forms, and the page at both widths.
local fs = require("@lune/fs")
local serde = require("@lune/serde")

local check = require("./check")
local stub = require("./stub")
local Def = require("../lib/def")
local test_def = require("./test_def")

local ROOT = "bots"
local QUARTER = 15 * 60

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
		role = `Looks after the {handle} things`,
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
	world.files[`/data/bots/{handle}/bot.json`] = encode(def)
end

local function definition(world: stub.World, handle: string): any
	return decode(world.files[`/data/bots/{handle}/bot.json`])
end

-- A file's entries, one JSON object per line.
local function entries(world: stub.World, handle: string, name: string): { any }
	local out: { any } = {}
	for line in string.gmatch(world.files[`/data/bots/{handle}/{name}`] or "", "[^\n]+") do
		table.insert(out, decode(line))
	end
	return out
end

-- What window `key` gets when it asks for work now; it tells what it sees of the agents, their last words too.
local function poll(h: stub.Host, key: string): { any }
	local agents = {}
	for _, agent in h.world.agents do
		local seen: any = agent
		table.insert(agents, { pane = agent.pane, state = agent.state, session = agent.omp_session_file, last = seen.last, tail = seen.tail, model = seen.model })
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

local function type_text(h: stub.Host, pane: any, text: string)
	for _, char in string.split(text, "") do
		h.blocks.crew.key(pane, key(if char == " " then "space" else char), h.cx)
	end
end

local function view_text(h: stub.Host, pane: any): string
	local view = h.blocks.crew.view(pane, h.cx)
	return stub.text({ view.main, view.dock, view.layer })
end

local function has(text: string, part: string): boolean
	return string.find(text, part, 1, true) ~= nil
end

-- What a bot's tool leaves in `told/`.
local told_seq = 0
local function told(world: stub.World, note: { [string]: any })
	told_seq += 1
	note.v, note.at = 1, note.at or world.now
	world.files[`/data/told/n{told_seq}.json`] = encode(note)
end

---------------------------------------------------------------------------
-- The ten version 1 definitions are upgraded once, in place, and nothing about them changes.
do
	local world = stub.world()
	local old_state: { [string]: any } = { v = 1, paused = false, seq = 4, seen = {}, problems = {}, bots = {} }
	local texts: { [string]: string } = {}
	for _, old in test_def.OLD do
		local handle: string = old.handle
		world.dirs[old.cwd] = true
		texts[handle] = Def.encode(old)
		world.files[`/data/bots/{handle}/bot.json`] = texts[handle]
		-- As the first version kept its timing: by place, without an id.
		local checks, schedules = {}, {}
		for i, was in old.checks :: { any } do
			checks[i] = { command = was.command, next = world.now + 20 * i, at = world.now - 300, quietAt = world.now - 300, output = "" }
		end
		for i, was in old.schedules :: { any } do
			schedules[i] = { spec = was.spec, next = world.now + 50 * i, last = world.now - 900 }
		end
		old_state.bots[handle] = { checks = checks, schedules = schedules, pending = {} }
	end
	world.files["/data/state.json"] = encode(old_state)

	local h = stub.host(ROOT, world)
	h.tick()
	for _, old in test_def.OLD do
		local handle: string = old.handle
		check.eq(world.files[`/data/bots/{handle}/bot.v1.json`], texts[handle], `{handle}: what the file was is kept beside it, byte for byte`)
		check.eq(world.files[`/data/bots/{handle}/bot.json`], Def.encode(Def.upgrade(old)), `{handle}: the file is its version 2 form`)
		local now_is = definition(world, handle)
		check.eq(now_is.version, 2, `{handle} is version 2 on disk`)
		check.eq(now_is.paused, true, `{handle} is still paused`)
		check.eq(now_is.enabled, old.enabled, `{handle} is still {if old.enabled then "on" else "off"}`)
		local kept = h.state().bots[handle]
		for i in old.checks :: { any } do
			check.eq(kept.checks[i].next, world.now + 20 * i, `{handle}: check {i} keeps its next time`)
			check.eq(kept.checks[i].quietAt, world.now - 300, `{handle}: and when it was last quiet`)
			check.eq(kept.checks[i].id, `r{i}`, `{handle}: and is now known by its routine`)
		end
		for i in old.schedules :: { any } do
			check.eq(kept.schedules[i].next, world.now + 50 * i, `{handle}: schedule {i} keeps its next time`)
			check.eq(kept.schedules[i].last, world.now - 900, `{handle}: and its last one`)
		end
	end
	local rows = h.send({ op = "bots" }).bots
	check.eq(#rows, 10, "all ten are listed")
	for _, row in rows do
		check.eq(row.problem, nil, `{row.handle} has no problem after the upgrade`)
		check.truthy(row.state == "paused" or row.state == "off", `{row.handle} reads as paused or off, not as ready`)
	end

	-- Paused they were and paused they stay: a day later nothing ran and nothing was woken.
	for _ = 1, 96 do
		world.now += QUARTER
		h.tick()
		check.eq(#poll(h, "a"), 0, "no wake goes to a paused bot")
	end
	check.eq(#h.procs, 0, "and no check of a paused bot ran")

	-- A reload reads version 2 files: nothing is upgraded twice.
	world.files["/data/bots/pump-one/bot.v1.json"] = "the copy, untouched"
	local before = world.files["/data/bots/pump-one/bot.json"]
	local reloaded = stub.host(ROOT, world)
	reloaded.tick()
	check.eq(world.files["/data/bots/pump-one/bot.v1.json"], "the copy, untouched", "the kept version 1 file is written once")
	check.eq(world.files["/data/bots/pump-one/bot.json"], before, "and the definition is not written again")

	-- The pane shows their routines as sentences.
	local pane = reloaded.blocks.crew.init(reloaded.cx, {}, { selected = "pump-one", tab = "routines" })
	local text = view_text(reloaded, pane)
	check.truthy(has(text, "When `python captures/analyze.py` reports something (looked at every hour)"), "a check of old reads as a sentence")
	check.truthy(has(text, "Acts on what it printed."), "that acts on what it printed")
	pane.selected = "home-duty"
	check.truthy(has(view_text(reloaded, pane), "Every minute: "), "and a schedule of old as one too")
end

-- A version 1 file that does not validate is left as it is, with its problem in its own words.
do
	local world = stub.world()
	world.dirs["/work"] = true
	local broken = encode({ handle = "vague", job = "x", cwd = "/work", checks = { { command = "look", every_minutes = 0 } } })
	world.files["/data/bots/vague/bot.json"] = broken
	local h = stub.host(ROOT, world)
	h.tick()
	check.eq(world.files["/data/bots/vague/bot.json"], broken, "a file that does not validate is not rewritten")
	check.eq(world.files["/data/bots/vague/bot.v1.json"], nil, "and no copy is made")
	check.truthy(has(h.send({ op = "bots" }).bots[1].problem, "checks[1].every_minutes"), "its problem is named as the file has it")
end

---------------------------------------------------------------------------
-- A conversation: the owner writes in the pane, the bot is woken with it and answers there.
do
	local world = stub.world()
	put_bot(world, "scout")
	local h = stub.host(ROOT, world)
	h.tick()
	local crew = h.blocks.crew
	local pane = crew.init(h.cx, {}, nil)
	local empty = view_text(h, pane)
	check.truthy(has(empty, "Write to Scout"), "an empty conversation says whom to write to")
	check.truthy(has(empty, "Where does your job stand right now?"), "and offers things to ask")

	check.eq(crew.key(pane, key("w"), h.cx), true, "w wakes before anything is typed")
	check.eq(entries(world, "scout", "chat.jsonl")[1].text, "Look over your job now and act where something needs it. Tell me what you found.", "and says so in the conversation")
	world.files["/data/bots/scout/chat.jsonl"] = nil
	local fresh = stub.host(ROOT, world)
	fresh.tick()
	h, crew = fresh, fresh.blocks.crew
	pane = crew.init(h.cx, {}, nil)
	h.state() -- the state file is there

	crew.key(pane, key("enter"), h.cx)
	check.eq(pane.focus, "composer", "Enter gives the keys to the message box")
	crew.view(pane, h.cx)
	check.same(h.frames[#h.frames - 1] or h.frames[#h.frames], { "focus", "main.body.detail.composer" }, "and the box is focused")
	type_text(h, pane, "Is main green?")
	crew.key(pane, key("enter", { shift = true }), h.cx)
	type_text(h, pane, "Say why.")
	check.truthy(has(view_text(h, pane), "Is main green?\nSay why."), "what is typed shows in the box, Shift+Enter breaks the line")
	check.eq(crew.key(pane, key("w"), h.cx), true, "a letter is text while the box has the keys")
	crew.key(pane, key("backspace"), h.cx)
	crew.key(pane, key("enter"), h.cx)
	local chat = entries(world, "scout", "chat.jsonl")
	check.eq(chat[#chat].kind, "owner", "Enter sends: the message is in the conversation file")
	check.eq(chat[#chat].text, "Is main green?\nSay why.", "as it was written")
	check.eq(chat[#chat].at, world.now, "with its time")
	check.eq(pane.drafts.scout.text, "", "and the box is empty again")
	check.truthy(has(view_text(h, pane), "Is main green?"), "the pane shows it")

	local jobs = poll(h, "a")
	check.eq(#jobs, 1, "the bot is woken")
	check.truthy(has(jobs[1].text, "[Message from the owner] Is main green?\nSay why."), "with the owner's words")
	local agent_pane = started(world, jobs[1])
	poll(h, "a")
	check.truthy(has(view_text(h, pane), "Scout is working"), "while it works the conversation says so")
	local woken = entries(world, "scout", "activity.jsonl")
	check.eq(woken[#woken].kind, "wake", "the wake is on the record")
	check.truthy(has(woken[#woken].text, "You wrote to it. Its agent was started for it."), "with what started it")

	-- A window that shows its conversation reads its agent's steps for it.
	agent_of(world, agent_pane).tail = { { title = "bash", target = "git log -1" } }
	poll(h, "a")
	poll(h, "a")
	local working = view_text(h, pane)
	check.truthy(has(working, "git log -1"), "the steps of a working agent show under the conversation")
	crew.key(pane, key("escape"), h.cx)
	crew.key(pane, key("s"), h.cx)
	check.eq(h.opened[#h.opened], `tern-bots:stop/{agent_pane}`, "s stops its turn in its pane")

	-- It answers with tell; its turn's last words are then not said twice.
	told(world, { handle = "scout", kind = "tell", text = "Main is green: 14 of 14 checks passed." })
	h.tick()
	chat = entries(world, "scout", "chat.jsonl")
	check.eq(chat[#chat].kind, "bot", "what it tells is in the conversation")
	check.eq(chat[#chat].via, "tell", "as told")
	check.eq(world.files[`/data/told/n{told_seq}.json`], nil, "the note is taken in once")
	agent_of(world, agent_pane).state = "idle"
	agent_of(world, agent_pane).last = "Done, I told the owner."
	world.now += 90
	poll(h, "a")
	chat = entries(world, "scout", "chat.jsonl")
	check.eq(chat[#chat].text, "Main is green: 14 of 14 checks passed.", "the turn's last words are left out when it told something")
	local done = entries(world, "scout", "activity.jsonl")
	check.eq(done[#done].kind, "turn", "the end of the turn is on the record")
	check.eq(done[#done].text, "Its turn ended after 1 min", "with how long it took")
	check.eq(done[#done].detail, "Done, I told the owner.", "and its last words")
	check.eq(has(view_text(h, pane), "Scout is working"), false, "and the pane no longer says it works")

	-- An agent that never calls tell still answers: its last words are taken when its turn ends.
	h.send({ op = "wake", handle = "scout", text = "And develop?" })
	jobs = poll(h, "a")
	check.eq(jobs[1].pane, agent_pane, "the next message goes into the same pane")
	world.files[`/data/taken/{jobs[1].id}.json`] = encode({ v = 1, id = jobs[1].id, result = "asked", pane = agent_pane })
	agent_of(world, agent_pane).state = "working"
	poll(h, "a")
	agent_of(world, agent_pane).state = "idle"
	agent_of(world, agent_pane).last = "  Develop is red: the linker step fails.  "
	world.now += 30
	poll(h, "a")
	chat = entries(world, "scout", "chat.jsonl")
	check.eq(chat[#chat].text, "Develop is red: the linker step fails.", "the last words of a turn without a tell are the answer")
	check.eq(chat[#chat].via, "turn", "marked as taken from the turn")
	check.eq(chat[#chat - 1].text, "And develop?", "after the message Carly or the palette sent for the owner")
	poll(h, "a")
	check.eq(#entries(world, "scout", "chat.jsonl"), #chat, "and they are taken once")

	-- A reload reads the conversation back from its file.
	local reloaded = stub.host(ROOT, world)
	reloaded.tick()
	local again = reloaded.blocks.crew.init(reloaded.cx, {}, nil)
	check.truthy(has(view_text(reloaded, again), "Develop is red: the linker step fails."), "the conversation is kept across a reload")
end

---------------------------------------------------------------------------
-- What an omp bot answers comes from its session file, whole: its pane still draws the answer when the turn
-- ends, and shows its thoughts before it.
do
	local world = stub.world()
	put_bot(world, "scout", { routines = { { id = "r1", when = { command = "./news.sh --box fa-1", every_minutes = 1 } } } })
	put_bot(world, "pump-2", { name = "pump 2" })
	local h = stub.host(ROOT, world)
	h.tick()
	local crew = h.blocks.crew
	local pane = crew.init(h.cx, {}, { selected = "scout" })
	local function message(role: string, stop: string?, content: any): string
		return encode({ type = "message", message = { role = role, stopReason = stop, content = content } }) .. "\n"
	end
	local prompt = message("user", nil, { { type = "text", text = "Look." } })
	local call = message("assistant", "toolUse", { { type = "text", text = "I look." }, { type = "toolCall", name = "bash" } })
	local final = message("assistant", "stop", { { type = "thinking", thinking = "Is it?" }, { type = "text", text = "The board is back.\n\nNothing to do." } })
	local usage = encode({ type = "model_usage", completion = { reply = "no message" } }) .. "\n"

	world.now += 60
	h.tick()
	h.finish(h.procs[1], { quiet = false, failed = false, text = "online" })
	local jobs = poll(h, "a")
	local agent_pane = started(world, jobs[1])
	local agent = agent_of(world, agent_pane)
	agent.omp_session_file = "/sessions/scout.jsonl"
	world.files["/sessions/scout.jsonl"] = prompt .. call
	poll(h, "a")

	-- The turn ended, its answer is not on disk yet: nothing is taken from the pane.
	agent.state, agent.last = "idle", "Thinking…\nIs it?"
	poll(h, "a")
	local chat = entries(world, "scout", "chat.jsonl")
	check.eq(chat[#chat].kind, "wake", "half an answer is not kept")
	world.files["/sessions/scout.jsonl"] = prompt .. call .. final .. usage
	poll(h, "a")
	chat = entries(world, "scout", "chat.jsonl")
	check.eq(chat[#chat].text, "The board is back.\n\nNothing to do.", "the answer is whole, without the thoughts")
	poll(h, "a")
	check.eq(#entries(world, "scout", "chat.jsonl"), #chat, "and taken once")

	-- In the pane: one message that says what brought it, without the check's command line.
	local said = stub.find(crew.view(pane, h.cx), `main.body.detail.chat.e{#chat}`)
	check.truthy(has(said.p.time, "its check found something"), "its head says that a check brought it")
	check.eq(has(view_text(h, pane), "./news.sh"), false, "the command line is not in the conversation")

	-- A file that never gets the answer: after a few polls the pane's words count, but never its thoughts.
	h.send({ op = "wake", handle = "scout", text = "And now?" })
	jobs = poll(h, "a")
	world.files[`/data/taken/{jobs[1].id}.json`] = encode({ v = 1, id = jobs[1].id, result = "asked", pane = agent_pane })
	world.files["/sessions/scout.jsonl"] ..= prompt
	agent.state = "working"
	poll(h, "a")
	agent.state, agent.last = "idle", "It is online.\n·\n7.9s · 2K tok · $0.08 this turn"
	for _ = 1, 4 do
		poll(h, "a")
	end
	chat = entries(world, "scout", "chat.jsonl")
	check.eq(chat[#chat].text, "It is online.", "without the line the pane adds under a turn")

	-- Another bot writes to it: that bot's message, as it wrote it.
	world.files["/data/wake/t1.json"] = encode({
		v = 1,
		id = "t1",
		handle = "scout",
		from = "pump-2",
		text = '[talk] Message from @pump-2; to answer: agent_send to="pump-2".\n@pump-2 (bot) says: Two things:\n1. My board is back.\n2. Yours?',
	})
	h.tick()
	jobs = poll(h, "a")
	world.files[`/data/taken/{jobs[1].id}.json`] = encode({ v = 1, id = jobs[1].id, result = "asked", pane = agent_pane })
	poll(h, "a")
	chat = entries(world, "scout", "chat.jsonl")
	check.same({ chat[#chat].from, chat[#chat].text }, { "pump-2", "Two things:\n1. My board is back.\n2. Yours?" }, "the conversation has its words, not Talk's")
	said = stub.find(crew.view(pane, h.cx), `main.body.detail.chat.e{#chat}`)
	check.eq(said.p.author, "pump 2", "under that bot's name")
end

---------------------------------------------------------------------------
-- A question: it waits under Needs you and in the conversation, and the answer wakes the bot with it.
do
	local world = stub.world()
	put_bot(world, "ledger")
	put_bot(world, "scout")
	local h = stub.host(ROOT, world)
	h.tick()
	local crew = h.blocks.crew
	local pane = crew.init(h.cx, {}, { selected = "scout" })
	check.eq(has(view_text(h, pane), "Needs you"), false, "with nothing waiting there is no Needs you")

	told(world, { handle = "ledger", kind = "ask", id = "7c2e", text = "Move PR 209 to the next release?", choices = { "Move it", "Keep it" } })
	told(world, { handle = "ledger", kind = "ask", id = "BAD ID", text = "ignored" })
	h.tick()
	local text = view_text(h, pane)
	check.truthy(has(text, "Needs you"), "a question shows under Needs you, whichever bot is picked")
	check.truthy(has(text, "Move PR 209 to the next release?"), "with its words")
	check.eq(has(text, "Keep it"), false, "its choices are in its own conversation")
	check.truthy(has(text, "Waiting on you"), "and the bot waits on the owner")
	check.truthy(has(text, "1 waiting on you"), "the head row counts it")
	check.eq(#entries(world, "ledger", "chat.jsonl"), 1, "a note that is no question is dropped")

	-- Answer opens the conversation, where the owner picks a choice.
	crew.event(pane, { ev = "action", id = "main.body.side.needs.n1.top.end", act = "answer", value = "ledger" }, h.cx)
	check.truthy(stub.find(crew.view(pane, h.cx), "main.body.detail.chat.e1.q-ledger-7c2e"), "the question is drawn with its choices")
	check.truthy(has(view_text(h, pane), "Keep it"), "each by its words")
	crew.key(pane, key("escape"), h.cx)
	crew.event(pane, { ev = "change", id = "main.body.detail.chat.e1.q-ledger-7c2e", item = "7c2e", value = "Keep it" }, h.cx)
	local chat = entries(world, "ledger", "chat.jsonl")
	check.eq(chat[2].kind, "answer", "the answer is in the conversation")
	check.eq(chat[2].ask, "7c2e", "for its question")
	check.eq(chat[2].text, "Keep it", "as picked")
	local jobs = poll(h, "a")
	check.eq(jobs[1].handle, "ledger", "the answer wakes the bot")
	check.eq(jobs[1].text, "[Answer from the owner] You asked: Move PR 209 to the next release?\nThe owner answers: Keep it", "with the question and the answer")
	check.eq(has(view_text(h, pane), "Needs you"), false, "an answered question no longer waits")
	crew.event(pane, { ev = "change", id = "main.body.detail.chat.e1.q-ledger-7c2e", item = "7c2e", value = "Move it" }, h.cx)
	pane.selected = "scout"
	check.eq(#entries(world, "ledger", "chat.jsonl"), 2, "a question is answered once")

	-- An open question is answered by writing, or with the key of a choice.
	started(world, jobs[1])
	told(world, { handle = "ledger", kind = "ask", id = "a2", text = "Who signs the release?" })
	told(world, { handle = "ledger", kind = "ask", id = "a3", text = "Tag it now?", choices = { "Yes", "Not yet" } })
	h.tick()
	crew.event(pane, { ev = "action", id = "main.body.side.needs.n1.top.end", act = "answer", value = "ledger" }, h.cx)
	check.eq(pane.selected, "ledger", "Answer picks the bot")
	check.eq(pane.focus, "composer", "and gives the keys to its message box")
	check.truthy(has(view_text(h, pane), "Answer Ledger…"), "which asks for the answer")
	type_text(h, pane, "Mira")
	crew.key(pane, key("enter"), h.cx)
	chat = entries(world, "ledger", "chat.jsonl")
	check.eq(chat[#chat].ask, "a2", "what is written answers the oldest open question")
	crew.key(pane, key("escape"), h.cx)
	check.eq(crew.key(pane, key("2"), h.cx), true, "a number picks a choice of the question that waits")
	chat = entries(world, "ledger", "chat.jsonl")
	check.eq(chat[#chat].text, "Not yet", "the second one")
	check.eq(crew.key(pane, key("2"), h.cx), false, "with no question open a number is no key of the pane")
	local record = entries(world, "ledger", "activity.jsonl")
	check.eq(record[#record].kind, "answer", "questions and answers are on the record")
end

---------------------------------------------------------------------------
-- What needs the owner beside a question: a check that fails, an agent that waits in its pane.
do
	local world = stub.world()
	put_bot(world, "scout", { routines = { { id = "r1", what = "Review it.", when = { command = "./news.sh", every_minutes = 15 } } } })
	local h = stub.host(ROOT, world)
	h.tick()
	local crew = h.blocks.crew
	local pane = crew.init(h.cx, {}, nil)
	world.now += QUARTER
	h.tick()
	check.eq(#h.procs, 1, "its check runs")
	h.finish(h.procs[1], { quiet = false, failed = true, text = "The check command ended with exit code 4.\ngh: not logged in" })
	local text = view_text(h, pane)
	check.truthy(has(text, "Needs you"), "a check that fails needs the owner")
	check.truthy(has(text, "check is failing"), "the card says what it is")
	check.truthy(has(text, "gh: not logged in"), "and what failed")
	local record = entries(world, "scout", "activity.jsonl")
	check.eq(record[#record].kind, "failure", "the failure is on the record")
	local retry = stub.find(crew.view(pane, h.cx), "main.body.side.needs.n1.top.end")
	check.eq(retry.p.actions.click, "retry-check=scout/r1", "its entry under the bots has the button that runs that check")

	-- The bot is told about the failure once; when its turn is over, Retry runs that check now, whatever its
	-- interval says.
	local told_of_it = poll(h, "a")
	check.truthy(has(told_of_it[1].text, "exit code 4"), "the bot is woken with the failure")
	local first_pane = started(world, told_of_it[1])
	poll(h, "a")
	agent_of(world, first_pane).state = "idle"
	poll(h, "a")
	crew.event(pane, { ev = "action", id = "main.body.side.needs.n1.top.end", act = "retry-check", value = "scout/r1" }, h.cx)
	check.eq(#h.procs, 2, "Retry runs the check again")
	h.finish(h.procs[2], { quiet = true, failed = false, text = "" })
	check.eq(has(view_text(h, pane), "Needs you"), false, "a check that passes again needs nobody")

	-- Its agent asks before it acts: the owner is sent to its pane.
	h.send({ op = "wake", handle = "scout", text = "Look." })
	local jobs = poll(h, "a")
	local agent_pane: number = jobs[1].pane
	check.eq(agent_pane, first_pane, "the message goes into its pane")
	world.files[`/data/taken/{jobs[1].id}.json`] = encode({ v = 1, id = jobs[1].id, result = "asked", pane = agent_pane })
	agent_of(world, agent_pane).state = "working"
	poll(h, "a")
	agent_of(world, agent_pane).state = "waiting_input"
	poll(h, "a")
	text = view_text(h, pane)
	check.truthy(has(text, "waits for you in its pane"), "an agent that waits for input needs the owner")
	check.truthy(has(text, "Open its pane"), "who is sent to its pane")
	check.truthy(has(text, "Waiting on you"), "and the bot's state says so")
	crew.event(pane, { ev = "action", id = "main.body.side.needs.n1.top.end", act = "go-to-pane", value = "scout" }, h.cx)
	check.eq(h.opened[#h.opened], `tern-bots:pane/{agent_pane}`, "the entry's button goes there")
	h.cx.cols = 119
	check.truthy(stub.find(crew.view(pane, h.cx), "main.body.needs.n1"), "a narrow pane has it over the bot")
end

---------------------------------------------------------------------------
-- Routines: made in the pane, by the bot's own tool, paused, run now and removed.
do
	local world = stub.world()
	put_bot(world, "atlas", {
		routines = {
			{ id = "r1", what = "Write the brief.", at = "weekdays 09:00", does = "tell" },
			{ id = "r2", what = "Say what is new.", when = { command = "./news.sh", every_minutes = 15 } },
		},
	})
	local h = stub.host(ROOT, world)
	h.tick()
	local crew = h.blocks.crew
	local pane = crew.init(h.cx, {}, { tab = "routines" })
	local text = view_text(h, pane)
	check.truthy(has(text, "Weekdays at 09:00: "), "each routine is listed as a sentence")
	check.truthy(has(text, "When `./news.sh` reports something (looked at every 15 minutes): "), "the one on a check too")
	check.truthy(has(text, "Only tells you what it found"), "the picked one says what it does")

	-- A new routine, through the form's four parts.
	crew.key(pane, key("a"), h.cx)
	check.truthy(has(view_text(h, pane), "New routine for Atlas"), "a opens the form")
	type_text(h, pane, "Tidy the notes.")
	crew.key(pane, key("enter", { ctrl = true }), h.cx)
	check.eq(pane.form, nil, "Ctrl+Enter makes it")
	local def = definition(world, "atlas")
	check.same(def.routines[3], { id = "r3", what = "Tidy the notes.", at = "weekdays 09:00", does = "act" }, "the routine is in the definition")
	local chat = entries(world, "atlas", "chat.jsonl")
	check.eq(chat[#chat].kind, "routine", "and in the conversation")
	check.eq(chat[#chat].text, "Weekdays at 09:00: Tidy the notes.", "as a sentence")
	check.eq(chat[#chat].by, "owner", "made by the owner")
	check.eq(pane.picked.routines, "r3", "the new routine is the picked one")

	-- A form that is wrong says where, and makes nothing.
	crew.key(pane, key("a"), h.cx)
	type_text(h, pane, "x")
	crew.key(pane, key("tab"), h.cx)
	crew.key(pane, key("tab"), h.cx)
	for _ = 1, 20 do
		crew.key(pane, key("backspace"), h.cx)
	end
	type_text(h, pane, "whenever")
	crew.key(pane, key("enter", { ctrl = true }), h.cx)
	check.truthy(pane.form, "a time that is none keeps the form open")
	check.eq(pane.form.error.field, "at", "and marks the time")
	check.eq(#definition(world, "atlas").routines, 3, "nothing was written")
	crew.key(pane, key("escape"), h.cx)
	check.eq(pane.form, nil, "Escape leaves the form")

	-- Space pauses the picked routine; a paused routine lets its times pass.
	pane.picked.routines = "r2"
	crew.key(pane, key("space"), h.cx)
	check.eq(definition(world, "atlas").routines[2].paused, true, "space pauses the picked routine")
	world.now += QUARTER
	h.tick()
	check.eq(#h.procs, 0, "its check does not run while it is paused")
	crew.key(pane, key("r"), h.cx)
	check.eq(#h.procs, 1, "Run now runs it all the same")
	h.finish(h.procs[1], { quiet = false, failed = false, text = "2 new things" })
	local jobs = poll(h, "a")
	check.truthy(has(jobs[1].text, "Your check command found something. Say what is new."), "and its wake carries its instruction")
	local agent_pane = started(world, jobs[1])
	poll(h, "a")
	chat = entries(world, "atlas", "chat.jsonl")
	check.eq(chat[#chat].kind, "wake", "a wake from a routine is marked in the conversation")
	check.eq(chat[#chat].text, "When `./news.sh` reports something (looked at every 15 minutes): Say what is new.", "with the routine's sentence")
	crew.key(pane, key("space"), h.cx)
	check.eq(definition(world, "atlas").routines[2].paused, nil, "space again resumes it")

	-- The bot makes, changes and stops routines with its tool; this half answers each request.
	local function request(id: string, body: { [string]: any }): any
		body.v, body.id, body.handle = 1, id, "atlas"
		world.files[`/data/requests/{id}.json`] = encode(body)
		h.tick()
		check.eq(world.files[`/data/requests/{id}.json`], nil, "a request is taken in once")
		return decode(world.files[`/data/answers/{id}.json`])
	end
	local made = request("q1", { op = "add", routine = { what = "Check the build", when = { command = "gh pr checks 128", every_minutes = 15 }, does = "tell", ["until"] = "the checks are green" } })
	check.eq(made.ok, true, "the tool's routine is made")
	check.eq(made.id, "r4", "with an id of its own")
	check.eq(made.text, "When `gh pr checks 128` reports something (looked at every 15 minutes): Check the build. Only tells you. Until: the checks are green.", "and comes back as its sentence")
	chat = entries(world, "atlas", "chat.jsonl")
	check.eq(chat[#chat].by, "bot", "the conversation says the bot made it")
	check.eq(chat[#chat].op, "added", "as a routine that was added")
	check.truthy(has(view_text(h, pane), "Until: the checks are green."), "and the pane lists it")

	local refused = request("q2", { op = "add", routine = { what = "x", at = "whenever" } })
	check.eq(refused.ok, false, "a routine at no time is refused")
	check.truthy(has(refused.error, "routine.at:"), "with what is wrong")
	check.eq(#definition(world, "atlas").routines, 4, "and nothing is written")
	check.eq(request("q3", { op = "add", routine = { at = "daily 09:00" } }).ok, false, "so is a time with nothing to do")

	local changed = request("q4", { op = "change", routine_id = "r4", routine = { at = "daily 18:00" } })
	check.eq(changed.ok, true, "a change keeps what it does not name")
	check.same(definition(world, "atlas").routines[4], { id = "r4", what = "Check the build", at = "daily 18:00", does = "tell", ["until"] = "the checks are green" }, "and replaces what it names")
	check.eq(request("q5", { op = "pause", routine_id = "r4" }).ok, true, "pause")
	check.eq(definition(world, "atlas").routines[4].paused, true, "pauses it")
	check.eq(request("q6", { op = "stop", routine_id = "r4" }).ok, true, "stop")
	check.eq(#definition(world, "atlas").routines, 3, "removes it")
	check.eq(request("q7", { op = "stop", routine_id = "r9" }).ok, false, "a routine that is not there cannot be stopped")
	world.now += 200
	h.tick()
	check.eq(world.files["/data/answers/q7.json"], nil, "an answer nobody fetched is cleared away")
	local record = entries(world, "atlas", "activity.jsonl")
	check.eq(record[#record].text, "It stopped a routine", "what the bot did to its routines is on the record")

	-- Removing asks first.
	pane.picked.routines = "r3"
	crew.key(pane, key("x"), h.cx)
	check.truthy(has(view_text(h, pane), "Remove this routine?"), "x asks before it removes")
	crew.key(pane, key("escape"), h.cx)
	check.eq(#definition(world, "atlas").routines, 3, "Escape keeps it")
	crew.key(pane, key("x"), h.cx)
	crew.key(pane, key("enter"), h.cx)
	check.eq(#definition(world, "atlas").routines, 2, "Enter removes it")
	check.eq(agent_pane > 0, true, "the bot's agent was started once")
end

---------------------------------------------------------------------------
-- Memory, skills, activity, setup.
do
	local world = stub.world()
	put_bot(world, "atlas")
	world.dirs["/work/other"] = true
	world.files["/data/bots/atlas/lessons.json"] = encode({ v = 1, lessons = { { id = "l1", text = "Never close a card yourself.", at = "2026-01-02T10:00:00Z" } } })
	world.files["/data/bots/atlas/skills/morning-brief.md"] = '---\nname: morning-brief\ndescription: "Write the morning brief."\n---\n\n1. List the cards.\n2. Send it.\n'
	world.files["/data/bots/atlas/skills/morning-brief.json"] = encode({ v = 1, uses = 4, successes = 3 })
	world.files["/home/owner/.omp/agent/mcp.json"] = encode({ mcpServers = { jira = { command = "x", env = { TOKEN = "secret-value" } }, boxes = { command = "y" }, off = { command = "z", enabled = false } } })
	local h = stub.host(ROOT, world)
	h.tick()
	local crew = h.blocks.crew
	local pane = crew.init(h.cx, {}, { tab = "memory" })
	check.truthy(has(view_text(h, pane), "Never close a card yourself."), "Memory lists the lessons")
	crew.key(pane, key("a"), h.cx)
	type_text(h, pane, "Link what you name.")
	crew.key(pane, key("enter", { ctrl = true }), h.cx)
	local lessons = decode(world.files["/data/bots/atlas/lessons.json"]).lessons
	check.eq(#lessons, 2, "a adds a lesson")
	check.eq(lessons[2].text, "Link what you name.", "as written")
	check.truthy(string.match(lessons[2].at, "^%d%d%d%d%-%d%d%-%d%dT"), "with when it was taught")
	check.truthy(has(view_text(h, pane), "Link what you name."), "and Memory shows it, newest first")
	crew.key(pane, key("j"), h.cx)
	crew.key(pane, key("x"), h.cx)
	lessons = decode(world.files["/data/bots/atlas/lessons.json"]).lessons
	check.eq(#lessons, 1, "x removes the picked lesson")
	check.eq(lessons[1].text, "Link what you name.", "the one j moved to")

	crew.key(pane, key("tab"), h.cx)
	check.eq(pane.tab, "skills", "Tab goes to the next view")
	local skills = view_text(h, pane)
	check.truthy(has(skills, "morning-brief"), "Skills lists the recipes")
	check.truthy(has(skills, "3 of 4"), "with how often each worked")
	crew.key(pane, key("enter"), h.cx)
	local recipe = view_text(h, pane)
	check.truthy(has(recipe, "1. List the cards."), "Enter opens the recipe as a document")
	check.eq(has(recipe, "description:"), false, "without its front matter")
	crew.key(pane, key("escape"), h.cx)
	check.eq(pane.recipe, nil, "Escape closes it")

	told(world, { handle = "atlas", kind = "used", name = "morning-brief", worked = true })
	told(world, { handle = "atlas", kind = "lesson", text = "Say only what is new." })
	h.tick()
	crew.key(pane, key("]"), h.cx)
	check.eq(pane.tab, "activity", "] goes to the next view too")
	local record = view_text(h, pane)
	check.truthy(has(record, "It followed the recipe morning-brief"), "Activity lists what it followed")
	check.truthy(has(record, "it worked"), "and whether it worked")
	check.truthy(has(record, "It wrote down a lesson"), "and what it wrote down")
	check.truthy(has(record, "You taught it a lesson"), "and what the owner taught it")

	crew.key(pane, key("tab"), h.cx)
	local setup = view_text(h, pane)
	check.truthy(has(setup, "boxes, jira"), "Setup names the tools its agent has")
	check.eq(has(setup, "secret-value"), false, "and none of their secrets")
	check.eq(has(setup, "off"), true, "(the word off is on the page)")
	check.truthy(has(setup, "/data/bots/atlas"), "and where its files are")
	crew.key(pane, key("enter"), h.cx)
	check.eq(pane.setup.field, "name", "Enter starts with the name")
	type_text(h, pane, " Prime")
	crew.key(pane, key("enter"), h.cx)
	check.eq(definition(world, "atlas").name, "Atlas Prime", "Enter writes the field into the definition")
	check.eq(pane.setup, nil, "and leaves the field")
	crew.event(pane, { ev = "focus", id = "main.body.detail.setup.fields.job.in" }, h.cx)
	check.eq(pane.setup.field, "job", "a click starts with the field clicked")
	for _ = 1, 40 do
		crew.key(pane, key("backspace"), h.cx)
	end
	crew.key(pane, key("enter", { ctrl = true }), h.cx)
	check.truthy(pane.setup and pane.setup.error, "a job cannot be emptied")
	check.truthy(definition(world, "atlas").job ~= "", "nothing was written")
	crew.key(pane, key("escape"), h.cx)
	crew.event(pane, { ev = "focus", id = "main.body.detail.setup.fields.cwd.in" }, h.cx)
	type_text(h, pane, "/nowhere")
	crew.key(pane, key("enter"), h.cx)
	check.truthy(pane.setup and pane.setup.error == "That folder does not exist.", "a folder has to exist")
	for _ = 1, 8 do
		crew.key(pane, key("backspace"), h.cx)
	end
	type_text(h, pane, "/other")
	crew.key(pane, key("tab"), h.cx)
	check.eq(definition(world, "atlas").cwd, "/work/other", "Tab saves the field")
	check.eq(pane.setup.field, "command", "and goes to the next one")
	crew.key(pane, key("escape"), h.cx)
	crew.event(pane, { ev = "select", id = "main.body.detail.setup.fields.hours.pick", item = "office" }, h.cx)
	check.eq(definition(world, "atlas").hours, "office", "its hours are picked")
	crew.event(pane, { ev = "change", id = "main.body.detail.setup.fields.paused.switch", value = true }, h.cx)
	check.eq(definition(world, "atlas").paused, true, "it is paused with a switch")
	crew.event(pane, { ev = "change", id = "main.body.detail.setup.fields.enabled.switch", value = false }, h.cx)
	check.eq(definition(world, "atlas").enabled, false, "and turned off with another")

	-- Deleting asks first, and takes the folder.
	crew.event(pane, { ev = "action", id = "x", act = "delete" }, h.cx)
	check.truthy(has(view_text(h, pane), "Delete Atlas Prime?"), "Delete asks first")
	crew.event(pane, { ev = "action", id = "dock.confirm.end.no", act = "confirm-no" }, h.cx)
	check.truthy(world.files["/data/bots/atlas/bot.json"], "Cancel keeps the bot")
	crew.event(pane, { ev = "action", id = "x", act = "delete" }, h.cx)
	crew.key(pane, key("enter"), h.cx)
	check.eq(world.files["/data/bots/atlas/bot.json"], nil, "Enter deletes its definition")
	check.eq(world.files["/data/bots/atlas/lessons.json"], nil, "and what was in its folder")
	check.truthy(has(view_text(h, pane), "No bots yet"), "with no bot left the pane says what a bot is")
end

---------------------------------------------------------------------------
-- A new bot, from the form.
do
	local world = stub.world()
	world.dirs["/work"] = true
	local h = stub.host(ROOT, world)
	h.tick()
	local crew = h.blocks.crew
	local pane = crew.init(h.cx, {}, nil)
	local none = view_text(h, pane)
	check.truthy(has(none, "No bots yet"), "with no bots the pane says so")
	check.truthy(has(none, "Personal assistant"), "and offers the starting points")

	crew.key(pane, key("n"), h.cx)
	local form = view_text(h, pane)
	check.truthy(has(form, "New bot"), "n opens the form")
	check.truthy(has(form, "You are my personal assistant."), "filled from the first starting point")
	crew.key(pane, key("enter", { ctrl = true }), h.cx)
	check.eq(pane.form, nil, "Ctrl+Enter makes the bot")
	local made = definition(world, "assistant")
	check.eq(made.version, 2, "its definition is version 2")
	check.eq(made.name, "Assistant", "with its name")
	check.eq(made.cwd, "/work", "in the folder the pane is in")
	check.eq(made.routines[1].at, "weekdays 09:00", "and the morning brief as its routine")
	check.eq(made.routines[1].does, "tell", "which only tells")
	check.eq(pane.selected, "assistant", "the new bot is picked")
	check.eq(h.send({ op = "bots" }).bots[1].problem, nil, "and runs")

	-- A watcher needs its command; a second bot of one name gets a handle of its own.
	crew.event(pane, { ev = "action", id = "main.head.end.new", act = "new-bot", value = "watcher" }, h.cx)
	check.truthy(has(view_text(h, pane), "Check command"), "a watcher's form asks for its command")
	crew.key(pane, key("enter", { ctrl = true }), h.cx)
	check.eq(pane.form.error.field, "check", "and does not go without one")
	crew.event(pane, { ev = "select", id = "layer.form.start.pick", item = "assistant" }, h.cx)
	check.eq(pane.form.fields[2].edit.text, "Assistant", "another starting point brings its own name")
	crew.event(pane, { ev = "focus", id = "layer.form.name.in" }, h.cx)
	type_text(h, pane, " two")
	crew.event(pane, { ev = "select", id = "layer.form.start.pick", item = "blank" }, h.cx)
	check.eq(pane.form.fields[2].edit.text, "Assistant two", "but leaves a name the owner wrote")
	check.eq(crew.key(pane, key("enter", { ctrl = true }), h.cx), true, "a blank bot")
	check.eq(pane.form.error.field, "job", "needs a job")
	crew.event(pane, { ev = "action", id = "layer.form.foot.cancel", act = "form-cancel" }, h.cx)
	crew.key(pane, key("n"), h.cx)
	crew.key(pane, key("enter", { ctrl = true }), h.cx)
	check.truthy(world.files["/data/bots/assistant-2/bot.json"], "a second Assistant gets its own handle")

	-- "Bots: new bot" from the palette shows the form in the pane the window names.
	check.eq(h.send({ op = "form", pane = 1 }).ok, true, "the palette's command opens the form")
	check.truthy(pane.form, "in the pane")
	check.truthy(h.send({ op = "form", pane = 99 }).error, "a pane that shows no Bots block says so")
	local opened = crew.init(h.cx, { "new" }, nil)
	check.truthy(opened.form, "a block opened for a new bot starts with the form")
end

---------------------------------------------------------------------------
-- The page at both widths, and its states.
do
	local world = stub.world()
	put_bot(world, "atlas")
	put_bot(world, "tally", { paused = true })
	world.files["/data/bots/relay/bot.json"] = encode({ version = 2, handle = "relay", name = "Relay", job = "Pass mail on.", cwd = "/work", hours = "nights" })
	local h = stub.host(ROOT, world)
	h.tick()
	local crew = h.blocks.crew
	local pane = crew.init(h.cx, {}, nil)
	local wide = crew.view(pane, h.cx)
	check.truthy(stub.find(wide, "main.body.side.roster"), "a wide pane has the roster beside the bot")
	check.eq(stub.find(wide, "main.body.strip"), nil, "and no strip")
	check.truthy(stub.find(wide, "main.body.detail.who"), "the picked bot has its head")
	check.truthy(stub.find(wide, "main.body.detail.composer"), "and the Chat view its message box under the conversation")
	h.cx.cols = 119
	local narrow = crew.view(pane, h.cx)
	check.truthy(stub.find(narrow, "main.body.strip"), "a narrow pane folds the roster to a strip")
	check.eq(stub.find(narrow, "main.body.side"), nil, "and has no side list")
	check.truthy(stub.find(narrow, "main.body.detail.tabs"), "over the same views")
	local text = stub.text({ narrow.main, narrow.dock })
	check.truthy(has(text, "Relay"), "a bot whose definition does not validate is listed by its name")
	check.truthy(has(text, "Needs fixing"), "as one that needs fixing")
	check.truthy(has(text, "Paused"), "a paused bot says so")

	pane.selected = "relay"
	local broken = view_text(h, pane)
	check.truthy(has(broken, '"hours" is "always" or "office".'), "the picked broken bot says what is wrong")
	check.truthy(has(broken, "Relay cannot run yet"), "in place of its conversation")
	pane.tab = "setup"
	check.truthy(has(view_text(h, pane), "Open bot.json"), "and Setup offers its file")
	crew.key(pane, key("e"), h.cx)
	check.eq(h.opened[#h.opened], "/data/bots/relay/bot.json", "e opens the definition")

	crew.key(pane, key("p", { shift = true }), h.cx)
	check.eq(h.state().paused, true, "Shift+P pauses everything")
	check.truthy(has(view_text(h, pane), "Everything is paused"), "and the head row says so")
	crew.event(pane, { ev = "action", id = "main.head.end.pause-all", act = "pause-all" }, h.cx)
	check.eq(h.state().paused, false, "the button resumes")
end

---------------------------------------------------------------------------
-- The fixture the scenarios run over is seeded once, and only looked at.
do
	local world = stub.world()
	world.dirs["/home/owner"] = true
	local function load(dir: string, into: string)
		for _, name in fs.readDir(dir) do
			if fs.isDir(`{dir}/{name}`) then
				load(`{dir}/{name}`, `{into}/{name}`)
			else
				world.files[`{into}/{name}`] = fs.readFile(`{dir}/{name}`)
			end
		end
	end
	load(`{ROOT}/tests/fixture`, "/plugin/tests/fixture")
	world.env.TERN_BOTS_SEED = "tests/fixture"
	world.env.HOME = "/home/owner"
	local h = stub.host(ROOT, world)
	h.tick()
	local rows = h.send({ op = "bots" }).bots
	local by_handle: { [string]: any } = {}
	for _, row in rows do
		by_handle[row.handle] = row
	end
	check.eq(#rows, 6, "the fixture's six bots are copied in")
	check.eq(by_handle.scout.state, "working", "one works")
	check.eq(by_handle.tally.state, "paused", "one is paused")
	check.truthy(by_handle.relay.problem, "one does not validate")
	for _, handle in { "atlas", "beacon", "ledger", "scout", "tally" } do
		check.eq(by_handle[handle].problem, nil, `{handle} validates`)
	end
	check.eq(string.find(world.files["/data/state.json"], "{{", 1, true), nil, "every time in the seed is a time now")
	check.eq(string.find(world.files["/data/bots/atlas/chat.jsonl"], "{{", 1, true), nil, "in the conversations too")
	local pane = h.blocks.crew.init(h.cx, {}, nil)
	local text = view_text(h, pane)
	check.truthy(has(text, "Needs you"), "the pane has something that needs the owner")
	check.truthy(has(text, "Ledger"), "a question of Ledger's")
	check.truthy(has(text, "check is failing"), "and a check that is failing")
	check.truthy(has(text, "ready to merge"), "and a conversation with Atlas")

	-- Looked at only: a message waits, no check runs, nothing is handed to a window.
	h.send({ op = "wake", handle = "atlas", text = "Hello" })
	world.now += 3600
	h.tick()
	check.eq(#poll(h, "a"), 0, "a seeded folder hands no wake to a window")
	check.eq(#h.procs, 0, "and runs no check command")

	-- A second start finds the data there and copies nothing over it.
	world.files["/data/bots/atlas/chat.jsonl"] = "kept\n"
	local reloaded = stub.host(ROOT, world)
	reloaded.tick()
	check.eq(world.files["/data/bots/atlas/chat.jsonl"], "kept\n", "data that is there is not seeded over")
end
