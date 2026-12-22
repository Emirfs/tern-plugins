--!strict
-- The scheduler end to end: host.luau over a stand-in Tern. The test moves the clock, ends the check
-- processes with what check.py would answer, and asks for work as window halves do.
local serde = require("@lune/serde")

local check = require("./check")
local stub = require("./stub")

local ROOT = "bots"
local QUARTER = 15 * 60

local function encode(value: any): string
	return serde.encode("json", value)
end

-- Writes a bot's definition file; `fields` override a bot that is on, always, with nothing to do.
local function put_bot(world: stub.World, handle: string, fields: { [string]: any }?)
	local def: { [string]: any } = {
		handle = handle,
		name = string.upper(string.sub(handle, 1, 1)) .. string.sub(handle, 2),
		job = `Look after the {handle} things.`,
		cwd = "/work",
		enabled = true,
		paused = false,
		hours = "always",
	}
	for key, value in fields or {} do
		def[key] = value
	end
	world.dirs["/work"] = true
	world.files[`/data/bots/{handle}/bot.json`] = encode(def)
end

local function watcher(world: stub.World, handle: string, fields: { [string]: any }?)
	local with_check: { [string]: any } = { checks = { { command = "look --new", every_minutes = 15 } } }
	for key, value in fields or {} do
		with_check[key] = value
	end
	put_bot(world, handle, with_check)
end

-- What window `key` gets when it asks for work now.
local function poll(h: stub.Host, key: string): { any }
	local agents = {}
	for _, agent in h.world.agents do
		table.insert(agents, { pane = agent.pane, state = agent.state, session = agent.omp_session_file })
	end
	return h.send({ op = "poll", window = key, agents = agents }).jobs
end

-- A window's answer for a delivery, as window.luau writes it.
local function took(world: stub.World, job: any, result: string, pane: number?)
	world.files[`/data/taken/{job.id}.json`] = encode({ v = 1, id = job.id, result = result, pane = pane })
end

-- The window found no pane and started the bot's agent.
local function started(world: stub.World, job: any): number
	world.next_pane += 1
	local pane = world.next_pane
	world.panes[pane] = true
	table.insert(world.agents, { pane = pane, state = "working", cwd = "/work" })
	took(world, job, "started", pane)
	return pane
end

local function set_agent(world: stub.World, pane: number, state: string)
	for _, agent in world.agents do
		if agent.pane == pane then
			agent.state = state
		end
	end
end

-- Runs the bot's due check and ends it with `answer`.
local function run_check(h: stub.Host, answer: any)
	local before = #h.procs
	h.world.now += QUARTER
	h.tick()
	check.eq(#h.procs, before + 1, "a check started")
	h.finish(h.procs[#h.procs], answer)
end

-- The agent's turn is over: a window saw it work, then saw it idle.
local function finish_turn(h: stub.Host, pane: number)
	poll(h, "a")
	set_agent(h.world, pane, "idle")
	poll(h, "a")
end

local function view_text(h: stub.Host, pane: any): string
	return stub.text(h.blocks.crew.view(pane, h.cx).main)
end

local function key(name: string): any
	return { name = name, text = name, ctrl = false, alt = false, meta = false, shift = false }
end

-- A quiet check starts nothing and says when it was quiet; output wakes the bot once, with the output.
do
	local world = stub.world()
	watcher(world, "watcher", { checks = { { command = "look --new", quiet = "^nothing new", every_minutes = 15 } } })
	local h = stub.host(ROOT, world)
	h.tick()
	check.eq(#h.procs, 0, "a check waits for its interval")

	world.now += QUARTER
	h.tick()
	check.eq(#h.procs, 1, "the check runs once its interval has passed")
	local proc = h.procs[1]
	local request = serde.decode("json", proc.opts.stdin)
	check.eq(proc.argv[3], "/plugin/check.py", "the command runs through check.py")
	check.eq(request.command, "look --new", "check.py gets the command line")
	check.eq(request.quiet, "^nothing new", "and the pattern for nothing new")
	check.eq(proc.opts.cwd, "/work", "in the bot's folder")
	h.tick()
	check.eq(#h.procs, 1, "never two checks of one bot at once")

	h.finish(proc, { quiet = true, failed = false, text = "Nothing new since 09:40." })
	check.eq(#poll(h, "a"), 0, "a quiet check starts nothing")
	check.eq(h.state().bots.watcher.quietAt, world.now, "quietAt says when it was quiet")

	run_check(h, { quiet = false, failed = false, text = "2 new issues: #41, #42" })
	-- While that wake waits or the agent works on it, the check does not run again.
	world.now += QUARTER
	h.tick()
	check.eq(#h.procs, 2, "no check while the last wake still waits for a window")
	local jobs = poll(h, "a")
	check.eq(#jobs, 1, "output wakes the bot")
	check.eq(jobs[1].handle, "watcher", "the wake names its bot")
	check.truthy(string.find(jobs[1].text, "2 new issues: #41, #42", 1, true), "the wake carries what the command printed")
	check.truthy(string.find(jobs[1].text, "[Periodic check]", 1, true), "and says what woke the bot")
	check.truthy(string.find(jobs[1].text, "Its check (`look --new`) printed:", 1, true), "in the check report's words")
	check.eq(#poll(h, "a"), 0, "the wake goes out once")
	check.eq(#poll(h, "b"), 0, "a second window gets nothing")

	h.tick()
	check.eq(#h.procs, 2, "no check while the last wake is with a window")
	local pane = started(world, jobs[1])
	poll(h, "a")
	world.now += QUARTER
	h.tick()
	check.eq(#h.procs, 2, "no check while the agent still works on the last wake")
	check.eq(h.state().bots.watcher.wake.trigger, "check", "the last wake and why are kept")
	finish_turn(h, pane)
	h.tick()
	check.eq(#h.procs, 3, "the check runs again once the turn is over")
end

-- A failed command is never quiet: the same failure in a row wakes once, a different one wakes again.
do
	local world = stub.world()
	watcher(world, "watcher")
	local h = stub.host(ROOT, world)
	h.tick()
	run_check(h, { quiet = false, failed = true, text = "The check command ended with exit code 2.\nno route to host" })
	local jobs = poll(h, "a")
	check.eq(#jobs, 1, "a failure wakes the bot")
	check.truthy(string.find(jobs[1].text, "ended with exit code 2", 1, true), "with the failure")
	finish_turn(h, started(world, jobs[1]))

	run_check(h, { quiet = false, failed = true, text = "The check command ended with exit code 2.\nno route to host" })
	check.eq(#poll(h, "a"), 0, "the same failure again wakes nobody")
	check.eq(h.state().bots.watcher.quietAt, nil, "and is not called quiet")

	run_check(h, { quiet = false, failed = true, text = "The check command did not end within 120 seconds." })
	jobs = poll(h, "a")
	check.eq(#jobs, 1, "a different failure wakes it again")
	check.truthy(string.find(jobs[1].text, "did not end within 120 seconds", 1, true), "with the new failure")
	finish_turn(h, started(world, jobs[1]))

	-- A check.py that cannot start is a failure too, not silence.
	world.now += QUARTER
	h.tick()
	h.procs[#h.procs].done({ status = 1, stdout = "", stderr = "python: can't open file", timed_out = false })
	jobs = poll(h, "a")
	check.eq(#jobs, 1, "a check that gave no answer wakes the bot")
	check.truthy(string.find(jobs[1].text, "could not run", 1, true), "saying it could not run")
end

-- A check never runs outside office hours, while paused, while off, or while everything is paused.
do
	local world = stub.world()
	world.offset = 3 * 3600
	world.now = stub.at(world, 2026, 1, 10, 12, 0) -- a Saturday
	watcher(world, "clerk", { hours = "office" })
	watcher(world, "sleeper", { paused = true })
	watcher(world, "retired", { enabled = false })
	local h = stub.host(ROOT, world)
	h.tick()
	world.now += QUARTER
	h.tick()
	world.now = stub.at(world, 2026, 1, 12, 8, 59)
	h.tick()
	check.eq(#h.procs, 0, "nothing runs on a weekend, before nine, while paused or while off")
	check.eq(h.state().bots.clerk.checks[1].next, stub.at(world, 2026, 1, 12, 9, 0), "a check due outside hours waits for Monday nine")

	local pane = h.blocks.crew.init(h.cx, {}, nil)
	local text = view_text(h, pane)
	for _, word in { "outside hours", "paused", "off" } do
		check.truthy(string.find(text, word, 1, true), `the block says "{word}"`)
	end

	world.now = stub.at(world, 2026, 1, 12, 9, 0)
	h.tick()
	check.eq(#h.procs, 1, "the office bot's check runs when its hours begin")
	check.eq(serde.decode("json", h.procs[1].opts.stdin).tag, `clerk#1#{world.now}`, "it is the office bot's")
	h.finish(h.procs[1], { quiet = true, failed = false, text = "" })

	check.eq(h.send({ op = "pause_all", value = true }).ok, true, "pause everything")
	world.now += QUARTER
	h.tick()
	check.eq(#h.procs, 1, "nothing runs while everything is paused")
	h.send({ op = "pause_all", value = false })
	h.tick()
	check.eq(#h.procs, 2, "and it goes on when everything is resumed")
end

-- At most two bots work at once on their own initiative; a message does not wait for that.
do
	local world = stub.world()
	for _, handle in { "anna", "bert", "cleo" } do
		watcher(world, handle)
	end
	local h = stub.host(ROOT, world)
	h.tick()
	world.now += QUARTER
	h.tick()
	check.eq(#h.procs, 3, "each bot's check runs")
	for i, proc in h.procs do
		h.finish(proc, { quiet = false, failed = false, text = `news {i}` })
	end
	local first = poll(h, "a")
	check.eq(first[1].handle, "anna", "the first bot is woken")
	started(world, first[1])
	local second = poll(h, "a")
	check.eq(second[1].handle, "bert", "the second bot is woken")
	started(world, second[1])
	check.eq(#poll(h, "a"), 0, "the third bot's own wake waits while two work")
	check.eq(#poll(h, "b"), 0, "in every window")
	local pane = h.blocks.crew.init(h.cx, {}, nil)
	check.truthy(string.find(view_text(h, pane), "waiting its turn", 1, true), "and the block says it waits its turn")

	-- A fourth bot that is off, and a message for it: asking it is using it.
	put_bot(world, "dora", { enabled = false })
	world.files["/data/wake/m1.json"] = encode({ v = 1, id = "m1", handle = "dora", text = "Is the release out?", from = "@anna" })
	h.tick()
	local message = poll(h, "a")
	check.eq(#message, 1, "a message wake does not wait for a free turn")
	check.eq(message[1].handle, "dora", "and reaches a bot that is off")
	check.eq(message[1].text, "[Message from @anna] Is the release out?", "worded as a message from its sender")
	started(world, message[1])
	check.eq(#poll(h, "a"), 0, "the third bot still waits: a message turn takes no place either")

	-- The owner's wake does not wait, and takes what was waiting along.
	check.eq(h.send({ op = "wake", handle = "cleo", text = "Have a look now" }).ok, true, "the owner wakes the third bot")
	local owner = poll(h, "a")
	check.eq(owner[1].handle, "cleo", "it goes at once")
	check.truthy(string.find(owner[1].text, "[Message from the owner] Have a look now", 1, true), "with the owner's words")
	check.truthy(string.find(owner[1].text, "news 3", 1, true), "and its waiting check wake in the same message")
end

-- One window takes a wake; a reload of the host half does not hand it out again.
do
	local world = stub.world()
	watcher(world, "solo")
	local h = stub.host(ROOT, world)
	h.tick()
	run_check(h, { quiet = false, failed = false, text = "one thing" })
	local jobs = poll(h, "a")
	check.eq(#jobs, 1, "window a takes the wake")
	check.eq(#poll(h, "b"), 0, "window b does not")
	-- A second wake for the bot while the first is with a window waits for the first one's answer.
	h.send({ op = "wake", handle = "solo", text = "And this" })
	check.eq(#poll(h, "b"), 0, "a newer wake does not overtake the one a window holds")

	local reloaded = stub.host(ROOT, world)
	check.eq(#poll(reloaded, "b"), 0, "after a reload the wake is still window a's")
	check.eq(#poll(reloaded, "a"), 0, "and is not handed to window a a second time")

	local pane = started(world, jobs[1])
	check.eq(#poll(reloaded, "b"), 0, "delivered: nothing is left to take")
	check.eq(world.files[`/data/taken/{jobs[1].id}.json`], nil, "the window's answer is taken in once")
	check.eq(reloaded.state().bots.solo.pane, pane, "the bot's pane is the one the window started")
	local again = stub.host(ROOT, world)
	world.now += 120
	check.eq(#poll(again, "a"), 0, "a second reload, later: still delivered once")
	set_agent(world, pane, "idle")
	local rest = poll(again, "a")
	check.eq(rest[1].text, "[Message from the owner] And this", "the newer wake follows when the agent is free")
	check.eq(rest[1].pane, pane, "into the same pane")
	took(world, rest[1], "asked", pane)
	poll(again, "a")

	-- The directory other tools read.
	local directory = serde.decode("json", world.files["/data/bots.json"])
	check.same(directory, { v = 1, bots = { { handle = "solo", name = "Solo", enabled = true, paused = false, pane = pane } } }, "bots.json lists the bot with its pane")
end

-- A window that took a wake and never answered (closed, reloaded) loses it: the wake goes out again.
do
	local world = stub.world()
	watcher(world, "solo")
	local h = stub.host(ROOT, world)
	h.tick()
	run_check(h, { quiet = false, failed = false, text = "one thing" })
	local jobs = poll(h, "a")
	check.eq(jobs[1].deadline, world.now + 15, "the window is told how long it may still deliver")
	world.now += 29
	check.eq(#poll(h, "b"), 0, "the wake is window a's while its time runs")
	world.now += 2
	local again = poll(h, "b")
	check.eq(#again, 1, "then another window takes it")
	check.truthy(string.find(again[1].text, "one thing", 1, true), "the same wake")
	-- Window a's late answer for the old delivery changes nothing.
	took(world, jobs[1], "started", 777)
	h.tick()
	check.eq(h.state().bots.solo.pane, nil, "a late answer for a delivery that was taken back is ignored")

	-- `busy`: the agent could not take it; it waits, and a newer check result replaces it.
	took(world, again[1], "busy")
	check.eq(#poll(h, "b"), 0, "a wake the agent could not take waits a moment")
	world.now += 11
	local third = poll(h, "b")
	check.eq(#third, 1, "then it is tried again")
	took(world, third[1], "failed")
	check.eq(#poll(h, "b"), 0, "a wake that could not be delivered is held")
	local pane = h.blocks.crew.init(h.cx, {}, nil)
	check.truthy(string.find(view_text(h, pane), "needs you", 1, true), "and the bot needs the owner")
	h.send({ op = "wake", handle = "solo", text = "Try again" })
	check.eq(#poll(h, "b"), 1, "the owner's wake lets it go again")
end

-- A dead pane leads to a start: with omp's resume flag while the session file exists, and with the brief.
do
	local world = stub.world()
	put_bot(world, "keeper", { instructions = "Answer in one line.", model = "opus" })
	local h = stub.host(ROOT, world)
	h.send({ op = "wake", handle = "keeper", text = "First job" })
	local job = poll(h, "a")[1]
	check.eq(job.pane, nil, "a bot that never ran has no pane")
	check.eq(job.start.command, "omp --model opus --append-system-prompt /data/bots/keeper/BRIEF.md", "a new conversation starts from the brief")
	check.eq(job.start.cwd, "/work", "in the bot's folder")
	check.eq(job.start.prompt, "[Message from the owner] First job", "with the wake as its first prompt")
	local brief = world.files["/data/bots/keeper/BRIEF.md"]
	for _, part in { "You are Keeper (@keeper)", "Look after the keeper things.", "Answer in one line.", "call lesson" } do
		check.truthy(string.find(brief, part, 1, true), `the brief says "{part}"`)
	end

	-- Its agent runs and reports its session file.
	local pane = started(world, job)
	world.agents[1].omp_session_file = "/sessions/keeper.jsonl"
	world.files["/sessions/keeper.jsonl"] = "{}"
	finish_turn(h, pane)

	-- Alive: the next wake names the pane, so the window asks into it.
	h.send({ op = "wake", handle = "keeper", text = "Second job" })
	job = poll(h, "a")[1]
	check.eq(job.pane, pane, "a live pane takes the next wake")
	took(world, job, "asked", pane)
	set_agent(world, pane, "working")
	finish_turn(h, pane)

	-- The pane is closed: the next wake resumes the conversation.
	world.panes[pane] = nil
	world.agents = {}
	h.send({ op = "wake", handle = "keeper", text = "Third job" })
	job = poll(h, "a")[1]
	check.eq(job.pane, nil, "a closed pane is no pane")
	check.eq(
		job.start.command,
		"omp --model opus --resume /sessions/keeper.jsonl --append-system-prompt /data/bots/keeper/BRIEF.md",
		"the agent starts again in its last session"
	)
	pane = started(world, job)
	finish_turn(h, pane)

	-- The session file is gone: a new conversation.
	world.files["/sessions/keeper.jsonl"] = nil
	world.panes[pane] = nil
	world.agents = {}
	h.send({ op = "wake", handle = "keeper", text = "Fourth job" })
	job = poll(h, "a")[1]
	check.eq(string.find(job.start.command, "--resume", 1, true), nil, "no session file, no resume")

	-- Another agent than omp reads its brief at the head of its first prompt.
	put_bot(world, "other", { command = "claude" })
	h.tick()
	h.send({ op = "wake", handle = "other", text = "Say hello" })
	for _, taken in poll(h, "a") do
		job = taken
	end
	check.eq(job.start.command, "claude", "its command is used as it is")
	check.truthy(string.find(job.start.prompt, "^You are Other %(@other%)"), "its first prompt starts with the brief")
	check.truthy(string.find(job.start.prompt, "[Message from the owner] Say hello", 1, true), "and ends with the wake")
end

-- A wake file is taken once; one that is no wake is reported and removed, not read again and again.
do
	local world = stub.world()
	put_bot(world, "porter")
	local h = stub.host(ROOT, world)
	local wake = encode({ v = 1, id = "w-1", handle = "porter", text = "The build is red" })
	world.files["/data/wake/w-1.json"] = wake
	h.tick()
	check.eq(world.files["/data/wake/w-1.json"], nil, "a wake file is deleted once taken")
	-- The writer tries again with the same id (it did not see the first one go).
	world.files["/data/wake/w-1-again.json"] = wake
	h.tick()
	check.eq(world.files["/data/wake/w-1-again.json"], nil, "the second file goes too")
	local jobs = poll(h, "a")
	check.eq(jobs[1].text, "[Message] The build is red", "the same id is one wake, not two")

	-- A file caught half written is not deleted at first sight: its writer may still be at it.
	world.files["/data/wake/slow.json"] = '{"v": 1, "id": "w-3", "handle": "porter", "te'
	world.files["/data/wake/broken.json"] = '{"v": 1, "id": '
	world.files["/data/wake/stranger.json"] = encode({ v = 1, id = "w-2", handle = "nobody", text = "Hello" })
	world.files["/data/wake/.half.json.tmp"] = "{"
	h.tick()
	check.eq(world.files["/data/wake/stranger.json"], nil, "a wake for a bot that does not exist is removed")
	check.truthy(world.files["/data/wake/slow.json"], "a file that does not read yet is left for now")
	check.truthy(world.files["/data/wake/broken.json"], "whichever it turns out to be")
	check.eq(#h.state().problems, 1, "and is not reported yet")
	world.now += 2
	world.files["/data/wake/slow.json"] = encode({ v = 1, id = "w-3", handle = "porter", text = "Written slowly" })
	h.tick()
	check.eq(world.files["/data/wake/slow.json"], nil, "once its writer is done it is taken")
	check.eq(h.state().bots.porter.pending[1].text, "[Message] Written slowly", "as the wake it is")
	check.truthy(world.files["/data/wake/broken.json"], "the other one still has time")
	world.now += 2
	h.tick()
	check.eq(world.files["/data/wake/broken.json"], nil, "a file that still is no JSON after four seconds is removed")
	check.eq(world.files["/data/wake/.half.json.tmp"], "{", "a file under a temporary name is left alone")
	local problems = h.state().problems
	check.eq(#problems, 2, "both are reported")
	h.tick()
	h.tick()
	check.eq(#h.state().problems, 2, "once")
	local text = view_text(h, h.blocks.crew.init(h.cx, {}, nil))
	check.truthy(string.find(text, "Wake file broken.json is not a JSON object", 1, true), "the block shows the broken file")
	check.truthy(string.find(text, "Wake file stranger.json names no bot (nobody)", 1, true), "and the one for nobody")
end

-- A bot's pane lives in one window: only the window that lists it is handed the bot's wakes.
do
	local world = stub.world()
	put_bot(world, "keeper")
	local h = stub.host(ROOT, world)
	local function row(): any
		return h.send({ op = "bots" }).bots[1]
	end
	-- Window b shows the agents; window a shows none of them.
	local function poll_blind(): { any }
		return h.send({ op = "poll", window = "a", agents = {} }).jobs
	end
	h.send({ op = "wake", handle = "keeper", text = "First job" })
	local pane = started(world, poll(h, "b")[1])
	finish_turn(h, pane) -- (window a's polls here list the pane too: the last window to list it has it)
	poll(h, "b")

	h.send({ op = "wake", handle = "keeper", text = "Second job" })
	check.eq(#poll_blind(), 0, "a window that does not list the bot's pane is not handed its wake")
	world.now += 60
	check.eq(#poll_blind(), 0, "however often it asks")
	local job = poll(h, "b")[1]
	check.eq(job.pane, pane, "the window that lists the pane is")
	took(world, job, "asked", pane)
	set_agent(world, pane, "working")
	poll(h, "b")
	set_agent(world, pane, "idle")
	poll(h, "b")

	-- Window b is closed; the pane lives on in the host. Nothing can be delivered, and the owner is told.
	h.send({ op = "wake", handle = "keeper", text = "Third job" })
	world.now += 100
	check.eq(#poll_blind(), 0, "with the pane's window closed the wake waits")
	check.eq(row().state, "waiting its turn", "for a while it just waits")
	world.now += 30
	check.eq(#poll_blind(), 0, "and it is not started beside the live pane")
	check.eq(row().state, "needs you", "then the bot needs the owner")
	check.eq(row().problem, "Its pane is in a Tern window that is not open.", "and says why")
	check.eq(#world.started, 0, "no window started anything")
	world.now += 600
	check.eq(#poll_blind(), 0, "it stays held")

	-- A reload does not accuse a bot whose window has not asked yet.
	local reloaded = stub.host(ROOT, world)
	check.eq(reloaded.send({ op = "bots" }).bots[1].state, "waiting for a window", "after a reload the pane gets its time again")
	job = poll(reloaded, "b")[1]
	check.eq(job.text, "[Message from the owner] Third job", "the window that lists the pane again gets the wake")
	check.eq(job.pane, pane, "for the same pane")

	-- The pane is closed: now any window may start the bot anew.
	took(world, job, "busy")
	world.panes[pane] = nil
	world.agents = {}
	world.now += 11
	check.eq(poll_blind()[1].pane, nil, "a bot without a pane is any window's to start")
end

-- An agent that exits right after it started did not get its wake: the wake waits, and the owner is told.
do
	local world = stub.world()
	watcher(world, "fragile")
	local h = stub.host(ROOT, world)
	h.tick()
	run_check(h, { quiet = false, failed = false, text = "something new" })
	local pane = started(world, poll(h, "a")[1])
	-- omp could not start (a bad flag, no login): its pane is gone before any window saw it work.
	world.panes[pane] = nil
	world.agents = {}
	check.eq(#poll(h, "a"), 0, "a pane that is not there yet a moment after the start is given time")
	world.now += 11
	check.eq(#poll(h, "a"), 0, "an agent that exited right after it started is not started again")
	world.now += 60
	check.eq(#poll(h, "a"), 0, "and again")
	local row = h.send({ op = "bots" }).bots[1]
	check.eq(row.state, "needs you", "the bot needs the owner")
	check.eq(row.problem, "Its agent exited right after it started.", "and says what happened")
	check.eq(row.waiting, 1, "its wake is kept")
	world.now += 15 * 60
	h.tick()
	check.eq(#h.procs, 1, "and no check runs while that wake waits")

	h.send({ op = "wake", handle = "fragile", text = "Try once more" })
	local job = poll(h, "a")[1]
	check.truthy(string.find(job.text, "something new", 1, true), "the owner's wake lets the kept wake go")
	check.truthy(string.find(job.text, "Try once more", 1, true), "with his own")

	-- The agent shows as exited in its pane before it ever worked: the same.
	pane = started(world, job)
	set_agent(world, pane, "exited")
	poll(h, "a")
	check.eq(h.send({ op = "bots" }).bots[1].problem, "Its agent exited right after it started.", "an agent seen exited counts too")
	check.eq(h.send({ op = "bots" }).bots[1].waiting, 2, "both wakes are kept")

	-- An agent that was seen working and exits later has had its wake.
	h.send({ op = "wake", handle = "fragile", text = "Third time" })
	world.panes[pane] = nil
	world.agents = {}
	job = poll(h, "a")[1]
	pane = started(world, job)
	poll(h, "a")
	world.panes[pane] = nil
	world.agents = {}
	world.now += 11
	check.eq(#poll(h, "a"), 0, "an agent that worked and then went away is not handed its wake again")
	check.eq(h.send({ op = "bots" }).bots[1].waiting, 0, "nothing waits")
	check.eq(h.send({ op = "bots" }).bots[1].problem, nil, "and nothing is wrong")
end

-- A definition that does not validate is shown with its problem and never runs.
do
	local world = stub.world()
	watcher(world, "sound")
	watcher(world, "vague", { checks = { { command = "look", every_minutes = "often" } } })
	watcher(world, "lost", { cwd = "/nowhere" })
	watcher(world, "timeless", { schedules = { { spec = "whenever" } } })
	world.files["/data/bots/torn/bot.json"] = '{"handle": "torn", '
	world.files["/data/bots/misfiled/bot.json"] = encode({ handle = "elsewhere", job = "x", cwd = "/work" })
	local h = stub.host(ROOT, world)
	h.tick()
	world.now += QUARTER
	h.tick()
	check.eq(#h.procs, 1, "only the valid bot's check runs")
	check.eq(serde.decode("json", h.procs[1].opts.stdin).tag, `sound#1#{world.now}`, "the valid one")

	local text = view_text(h, h.blocks.crew.init(h.cx, {}, { selected = "vague" }))
	check.truthy(string.find(text, "checks[1].every_minutes must be a whole number of minutes", 1, true), "the block shows what is wrong")
	check.truthy(string.find(text, "needs you", 1, true), "and that the bot needs its owner")
	local listed = h.send({ op = "bots" }).bots
	local by_handle = {}
	for _, row in listed do
		by_handle[row.handle] = row
	end
	check.truthy(string.find(by_handle.lost.problem, "Its folder /nowhere does not exist", 1, true), "a folder that is not there is a problem")
	check.truthy(string.find(by_handle.timeless.problem, "schedules[1].spec", 1, true), "so is a schedule that is none")
	check.truthy(string.find(by_handle.torn.problem, "not valid JSON", 1, true), "and a file that is no JSON")
	check.truthy(string.find(by_handle.misfiled.problem, "they must match", 1, true), "and a handle that is not its folder's name")
	check.eq(by_handle.sound.state, "checking", "the valid bot is checking")
	local directory = serde.decode("json", world.files["/data/bots.json"])
	check.eq(#directory.bots, 1, "bots.json lists only the bot that runs")

	-- A wake for a bot with a broken definition waits until the definition is fixed.
	h.finish(h.procs[1], { quiet = true, failed = false, text = "" })
	h.send({ op = "wake", handle = "vague", text = "Are you there?" })
	check.eq(#poll(h, "a"), 0, "a broken bot is not woken")
	watcher(world, "vague")
	h.tick()
	local waited = poll(h, "a")[1]
	check.eq(waited.handle, "vague", "fixed, it gets the wake that waited")
	started(world, waited)

	-- A "nothing new" pattern that check.py refuses stops the bot too, without running the command again.
	run_check(h, { quiet = false, failed = true, problem = 'The check\'s "nothing new" pattern is not a regular expression: unterminated' })
	check.eq(#poll(h, "a"), 0, "a refused pattern wakes nobody")
	local before = #h.procs
	world.now += QUARTER
	h.tick()
	check.eq(#h.procs, before, "and its check does not run again")
	for _, row in h.send({ op = "bots" }).bots do
		if row.handle == "sound" then
			check.truthy(string.find(row.problem, "checks[1].quiet", 1, true), "the bot shows the pattern's problem")
		end
	end
end

-- Lessons and recipes in the bot's folder are in its next brief.
do
	local world = stub.world()
	put_bot(world, "pupil")
	local lessons = {}
	for i = 1, 27 do
		lessons[i] = { id = `l{i}`, text = `Lesson number {i}.`, at = "2026-01-05T09:00:00Z" }
	end
	world.files["/data/bots/pupil/lessons.json"] = encode({ v = 1, lessons = lessons })
	world.files["/data/bots/pupil/skills/restart-offline-box.md"] =
		'---\nname: restart-offline-box\ndescription: "When a box stays offline after a power cut."\n---\n\n1. Ask it.\n'
	world.files["/data/bots/pupil/skills/restart-offline-box.json"] = encode({ v = 1, uses = 3, successes = 2 })
	local h = stub.host(ROOT, world)
	h.send({ op = "wake", handle = "pupil", text = "Go" })
	poll(h, "a")
	local brief = world.files["/data/bots/pupil/BRIEF.md"]
	check.truthy(string.find(brief, "- Lesson number 27.", 1, true), "the newest lesson is in the brief")
	check.truthy(string.find(brief, "- Lesson number 3.", 1, true), "the newest 25 are")
	check.eq(string.find(brief, "- Lesson number 2.", 1, true), nil, "older ones are not")
	check.truthy(string.find(brief, "2 older lessons", 1, true), "but the brief says they exist")
	check.truthy(
		string.find(brief, "- restart-offline-box: When a box stays offline after a power cut. (used 3 times, worked 2)", 1, true),
		"a recipe is listed with its counts"
	)

	-- The block lists them, and removes a lesson.
	local pane = h.blocks.crew.init(h.cx, {}, nil)
	check.truthy(string.find(view_text(h, pane), "Lesson number 27.", 1, true), "the block shows the lessons")
	h.blocks.crew.event(pane, { ev = "action", act = "forget", value = "l27" }, h.cx)
	check.eq(string.find(view_text(h, pane), "Lesson number 27.", 1, true), nil, "a removed lesson is gone from the block")
	check.eq(#serde.decode("json", world.files["/data/bots/pupil/lessons.json"]).lessons, 26, "and from the file")
end

-- Schedules fire at their times; a time that passed while nothing ran fires once.
do
	local world = stub.world()
	world.offset = 3 * 3600
	world.now = stub.at(world, 2026, 1, 9, 10, 0) -- a Friday
	put_bot(world, "planner", {
		schedules = { { spec = "weekdays 09:00", prompt = "Write the morning report." }, { spec = "every 15 minutes" } },
	})
	local h = stub.host(ROOT, world)
	h.tick()
	check.eq(h.state().bots.planner.schedules[1].next, stub.at(world, 2026, 1, 12, 9, 0), "the weekday schedule waits for Monday")
	world.now += QUARTER
	h.tick()
	local jobs = poll(h, "a")
	check.eq(
		jobs[1].text,
		'[Routine] Your schedule "every 15 minutes" fired. Look over your job and act where something needs it; say only what is new.',
		"a schedule without a prompt says that it fired"
	)
	finish_turn(h, started(world, jobs[1]))

	-- Tern was closed over the weekend: on Monday at ten each schedule fires once.
	world.now = stub.at(world, 2026, 1, 12, 10, 0)
	h = stub.host(ROOT, world)
	h.tick()
	local state = h.state().bots.planner
	check.eq(#state.pending, 2, "each schedule fired once, however many times it was missed")
	check.eq(state.pending[1].text, "[Routine] Write the morning report.", "the missed morning report among them")
	check.eq(state.schedules[1].next, stub.at(world, 2026, 1, 13, 9, 0), "the next one is counted from now")
	check.eq(state.schedules[2].next, world.now + QUARTER, "for the interval too")
end

-- A check that outlives a reload still counts: its answer comes as `process_exit`.
do
	local world = stub.world()
	watcher(world, "watcher")
	local h = stub.host(ROOT, world)
	h.tick()
	world.now += QUARTER
	h.tick()
	local tag = serde.decode("json", h.procs[1].opts.stdin).tag
	local reloaded = stub.host(ROOT, world)
	reloaded.tick()
	check.eq(#reloaded.procs, 0, "the reloaded half does not start the running check again")
	local answer = encode({ tag = tag, quiet = false, failed = false, text = "found after the reload" })
	reloaded.hooks.process_exit({ pid = 1, status = 0, stdout = answer .. "\n", stderr = "", timed_out = false })
	local jobs = poll(reloaded, "a")
	check.truthy(string.find(jobs[1].text, "found after the reload", 1, true), "its output wakes the bot")
	reloaded.hooks.process_exit({ pid = 1, status = 0, stdout = answer .. "\n", stderr = "", timed_out = false })
	started(world, jobs[1])
	check.eq(#poll(reloaded, "a"), 0, "the same answer twice is one wake")
end

-- The block: keys and the row menu act on the selected bot.
do
	local world = stub.world()
	world.offset = 3 * 3600
	world.now = stub.at(world, 2026, 1, 10, 12, 0) -- a Saturday
	watcher(world, "clerk", { hours = "office", note = "kept by the owner" })
	put_bot(world, "second")
	local h = stub.host(ROOT, world)
	h.tick()
	local crew = h.blocks.crew
	local pane = crew.init(h.cx, {}, nil)

	crew.key(pane, key("p"), h.cx)
	local written = world.files["/data/bots/clerk/bot.json"]
	local def = serde.decode("json", written)
	check.eq(def.paused, true, "p pauses the selected bot in its definition file")
	check.eq(def.note, "kept by the owner", "what the owner added to the file stays")
	check.truthy(string.find(written, '^{\n\t"handle": "clerk",\n\t"name": "Clerk",'), "the file keeps its readable order")
	check.truthy(string.find(view_text(h, pane), "paused", 1, true), "the block shows it paused")
	crew.event(pane, { ev = "action", act = "resume", item = "clerk" }, h.cx)
	check.eq(serde.decode("json", world.files["/data/bots/clerk/bot.json"]).paused, false, "the row menu resumes it")
	crew.key(pane, key("o"), h.cx)
	check.eq(serde.decode("json", world.files["/data/bots/clerk/bot.json"]).enabled, false, "o turns it off")

	-- "Run its checks now" starts whatever the hours and switches say.
	crew.key(pane, key("c"), h.cx)
	check.eq(#h.procs, 1, "c runs the checks of a bot that is off, on a Saturday")
	h.finish(h.procs[1], { quiet = false, failed = false, text = "seen on request" })
	check.truthy(string.find(poll(h, "a")[1].text, "seen on request", 1, true), "and what it finds wakes the bot")

	crew.key(pane, key("w"), h.cx)
	crew.key(pane, key("e"), h.cx)
	crew.key(pane, key("f"), h.cx)
	check.same(h.opened, { "tern-bots:wake/clerk", "/data/bots/clerk/bot.json", "/work" }, "w, e and f open the wake prompt, the definition and the folder")
	crew.key(pane, key("g"), h.cx)
	check.truthy(string.find(h.toasts[1], "has no pane yet", 1, true), "g says so when the bot has no pane")
	crew.key(pane, key("j"), h.cx)
	check.eq(pane.selected, "second", "j moves to the next bot")
	check.eq(crew.key(pane, key("z"), h.cx), false, "a key the block does not use changes nothing")
end

-- "Bots: new bot" writes a definition that validates, and refuses a handle that is taken.
do
	local world = stub.world()
	world.dirs["/work/site"] = true
	local h = stub.host(ROOT, world)
	local answer = h.send({ op = "new", handle = "site-watch", name = "Site watch", cwd = "/work/site" })
	check.eq(answer.path, "/data/bots/site-watch/bot.json", "the new definition's path comes back")
	local row = h.send({ op = "bots" }).bots[1]
	check.eq(row.state, "off", "a new bot is off until its owner has given it a job")
	check.eq(row.problem, nil, "and its definition is valid")
	check.truthy(h.send({ op = "new", handle = "site-watch", name = "Again", cwd = "/work/site" }).error, "a taken handle is refused")
	check.truthy(h.send({ op = "new", handle = "Site Watch", name = "x", cwd = "/work/site" }).error, "so is a handle that is none")
end
