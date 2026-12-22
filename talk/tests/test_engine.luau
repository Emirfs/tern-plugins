--!strict
-- The engine alone: handles, the queue a window empties, the loop guard, bots. Time is a number the test moves.
local serde = require("@lune/serde")

local check = require("./check")
local Guard = require("../lib/guard")
local Handles = require("../lib/handles")
local Store = require("../lib/store")
local Talk = require("../lib/talk")

local T0 = 1_800_000_000_000
local refs = 0

local function encode(value: any): string
	return serde.encode("json", value)
end
local function decode(text: string): any
	return serde.decode("json", text)
end

local function agent(pane: number, title: string, state: string?): any
	return { pane = pane, title = title, cwd = "C:/work/app", model = "sonnet", state = state or "idle", omp = true }
end

local function new(rows: any?, directory: any?, state: any?): (Talk.Engine, { Talk.Wake })
	local wakes: { Talk.Wake } = {}
	local engine = Talk.new({
		rows = rows,
		directory = directory,
		state = state,
		now = T0,
		wake = function(wake)
			table.insert(wakes, wake)
			return nil
		end,
	})
	return engine, wakes
end

-- What an agent's server leaves in the outbox; the id it waits for.
local function send(engine: Talk.Engine, from_pane: number, to: string, text: string, now: number): string
	refs += 1
	local ref = `{now}-r{refs}`
	engine:intake({ id = ref, at = now, from_pane = string.format("%.0f", from_pane), to = to, text = text }, now)
	return ref
end

-- The answer waiting for `ref`, taken out of the engine's outcomes.
local function answer(engine: Talk.Engine, ref: string): Talk.Outcome?
	for i, outcome in engine.outcomes do
		if outcome.ref == ref then
			table.remove(engine.outcomes, i)
			return outcome
		end
	end
	return nil
end

-- What a window reports of a delivery it took: Tern's status, and what it saw in the transcripts.
local function result(delivery: Talk.Delivery, status: string?, seen: any?): any
	return { id = delivery.id, attempt = delivery.attempt, status = status or "accepted", seen = seen }
end

-- A window takes what is due and says Tern accepted each.
local function carry(engine: Talk.Engine, window: string, now: number, status: string?, seen: any?): { Talk.Delivery }
	local deliveries = engine:take(window, now)
	local results = {}
	for _, delivery in deliveries do
		table.insert(results, result(delivery, status, seen))
	end
	engine:settle(window, results, now)
	return deliveries
end

-- The same host half after a reload: what it wrote, read back.
local function reload(engine: Talk.Engine, now: number): Talk.Engine
	return (new(Store.load(engine.store:dump(encode), nil, decode), decode(encode(engine:directory(now))), decode(encode(engine:state()))))
end

local function handle_of(engine: Talk.Engine, pane: number): string?
	for _, one in engine:live() do
		if one.pane == pane then
			return one.handle
		end
	end
	return nil
end

-- A handle is a slug of the title without profile prefix and glyphs
do
	check.eq(Handles.slug("Fix the login"), "fix-the-login", "words become dashes")
	check.eq(Handles.base("[work] ✳ Şifre sıfırlama — İlk", nil), "sifre-sifirlama-ilk", "prefix, glyphs and marks go")
	check.eq(Handles.base("[work] [beta]  ", "omp"), "omp", "a title of prefixes only falls back to the program")
	check.eq(Handles.base("", nil), "agent", "nothing to go by")
	check.eq(#Handles.slug(string.rep("abcdef ", 10)) <= 24, true, "at most 24 characters")
	check.eq(Handles.free("owner", {}), "owner-agent", "a reserved handle is never given")
	check.eq(Handles.free("docs", { docs = true, ["docs-2"] = true }), "docs-3", "the first free number")
end

-- Two agents with one title get different handles that stay, whatever the windows report later
do
	local engine = new()
	engine:report("", { agent(12, "[work] Fix the login"), agent(11, "[home] Fix the login") }, T0)
	check.eq(handle_of(engine, 11), "fix-the-login", "the older pane keeps the plain handle")
	check.eq(handle_of(engine, 12), "fix-the-login-2", "the second gets -2")
	engine:report("", { agent(12, "Something else entirely", "working"), agent(11, "[home] Fix the login") }, T0 + 1000)
	check.eq(handle_of(engine, 12), "fix-the-login-2", "a new title does not change a pane's handle")
	engine:report("2", { agent(12, "Something else entirely"), agent(11, "x"), agent(13, "all") }, T0 + 2000)
	check.eq(handle_of(engine, 11), "fix-the-login", "a second window's report changes nothing either")
	check.eq(handle_of(engine, 13), "all-agent", "a reserved word is not a handle")
end

-- A closed pane's handle is not given to another agent while messages wait for it
do
	local engine = new()
	engine:report("", { agent(1, "Docs"), agent(2, "Tests") }, T0)
	local ref = send(engine, 2, "docs", "Is the guide current?", T0)
	-- Pane 1 closes before any window took the message; a new pane has the same title.
	engine:report("", { agent(2, "Tests"), agent(3, "Docs") }, T0 + 1000)
	check.eq(handle_of(engine, 3), "docs-2", "the waiting message keeps `docs` taken")
	check.eq(#engine:take("", T0 + 1000), 0, "nothing is delivered to the namesake")
	engine:tick(T0 + 1000 + Talk.GONE_GRACE_MS + 1000)
	local outcome = answer(engine, ref)
	check.truthy(outcome and not outcome.ok and string.find(outcome.text, "exited", 1, true), "the sender hears the pane is gone")
	check.eq(#engine:take("", T0 + 20000), 0, "and the message never goes to the namesake later")
	-- Nothing waits for it any more: the handle is free again.
	engine:tick(T0 + 30000)
	engine:report("", { agent(2, "Tests"), agent(3, "Docs"), agent(4, "Docs") }, T0 + 31000)
	check.eq(handle_of(engine, 4), "docs", "a later pane may have the freed handle")
	check.eq(handle_of(engine, 3), "docs-2", "while the namesake keeps its own")
end

-- A held message waits for the owner however long: its receiver's handle stays taken long after the pane closed
do
	local engine = new()
	engine:report("", { agent(1, "Docs"), agent(2, "Tests") }, T0)
	for i = 1, Guard.PAIR_PER_MINUTE + 1 do
		send(engine, 2, "docs", `Message {i}`, T0 + i * 1000)
		carry(engine, "", T0 + i * 1000)
	end
	local later = T0 + 30 * Talk.GONE_GRACE_MS
	engine:report("", { agent(2, "Tests") }, T0 + 8000)
	engine:tick(later)
	engine:report("", { agent(2, "Tests"), agent(3, "Docs") }, later)
	check.eq(handle_of(engine, 3), "docs-2", "the held message keeps `docs` taken")
	local thread = engine:threads(10)[1]
	check.eq(`{thread.a} {thread.b}`, "docs tests", "the thread still names the closed pane's agent")
	engine:resume(thread.key, later)
	engine:tick(later)
	check.eq(#engine:take("", later), 0, "the released message does not go to the namesake")
	local mine = engine:directory(later).undelivered["2"]
	check.truthy(mine[#mine].state == "failed" and string.find(mine[#mine].note, "exited", 1, true), "its sender can read that the agent is gone")
	engine:tick(later + 1000)
	engine:report("", { agent(2, "Tests"), agent(3, "Docs"), agent(4, "Docs") }, later + 1000)
	check.eq(handle_of(engine, 4), "docs", "with nothing waiting, the handle is free")
end

-- The receiver reads who wrote and how to answer, in a first line that marks a talk message
do
	local engine = new()
	engine:report("", { agent(1, "Docs"), agent(2, "Tests") }, T0)
	send(engine, 2, "@Docs", "  Is the guide current?  ", T0)
	local delivery = engine:take("", T0)[1]
	check.eq(delivery.pane, 1, "it goes to the receiver's pane")
	check.eq(
		delivery.text,
		'[talk] Message from @tests; to answer: agent_send to="tests".\n@tests (omp) says: Is the guide current?',
		"the text names the sender's handle"
	)
	check.truthy(Guard.is_talk(delivery.text), "and is recognisably Talk's")
	engine:owner_send("docs", "Wrap it up.", T0, "pane:1|pane:2")
	engine:settle("", { result(delivery) }, T0)
	local from_owner = engine:take("", T0)[1]
	check.eq(
		from_owner.text,
		"[talk] Message from the owner, written in the Talk pane; answer in your reply.\nThe owner says (about your conversation with @tests): Wrap it up.",
		"the owner's message says what it is about"
	)
	check.eq(from_owner.check, false, "the owner's own message needs no look at the transcripts")
end

-- With two windows open a message goes to a window that listed its receiver, once
do
	local engine = new()
	engine:report("", { agent(1, "Docs"), agent(2, "Tests") }, T0)
	engine:report("2", { agent(2, "Tests"), agent(3, "Deploy") }, T0)
	local ref = send(engine, 1, "deploy", "Ship it.", T0)
	check.eq(#engine:take("", T0), 0, "the window without the receiver gets nothing")
	local taken = engine:take("2", T0)
	check.eq(#taken, 1, "the window with the receiver gets it")
	check.eq(taken[1].pane, 3, "for the receiver's pane")
	check.eq(taken[1].from_pane, 1, "with the sender's pane to look at")
	check.eq(#engine:take("2", T0), 0, "and only once")
	engine:settle("2", { result(taken[1]) }, T0)
	local outcome = answer(engine, ref)
	check.truthy(outcome and outcome.ok and outcome.state == "delivered", "the sender hears it was delivered")
	-- A receiver both windows list is still handed to one of them.
	send(engine, 1, "tests", "And you?", T0)
	check.eq(#engine:take("2", T0) + #engine:take("", T0), 1, "one window takes a receiver both list")
	check.eq(#engine:take("", T0) + #engine:take("2", T0), 0, "the other never does")
end

-- A busy receiver gets the message once it is free, and never twice
do
	local engine = new()
	engine:report("", { agent(1, "Docs", "working"), agent(2, "Tests") }, T0)
	local ref = send(engine, 2, "docs", "First.", T0)
	send(engine, 2, "docs", "Second.", T0)
	local first = carry(engine, "", T0, "busy")
	check.eq(#first, 1, "one message at a time per receiver")
	local outcome = answer(engine, ref)
	check.truthy(outcome and outcome.ok and outcome.state == "queued", "the sender hears it is queued")
	check.truthy(outcome and string.find(outcome.text, "gets your message when its turn ends", 1, true), "and when it arrives")
	check.eq(#engine:take("", T0 + 500), 0, "a busy receiver is not asked again at once")
	local again = carry(engine, "", T0 + 1000, "busy")
	check.eq(again[1].id, first[1].id, "it is asked again later, with the same message")
	check.eq(answer(engine, ref), nil, "the sender is answered once")
	-- Its turn ends: the window reports the new state and the message goes out at once.
	engine:report("", { agent(1, "Docs", "idle"), agent(2, "Tests") }, T0 + 1500)
	local third = carry(engine, "", T0 + 1500, "accepted")
	check.eq(third[1].id, first[1].id, "a freed receiver gets it without waiting for the next try")
	local second = carry(engine, "", T0 + 1500, "accepted")
	check.eq(#second, 1, "then the next message follows")
	check.truthy(second[1].id ~= first[1].id and string.find(second[1].text, "Second.", 1, true), "in the order written")
	check.eq(#engine:take("", T0 + 60000), 0, "and nothing is ever delivered again")
end

-- A receiver busy for ten minutes: the sender can read why it never arrived
do
	local engine = new()
	engine:report("", { agent(1, "Docs"), agent(2, "Tests") }, T0)
	send(engine, 2, "docs", "Hello?", T0)
	local now = T0
	while now < T0 + Talk.BUSY_LIMIT_MS do
		engine:touch("", now)
		carry(engine, "", now, "busy")
		engine:tick(now)
		now += 20000
	end
	engine:tick(now + 1000)
	check.eq(#engine:take("", now + 1000), 0, "it is given up")
	local mine = engine:directory(now + 1000).undelivered["2"]
	check.eq(#mine, 1, "the sender's undelivered list has it")
	check.eq(mine[1].state, "failed", "as failed")
	check.truthy(string.find(mine[1].note, "busy for ten minutes", 1, true), "with the reason")

	-- No window at all (Tern runs without one): the reason says so.
	local alone = new()
	alone:report("", { agent(1, "Docs"), agent(2, "Tests") }, T0)
	send(alone, 2, "docs", "Anyone?", T0)
	alone:tick(T0 + Talk.GONE_GRACE_MS)
	check.eq(alone:directory(T0 + Talk.GONE_GRACE_MS).undelivered["2"][1].state, "pending", "it waits while its receiver may still be there")
	for step = 1, 31 do
		alone:touch("", T0 + step * 20000)
		alone:tick(T0 + step * 20000)
	end
	check.eq(alone:directory(T0 + 620000).undelivered["2"][1].note, "no Tern window delivered it within ten minutes.", "nobody took it in ten minutes")
end

-- An agent that exited fails the message
do
	local engine = new()
	engine:report("", { agent(1, "Docs"), agent(2, "Tests") }, T0)
	local ref = send(engine, 2, "docs", "Hello?", T0)
	carry(engine, "", T0, "exited")
	local outcome = answer(engine, ref)
	check.truthy(outcome and not outcome.ok and string.find(outcome.text, "exited", 1, true), "the sender hears it")
	check.eq(#engine:take("", T0 + 60000), 0, "and it is not tried again")
end

-- A reload between hand-out and report does not deliver twice
do
	local engine = new()
	engine:report("", { agent(1, "Docs"), agent(2, "Tests") }, T0)
	local ref = send(engine, 2, "docs", "Once only.", T0)
	local taken = engine:take("", T0)
	check.eq(#taken, 1, "the window took it")
	-- The host half starts again from what it wrote.
	local reloaded = reload(engine, T0)
	check.eq(handle_of(reloaded, 1), "docs", "handles survive the reload")
	reloaded:report("", { agent(1, "Docs"), agent(2, "Tests") }, T0 + 1000)
	check.eq(#reloaded:take("", T0 + 1000), 0, "the new host does not hand it out again")
	reloaded:settle("", { result(taken[1]) }, T0 + 1000)
	local outcome = answer(reloaded, ref)
	check.truthy(outcome and outcome.state == "delivered", "the window's late report still settles it")
	check.eq(#reloaded:take("", T0 + 2000), 0, "and it stays delivered")
	-- A window that never reports: the message is given up, not sent again.
	send(reloaded, 2, "docs", "Lost?", T0 + 2000)
	check.eq(#reloaded:take("", T0 + 2000), 1, "taken")
	reloaded:touch("", T0 + 2000 + Talk.HANDED_LIMIT_MS)
	reloaded:tick(T0 + 3000 + Talk.HANDED_LIMIT_MS)
	check.eq(#reloaded:take("", T0 + 3000 + Talk.HANDED_LIMIT_MS), 0, "a hand-out nobody reported on is never repeated")
	check.eq(reloaded:directory(T0 + 3000 + Talk.HANDED_LIMIT_MS).undelivered["2"][1].state, "failed", "the sender can read that")
end

-- The seventh message of a pair within a minute is held; resuming releases it
do
	local engine = new()
	engine:report("", { agent(1, "Docs"), agent(2, "Tests") }, T0)
	for i = 1, Guard.PAIR_PER_MINUTE do
		local from, to = if i % 2 == 1 then 2 else 1, if i % 2 == 1 then "docs" else "tests"
		local ref = send(engine, from, to, `Message {i}`, T0 + i * 1000)
		check.eq(#carry(engine, "", T0 + i * 1000), 1, `message {i} goes through`)
		check.truthy(answer(engine, ref), `message {i} is answered`)
	end
	local seventh = send(engine, 2, "docs", "Message 7", T0 + 7000)
	local outcome = answer(engine, seventh)
	check.truthy(outcome and not outcome.ok and outcome.state == "held", "the seventh is held")
	check.eq(
		outcome and outcome.text,
		"Held: More than 6 messages in a minute between these two agents. The owner has to let this conversation go on. Do not retry.",
		"its sender is told not to retry"
	)
	check.eq(#engine:take("", T0 + 7000), 0, "a held message is not delivered")
	local eighth = send(engine, 1, "tests", "Message 8", T0 + 8000)
	check.eq((answer(engine, eighth) :: Talk.Outcome).state, "held", "a held pair holds what follows")
	check.eq(#engine.notices, 1, "one notification for the pair, not one a message")
	check.eq(engine.notices[1].title, "@tests and @docs were held", "naming the two")
	local thread = engine:threads(10)[1]
	check.eq(thread.held, 2, "the thread shows what waits")
	-- Another pair is not touched by it.
	engine:report("", { agent(1, "Docs"), agent(2, "Tests"), agent(3, "Deploy") }, T0 + 8000)
	send(engine, 3, "docs", "Unrelated", T0 + 8000)
	check.eq(#carry(engine, "", T0 + 8000), 1, "other pairs go on")

	local ok = engine:resume(thread.key, T0 + 9000)
	check.truthy(ok, "the owner lets it go on")
	local released = carry(engine, "", T0 + 9000)
	check.truthy(#released == 2, "both held messages go out (one per receiver)")
	local texts = released[1].text .. released[2].text
	check.truthy(string.find(texts, "Message 7", 1, true) and string.find(texts, "Message 8", 1, true), "the held ones, as written")
	check.eq(#engine:take("", T0 + 10000), 0, "each once")
	local ninth = send(engine, 2, "docs", "Message 9", T0 + 10000)
	check.eq(answer(engine, ninth), nil, "after resuming the count starts over: the next message is on its way")
	check.eq(engine.notices[2].clear, true, "the notification is taken back")
	check.eq(engine:resume(thread.key, T0 + 11000), false, "nothing is left to resume")
end

-- Dropping a held pair's messages: they never arrive
do
	local engine = new()
	engine:report("", { agent(1, "Docs"), agent(2, "Tests") }, T0)
	for i = 1, Guard.PAIR_PER_MINUTE + 1 do
		send(engine, 2, "docs", `Message {i}`, T0 + i * 1000)
		carry(engine, "", T0 + i * 1000)
	end
	local thread = engine:threads(10)[1]
	check.eq(thread.held, 1, "one is held")
	check.truthy(engine:drop(thread.key, T0 + 9000), "the owner drops it")
	check.eq(#engine:take("", T0 + 9000), 0, "it is not delivered")
	check.eq(engine:threads(10)[1].held, 0, "and the thread is no longer held")
	send(engine, 2, "docs", "After the drop", T0 + 10000)
	check.eq(#engine:take("", T0 + 10000), 1, "the pair goes on")
end

-- The owner stepping in starts the count over
do
	local engine = new()
	engine:report("", { agent(1, "Docs"), agent(2, "Tests") }, T0)
	local function burst(start: number)
		for i = 1, Guard.PAIR_PER_MINUTE do
			send(engine, 2, "docs", "Ping", start + i * 1000)
			carry(engine, "", start + i * 1000)
		end
	end
	burst(T0)
	-- He writes to one of the two from the Talk pane.
	check.truthy(engine:owner_send("tests", "Carry on, I am watching.", T0 + 7000).ok, "the owner writes")
	carry(engine, "", T0 + 7000)
	local ref = send(engine, 2, "docs", "Ping 7", T0 + 8000)
	check.eq(answer(engine, ref), nil, "the seventh in the minute is not held after the owner wrote")
	carry(engine, "", T0 + 8000)

	-- Later, without him, the next burst is held again.
	burst(T0 + 100000)
	send(engine, 2, "docs", "Ping again", T0 + 107000)
	check.eq(engine:threads(10)[1].held, 1, "without him the next one is held")
end

-- The owner typing to an agent himself starts the count over once, not at every delivery of a long turn
do
	local engine = new()
	engine:report("", { agent(1, "Docs"), agent(2, "Tests") }, T0)
	local now = T0
	-- One slow message from tests to docs, delivered with what the window saw in tests' transcript; what
	-- became of it.
	local function tell(of: Talk.Engine, seen: any): string
		now += 30000
		of:touch("", now)
		local ref = send(of, 2, "docs", "Report", now)
		local delivered = carry(of, "", now, "accepted", { seen })
		if delivered[1] then
			check.eq(delivered[1].check, true, "an agent's message asks the window to look at the transcripts")
		end
		return (answer(of, ref) :: Talk.Outcome).state
	end
	-- His prompt started the turn and stays the newest thing he typed for all of it.
	local prompt = { pane = 2, at = 3, hash = "prompt-1" }
	for i = 1, Guard.WITHOUT_OWNER do
		check.eq(tell(engine, prompt), "delivered", `message {i} of the long turn goes`)
	end
	check.eq(tell(engine, prompt), "held", "the same prompt seen again does not start the count over: the thirteenth is held")
	check.eq(engine.stepped["pane:2"], nil, "the first sight of a pane's transcript is where counting starts, not a step-in")
	engine:resume(engine:threads(10)[1].key, now)
	carry(engine, "", now, "accepted", { prompt })

	-- He types to the agent again: seen at the next delivery, the count starts over there.
	for i = 1, Guard.WITHOUT_OWNER - 1 do
		check.eq(tell(engine, prompt), "delivered", `after resuming, message {i} goes`)
	end
	local typed = { pane = 2, at = 41, hash = "prompt-2" }
	check.eq(tell(engine, typed), "delivered", "the twelfth is delivered, and the window saw his new prompt")
	check.eq(engine.stepped["pane:2"], now, "that is the owner stepping in")

	-- The host half reloads: the step-in and what was seen last are not forgotten.
	local reloaded = reload(engine, now)
	reloaded:report("", { agent(1, "Docs"), agent(2, "Tests") }, now)
	for i = 1, Guard.WITHOUT_OWNER do
		check.eq(tell(reloaded, typed), "delivered", `after the reload, message {i} since he typed still goes`)
	end
	check.eq(reloaded.stepped["pane:2"], engine.stepped["pane:2"], "and the prompt it knew is no new step-in")
	check.eq(tell(reloaded, typed), "held", "nor does it reset forever: the thirteenth since is held")
	reloaded:drop(reloaded:threads(10)[1].key, now)

	-- The same words typed again are a new message; a transcript too long to place it says nothing new.
	tell(reloaded, { pane = 2, at = 0, hash = "prompt-2" })
	check.eq(reloaded.stepped["pane:2"], engine.stepped["pane:2"], "a place that is unknown is no change")
	tell(reloaded, { pane = 2, at = 77, hash = "prompt-2" })
	check.eq(reloaded.stepped["pane:2"], now, "the same text at a later place is")
	local before = now
	tell(reloaded, { pane = 2, at = 0, hash = "" })
	check.eq(reloaded.stepped["pane:2"], before, "no owner message in sight is not him stepping in")

	-- After another reload the first thing seen is compared with what was seen before it, not taken as a start.
	local again = reload(reloaded, now)
	again:report("", { agent(1, "Docs"), agent(2, "Tests") }, now)
	tell(again, { pane = 2, at = 90, hash = "prompt-3" })
	check.eq(again.stepped["pane:2"], now, "a prompt typed while the host half was away is a step-in")
end

-- A window's report counts only for the hand-out it answers
do
	local engine = new()
	engine:report("", { agent(1, "Docs"), agent(2, "Tests") }, T0)
	engine:report("2", { agent(1, "Docs"), agent(2, "Tests") }, T0)
	local ref = send(engine, 2, "docs", "Once.", T0)
	local first = engine:take("", T0)[1]
	engine:settle("", { result(first, "busy") }, T0)
	local second = engine:take("2", T0 + 1000)[1]
	check.eq(second.attempt, first.attempt + 1, "a second hand-out is a new attempt")
	-- The first window never heard that its report arrived, and sends it again.
	engine:settle("", { result(first, "busy") }, T0 + 1500)
	check.eq(#engine:take("", T0 + 5000) + #engine:take("2", T0 + 5000), 0, "its late `busy` does not put the message back in the queue")
	-- Nor does another window's word on the current attempt.
	engine:settle("", { result(second, "exited") }, T0 + 5000)
	check.eq((engine.store:get(second.id) :: Store.Row).state, "handed", "only the window that took it settles it")
	engine:settle("2", { result(second, "accepted") }, T0 + 5000)
	check.eq((engine.store:get(second.id) :: Store.Row).state, "delivered", "its own report does")
	check.eq((answer(engine, ref) :: Talk.Outcome).state, "queued", "the sender heard of the first attempt only")
	check.eq(#engine:take("", T0 + 60000) + #engine:take("2", T0 + 60000), 0, "and it is delivered once")
end

-- A pane is named by a window that knows its title, not by one that only lists it
do
	local engine = new()
	local untitled = { pane = 5, cwd = "C:/work/app", model = "sonnet", state = "idle", omp = true }
	engine:report("2", { untitled, agent(6, "Tests") }, T0)
	check.eq(handle_of(engine, 5), nil, "a pane without a title is not listed yet")
	check.truthy(string.find((answer(engine, send(engine, 5, "tests", "Hello", T0)) :: Talk.Outcome).text, "no agent in your pane", 1, true), "and cannot send yet")
	engine:report("", { agent(5, "[work] Fix the login"), agent(6, "Tests") }, T0 + 2000)
	check.eq(handle_of(engine, 5), "fix-the-login", "the window that shows it gives the title its handle comes from")
	engine:report("2", { untitled, agent(6, "Tests") }, T0 + 3000)
	check.eq(engine:directory(T0 + 3000).agents[1].title, "[work] Fix the login", "a later report without a title keeps the one known")
	check.eq(handle_of(engine, 5), "fix-the-login", "and the handle")

	-- A pane no window can title gets the handle of what it runs, after a wait.
	local nameless = { pane = 7, cwd = "C:/work/app", state = "idle", command = "claude --continue" }
	engine:report("2", { untitled, agent(6, "Tests"), nameless }, T0 + 4000)
	engine:tick(T0 + 4000 + Talk.HANDLE_WAIT_MS - 1000)
	check.eq(handle_of(engine, 7), nil, "it waits for a title")
	engine:tick(T0 + 4000 + Talk.HANDLE_WAIT_MS)
	check.eq(handle_of(engine, 7), "claude-code", "then it is named after its program")
	engine:report("", { agent(5, "[work] Fix the login"), agent(6, "Tests"), { pane = 7, title = "Review the docs", state = "idle", command = "claude" } }, T0 + 20000)
	check.eq(handle_of(engine, 7), "claude-code", "and keeps that handle when a title comes late")
end

-- A held pair keeps at most twenty messages for the owner
do
	local engine = new()
	engine:report("", { agent(1, "Docs"), agent(2, "Tests") }, T0)
	for i = 1, Guard.PAIR_PER_MINUTE do
		send(engine, 2, "docs", `Message {i}`, T0 + i * 1000)
		carry(engine, "", T0 + i * 1000)
	end
	local rows_before = #engine.store.rows
	for i = 1, Talk.MAX_HELD + 15 do
		local outcome = answer(engine, send(engine, 2, "docs", `More {i}`, T0 + 10000 + i * 10)) :: Talk.Outcome
		check.truthy(outcome.state == "held" and string.find(outcome.text, "Do not retry", 1, true), `send {i} to the held pair is told not to retry`)
	end
	check.eq(engine:threads(10)[1].held, Talk.MAX_HELD, "twenty wait for the owner")
	check.eq(#engine.store.rows, rows_before + Talk.MAX_HELD + 1, "the rest were not stored (twenty messages and the notice)")
	check.eq(#engine.notices, 1, "and the owner was told once")
end

-- Twelve messages without the owner, however slowly, and the thirteenth is held
do
	local engine = new()
	engine:report("", { agent(1, "Docs"), agent(2, "Tests") }, T0)
	local now = T0
	for i = 1, Guard.WITHOUT_OWNER do
		now += 30000
		engine:touch("", now)
		local ref = send(engine, if i % 2 == 1 then 2 else 1, if i % 2 == 1 then "docs" else "tests", "Slow", now)
		check.eq(answer(engine, ref), nil, `slow message {i} is not held`)
		carry(engine, "", now)
	end
	local ref = send(engine, 2, "docs", "Thirteenth", now + 30000)
	check.eq(
		(answer(engine, ref) :: Talk.Outcome).text,
		"Held: 12 messages back and forth without the owner. The owner has to let this conversation go on. Do not retry.",
		"the thirteenth is held for the owner"
	)
end

-- An unknown handle is refused with the handles there are; so is a pane Tern lists no agent in
do
	local engine = new()
	engine:report("", { agent(1, "Docs"), agent(2, "Tests"), agent(3, "Docs review") }, T0)
	local unknown = answer(engine, send(engine, 2, "nobody", "Hello", T0)) :: Talk.Outcome
	check.eq(unknown.ok, false, "refused")
	check.eq(unknown.text, 'No agent called "nobody". Agents: docs (Docs), docs-review (Docs review).', "with the others' handles, the sender left out")
	local vague = answer(engine, send(engine, 2, "doc", "Hello", T0)) :: Talk.Outcome
	check.eq(vague.text, '"doc" matches more than one agent; use its handle: docs, docs-review.', "an ambiguous title asks for the handle")
	local own = answer(engine, send(engine, 2, "tests", "Hello me", T0)) :: Talk.Outcome
	check.truthy(string.find(own.text, 'No agent called "tests"', 1, true), "an agent cannot write to itself")
	local stranger = answer(engine, send(engine, 99, "docs", "Hello", T0)) :: Talk.Outcome
	check.truthy(not stranger.ok and string.find(stranger.text, "no agent in your pane", 1, true), "a pane without an agent cannot send")
	check.eq(#engine.store.rows, 0, "none of these was stored or queued")
	local by_title = send(engine, 2, "Docs review", "Found by title", T0)
	check.eq(answer(engine, by_title), nil, "a title that names one agent is enough")
	check.eq(engine:take("", T0)[1].pane, 3, "and reaches it")
end

-- An empty `to` names nobody, not the agent whose pane has no title
do
	local engine = new()
	engine:report("", { agent(1, "Docs"), agent(2, "Tests"), { pane = 3, state = "idle", omp = true } }, T0)
	engine:tick(T0 + Talk.HANDLE_WAIT_MS)
	check.eq(handle_of(engine, 3), "omp", "an untitled agent is listed under what it runs")
	for _, to in { "", "   ", "@", " @ " } do
		local outcome = answer(engine, send(engine, 2, to, "Hello", T0 + Talk.HANDLE_WAIT_MS)) :: Talk.Outcome
		check.eq(outcome.text, "to is empty.", `"{to}" is refused`)
	end
	check.eq(engine:owner_send(" ", "Hello", T0 + Talk.HANDLE_WAIT_MS).text, "to is empty.", "for the owner too")
	check.eq(#engine.store.rows, 0, "and nothing was queued for the untitled agent")
end

-- A bot without a pane is woken through one wake file; without the bots plugin its handle is unknown
do
	local engine, wakes = new()
	engine:report("", { agent(1, "Docs"), agent(2, "Tests") }, T0)
	local refused = answer(engine, send(engine, 2, "watchdog", "Wake up", T0)) :: Talk.Outcome
	check.truthy(string.find(refused.text, 'No agent called "watchdog"', 1, true), "no bots plugin, no such handle")
	check.eq(#wakes, 0, "and no wake file")

	engine:set_bots(Talk.bots_of({ v = 1, bots = { { handle = "watchdog", name = "Watchdog", enabled = false, paused = false } } }))
	local woken = answer(engine, send(engine, 2, "watchdog", "The build is red.", T0 + 1000)) :: Talk.Outcome
	check.truthy(woken.ok and woken.state == "woken", "the sender hears the bot is being woken")
	check.eq(#wakes, 1, "exactly one wake file")
	local wake = wakes[1] :: any
	check.eq(wake.v, 1, "version")
	check.eq(wake.handle, "watchdog", "for the bot")
	check.eq(wake.from, "tests", "from the sender's handle")
	check.eq(wake.text, '[talk] Message from @tests; to answer: agent_send to="tests".\n@tests (omp) says: The build is red.', "the formatted message")
	check.truthy(type(wake.id) == "string" and #wake.id > 0 and #wake.id <= 128, "an id of its own")
	local count = 0
	for _ in wake do
		count += 1
	end
	check.eq(count, 5, "and nothing else in the file")
	check.eq(#engine:take("", T0 + 1000), 0, "no window delivers it")
	engine:tick(T0 + 700000)
	check.eq(#wakes, 1, "time does not write it again")

	-- The bot's own agent, while its pane lives, writes as the bot: answers reach the bot, not the pane.
	engine:set_bots(Talk.bots_of({ v = 1, bots = { { handle = "watchdog", name = "Watchdog", pane = 7 } } }))
	engine:report("", { agent(1, "Docs"), agent(2, "Tests"), agent(7, "Watchdog run") }, T0 + 2000)
	send(engine, 7, "tests", "On it.", T0 + 2000)
	local delivery = engine:take("", T0 + 2000)[1]
	check.truthy(string.find(delivery.text, 'agent_send to="watchdog"', 1, true), "a bot's message names the bot to answer")
	check.eq(handle_of(engine, 7), nil, "its pane is not listed as one more agent")

	-- The guard counts bots as it counts agents: two messages so far, one each way.
	for i = 3, Guard.PAIR_PER_MINUTE do
		send(engine, 2, "watchdog", "Again", T0 + 3000 + i * 100)
	end
	check.eq(#wakes, Guard.PAIR_PER_MINUTE - 1, "the pair's sixth message in the minute still wakes it")
	local held = answer(engine, send(engine, 2, "watchdog", "And again", T0 + 5000)) :: Talk.Outcome
	check.eq(held.state, "held", "the seventh is held")
	check.eq(#wakes, Guard.PAIR_PER_MINUTE - 1, "and wakes nobody")
	engine:resume(engine:threads(10)[1].key, T0 + 6000)
	check.eq(#wakes, Guard.PAIR_PER_MINUTE, "until the owner lets it go")
end

-- The store keeps the newest 2,000 rows, and what still waits whatever its age
do
	local store = Store.new()
	local waiting = store:add({ at = T0, thread = "pane:1|pane:2", kind = "message", from = "a", to = "b", text = "held", state = "held" })
	for i = 1, Store.KEEP + 50 do
		store:add({ at = T0 + i, thread = "pane:1|pane:2", kind = "message", from = "a", to = "b", text = `m{i}`, state = "delivered" })
	end
	check.eq(#store.rows, Store.KEEP, "kept to 2,000")
	check.eq(store.rows[1], waiting, "a held message is not cut")
	check.eq(store.rows[2].text, "m52", "the oldest settled ones go")
	local back = Store.new(Store.load(store:dump(encode) .. '{"id": 1, "torn', nil, decode))
	check.eq(#back.rows, Store.KEEP, "the file reads back, a torn last line left out")
	check.eq(back:add({ at = T0, thread = "t", kind = "message", from = "a", to = "b", text = "next", state = "pending" }).id, Store.KEEP + 52, "ids go on after a reload")
end

-- The store is written twice, `.new` first: whichever write a crash cut short, the other file is whole
do
	local store = Store.new()
	local function add(text: string, state: string): Store.Row
		return store:add({ at = T0, thread = "pane:1|pane:2", kind = "message", from = "a", to = "b", text = text, state = state })
	end
	add("one", "delivered")
	local second = add("two", "pending")
	local older = store:dump(encode)
	store:set(second, { state = "handed", window = "", attempt = 1 })
	add("three", "pending")
	local newer = store:dump(encode)
	local function states(rows: { Store.Row }): string
		local out = {}
		for _, row in rows do
			table.insert(out, row.state)
		end
		return table.concat(out, " ")
	end
	check.eq(states(Store.load(older, older, decode)), "delivered pending", "both whole: what was written")
	check.eq(states(Store.load(string.sub(newer, 1, #newer - 30), newer, decode)), "delivered handed pending", "a crash in the second write: the .new file has all of it, the hand-out included")
	check.eq(states(Store.load("", newer, decode)), "delivered handed pending", "a main file cut to nothing")
	check.eq(states(Store.load(nil, newer, decode)), "delivered handed pending", "or missing")
	check.eq(states(Store.load(older, string.sub(newer, 1, #newer // 2), decode)), "delivered pending", "a crash in the first write: the main file is still the last whole one")
	local lines = string.split(newer, "\n")
	check.eq(states(Store.load(older, lines[1] .. "\n" .. lines[2] .. "\n", decode)), "delivered pending", "a .new cut at a line's end is not taken for whole")
	check.eq(#Store.load(nil, nil, decode), 0, "no file at all is an empty store")
	local damaged = Store.load(older, `{lines[1]}\n\{"id": 2, "at": \n{lines[3]}\n{lines[4]}\n`, decode)
	check.eq(damaged[#damaged].id, 2, "a .new with a broken row in it is not whole either, whatever its last line says")
	-- A main file put there by hand (a migration) is not hidden by an older .new.
	local migrated = encode({ id = 900, at = T0, thread = "owner|pane:1", kind = "message", from = "owner", to = "b", text = "old", state = "delivered" }) .. "\n"
	check.eq(Store.load(migrated, newer, decode)[1].id, 900, "a main file with later ids wins over a stale .new")

	-- Ids never start over, whatever became of the files: the host's state file remembers the last one.
	local engine = new(nil, nil, { v = 1, last_id = 41 })
	engine:report("", { agent(1, "Docs"), agent(2, "Tests") }, T0)
	send(engine, 2, "docs", "After the store was lost", T0)
	check.eq(engine.store.rows[1].id, 42, "the next id follows the last one ever given")
	check.eq(engine:state().last_id, 42, "and the state says so for the next reload")
end
