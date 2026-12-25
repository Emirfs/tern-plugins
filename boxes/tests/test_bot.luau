--!strict
-- lib/bot: a box's bot without a pane. What Bots writes is read (the directory, a conversation, a record
-- of activity); what Boxes writes is built byte for byte (tests/contract/ holds the three files as samples
-- another plugin's test may feed to the Bots plugin).
local fs = require("@lune/fs")
local check = require("./check")
local stub = require("./stub")
local Bot = require("../lib/bot")
local Model = require("../lib/model")

local decode = stub.decode

local function has(text: string, part: string): boolean
	return string.find(text, part, 1, true) ~= nil
end

-- Folders: the link between a box and its bot
do
	check.eq(Bot.fold("C:\\Users\\Sam\\Boxes\\bench\\", true), "c:/users/sam/boxes/bench", "Windows: one slash, no end separator, no case")
	check.eq(Bot.fold("/home/sam/Boxes/Bench/", false), "/home/sam/Boxes/Bench", "elsewhere letter case counts")
	check.eq(Bot.fold("/", false), "/", "the root stays the root")
	check.eq(Bot.same_folder("C:/users/sam/boxes/BENCH", "c:\\Users\\Sam\\Boxes\\bench\\", true), true, "the same folder written two ways")
	check.eq(Bot.same_folder("/home/sam/boxes/bench", "/home/sam/boxes/Bench", false), false, "two folders where case counts")
	check.eq(Bot.same_folder("C:\\boxes\\bench", "C:\\boxes\\bench2", true), false, "a longer name is another folder")
	check.eq(Bot.same_folder(nil, "C:\\boxes\\bench", true), false, "no folder is no folder's equal")
	check.eq(Bot.same_folder("", "", true), false, "nor is an empty one")

	check.eq(Bot.brief("C:\\Users\\sam\\Documents\\Boxes\\bench"), "…/Boxes/bench", "a folder in a few characters: its last two parts")
	check.eq(Bot.brief("D:\\recordings"), "D:\\recordings", "a short one as it is")
	check.eq(Bot.data("C:\\data\\boxes"), "C:\\data\\bots", "the Bots plugin's data is the folder bots beside this plugin's")
	check.eq(Bot.data("/home/sam/.local/state/tern/plugin-data/boxes/"), "/home/sam/.local/state/tern/plugin-data/bots", "with the folder's own separator")
	local files = Bot.files("C:\\data\\bots")
	check.eq(files.directory, "C:\\data\\bots\\bots.json", "the directory")
	check.eq(files.chat("bench"), "C:\\data\\bots\\bots\\bench\\chat.jsonl", "a bot's conversation")
	check.eq(files.activity("bench"), "C:\\data\\bots\\bots\\bench\\activity.jsonl", "what it did")
	check.eq(files.wake("boxes-1"), "C:\\data\\bots\\wake\\boxes-1.json", "a wake")
	check.eq(files.request("boxes-1"), "C:\\data\\bots\\requests\\boxes-1.json", "a request")
	check.eq(files.answer("boxes-1"), "C:\\data\\bots\\answers\\boxes-1.json", "and its answer")
end

-- The directory
do
	local text = stub.encode({
		v = 1,
		bots = {
			{ handle = "planner", name = "Planner", enabled = true, paused = false, state = "idle", folder = "C:\\work\\plan" },
			{ handle = "broken", name = "Broken", state = "off", problem = "bot.json has no job.", folder = "C:/boxes/bench/" },
			{
				handle = "bench",
				name = "Bench",
				role = "Looks after the box Bench",
				enabled = true,
				paused = false,
				state = "working",
				working_since = "2027-01-15T07:00:00Z",
				pane = 41,
				folder = "c:/BOXES/Bench",
				ask = { id = "q1", text = "Send it?", choices = { "Yes", "No", 7 }, at = "2027-01-15T07:01:00Z" },
			},
			{ handle = "", name = "nameless" },
			"not a bot",
		},
	})
	local bots = Bot.directory(text, decode) :: { Bot.Entry }
	check.eq(#bots, 3, "every bot with a handle is listed, also one that needs fixing")
	check.same(bots[3], {
		handle = "bench",
		name = "Bench",
		role = "Looks after the box Bench",
		state = "working",
		working_since = "2027-01-15T07:00:00Z",
		pane = 41,
		folder = "c:/BOXES/Bench",
		ask = { id = "q1", text = "Send it?", choices = { "Yes", "No" }, at = "2027-01-15T07:01:00Z" },
	}, "a bot as the pane uses it")
	check.eq(Bot.directory("{", decode), nil, "a file caught half written is no directory")
	check.eq(Bot.directory('{"v":2,"bots":[]}', decode), nil, "nor is a version this plugin does not know")
	check.eq(Bot.directory('{"v":1}', decode), nil, "nor one without bots")

	check.eq((Bot.find(bots, "C:\\boxes\\bench", true) :: Bot.Entry).handle, "bench", "a box's bot is the one whose folder is its home: one that can work first")
	check.eq((Bot.find({ bots[1], bots[2] }, "C:\\boxes\\bench", true) :: Bot.Entry).handle, "broken", "a bot that needs fixing is still the home's bot")
	check.eq(Bot.find(bots, "C:\\boxes\\roof", true), nil, "a home no bot works in has none")
	check.eq(Bot.find(bots, nil, true), nil, "a box without a home has none")
	check.eq(Bot.find(nil, "C:\\boxes\\bench", true), nil, "no directory, no bot")

	check.same({ Bot.state_words(bots[3], "07:00") }, { "Working since 07:00", "accent" }, "working, with since when")
	check.same({ Bot.state_words(bots[2], nil) }, { "Needs fixing", "error" }, "a problem is what it says first")
	check.same({ Bot.state_words(bots[1], nil) }, { "Idle", "muted" }, "idle")
	local function words(state: string): string
		return (Bot.state_words({ handle = "b", name = "B", state = state }, nil))
	end
	check.same(
		{ words("needs you"), words("paused"), words("off"), words("outside hours"), words("waiting for a window"), words("checking"), words("later word") },
		{ "Waiting on you", "Paused", "Off", "Outside its hours", "Waiting for a Tern window", "Checking", "Later word" },
		"every state in words; one from a later version as it is written"
	)
	check.same({ Bot.state_words({ handle = "b", name = "B", state = "idle", ask = { id = "q", text = "?", choices = {} } }, nil) }, { "Waiting on you", "warning" }, "a question that waits makes an idle bot wait on you")
	check.eq(Bot.badge(bots[3]), "asks you", "a tab says that it asks")
	check.eq(Bot.badge({ handle = "b", name = "B", state = "working" }), "working", "or that it works")
	check.eq(Bot.badge(bots[2]), "needs fixing", "or that it needs fixing")
	check.eq(Bot.badge(bots[1]), nil, "and nothing while there is nothing to say")
	check.eq(Bot.badge(nil), nil, "nor without a bot")
	check.truthy(has(Bot.waits({ handle = "b", name = "B", state = "paused" }) :: string, "waits until it is resumed"), "a paused bot: the message waits")
	check.eq(Bot.waits(bots[1]), nil, "an idle bot takes a message as it comes")
end

-- A conversation: every kind of entry
do
	local text = table.concat({
		'{"at":1800000000,"kind":"owner","text":"Why did it drop off Wi-Fi?"}',
		'{"at":1800000060,"kind":"bot","via":"tell","text":"The access point **restarted**."}',
		'{"at":1800000120,"kind":"ask","id":"q1","text":"Send the swing command?","choices":["Yes","No"]}',
		'{"at":1800000180,"kind":"answer","ask":"q1","text":"No"}',
		'{"at":1800000240,"kind":"wake","trigger":"schedule","text":"Check the box"}',
		'{"at":1800000300,"kind":"wake","trigger":"message","from":"@planner","text":"Is it free?"}',
		'{"at":1800000360,"kind":"routine","op":"paused","by":"owner","text":"Every morning at 08:00"}',
		'{"at":1800000420,"kind":"hologram","text":"a kind from a later version"}',
		'{"at":1800000480,"kind":"bot","text":"half a li',
		"",
	}, "\n")
	local rows = Bot.chat(text, decode)
	check.eq(#rows, 7, "one row an entry; a later kind and a half-written line are left out")
	check.same(rows[1], { at = 1800000000, kind = "owner", text = "Why did it drop off Wi-Fi?" }, "the owner's words")
	check.same(rows[2], { at = 1800000060, kind = "bot", text = "The access point **restarted**." }, "the bot's, as Markdown")
	check.same(rows[3], { at = 1800000120, kind = "ask", text = "Send the swing command?", id = "q1", choices = { "Yes", "No" } }, "a question with its choices")
	check.same(rows[4], { at = 1800000180, kind = "answer", text = "No", ask = "q1" }, "its answer names it")
	check.eq(Bot.marker(rows[5]), "A routine woke it: Check the box", "a routine's wake as a marker")
	local looked = { at = 0, kind = "wake", trigger = "check", text = "When `bun news --box fa-1` reports something (looked at every minute): Acts on what it printed." }
	local short, whole = Bot.marker(looked)
	check.eq(short, "Its check found something", "a check's wake leaves its command line out")
	check.eq(whole, "Every minute, when its check finds something: Acts on what it printed.", "how often it looks is on the tooltip")
	check.same({ Bot.mark("pump 1"), Bot.mark("pump 2"), Bot.mark("Bench") }, { "P1", "P2", "Bench" }, "bots of one kind differ by their number")
	check.eq(Bot.marker(rows[7]), "Routine paused by you: Every morning at 08:00", "what became of a routine, and by whom")
	check.same(Bot.chat("", decode), {}, "no file, no rows")
end

-- What it did, newest first
do
	local acts = Bot.activity(
		'{"at":1800000000,"kind":"wake","text":"You wrote to it.","detail":"Why did it drop off Wi-Fi?"}\n'
			.. '{"at":1800000300,"kind":"turn","text":"Its turn took 5 min."}\n'
			.. '{"at":1800000400,"kind":"failure","text":"Its agent did not start."}\n'
			.. '{"at":1800000500,"kind":"later","text":"Something new."}\n',
		decode
	)
	check.eq(#acts, 4, "one row a line")
	check.same(acts[4], { at = 1800000000, kind = "wake", what = "Woken", tone = "accent", text = "You wrote to it.", detail = "Why did it drop off Wi-Fi?" }, "the oldest last")
	check.same({ acts[3].what, acts[2].what, acts[2].tone }, { "Finished", "Failed", "error" }, "each kind in a word and a tone")
	check.same({ acts[1].what, acts[1].tone }, { "Later", "muted" }, "a kind from a later version by its name")
end

-- What Boxes writes, byte for byte: the samples in tests/contract/
do
	local box: Bot.Box = { id = "fa-0000aaaa", label = "Bench", aliases = { "desk" }, board = "lg" }
	local function sample(name: string): string
		return fs.readFile("boxes/tests/contract/" .. name)
	end
	local wake = Bot.wake_text("boxes-7f3a", "bench", 'Why did it drop off Wi-Fi?\nIt said "offline" at 08:12.', nil)
	local answer = Bot.wake_text("boxes-7f3b", "bench", "Keep it and wait", "q-51aa")
	local create = Bot.create_text(box, "C:\\Users\\sam\\Documents\\Boxes\\bench", "COM7")
	check.eq(wake, sample("wake.json"), "the owner's message")
	check.eq(answer, sample("answer.json"), "the answer to a question")
	check.eq(create, sample("create.json"), "the request to make a bot")

	check.same(decode(wake), { v = 1, id = "boxes-7f3a", handle = "bench", text = 'Why did it drop off Wi-Fi?\nIt said "offline" at 08:12.', owner = true }, "a wake file as the contract has it")
	check.same(decode(answer), { v = 1, id = "boxes-7f3b", handle = "bench", text = "Keep it and wait", owner = true, ask = "q-51aa" }, "with the question it answers")
	local request = decode(create)
	check.same({ request.v, request.op, request.by, request.name, request.role, request.cwd }, { 1, "create", "Boxes", "Bench", "Looks after the box Bench", "C:\\Users\\sam\\Documents\\Boxes\\bench" }, "the request names the box and its home")
	check.truthy(has(request.job, "You look after the ESP box Bench (also called desk), id fa-0000aaaa.") and has(request.job, "Wired bus adapter (lg)"), "the job says which box and board")
	check.truthy(has(request.instructions, "Read NOTES.md") and has(request.instructions, "protocol cards in protocols/"), "the instructions: what to read first")
	check.truthy(has(request.instructions, "Ask the owner before you change anything on the board."), "to ask before changing the board")
	check.truthy(has(request.instructions, 'tools of the "boxes" MCP server') and has(request.instructions, "Its USB serial port on this computer: COM7."), "its tools and its serial port")
	check.eq(has(request.instructions, "MEMORY.md") or has(request.instructions, "journal"), false, "no memory file and no journal to keep: those are the Bots plugin's")
	check.eq(decode(Bot.wake_text("i", "h", "tab\there \\ \1 ışık", nil)).text, "tab\there \\ \1 ışık", "any text survives the writing")

	check.truthy(string.match(Bot.id(1800000000, 7), "^boxes%-[%x]+%-[%x]+$") ~= nil, "an id is a file name Bots takes")
	check.truthy(Bot.id(1800000000, 7) ~= Bot.id(1800000000, 8), "and differs from the next")

	check.same(Bot.answer('{"v":1,"request":"boxes-1","ok":true,"handle":"bench"}', decode), { ok = true, handle = "bench" }, "an answer: made")
	check.same(Bot.answer('{"v":1,"request":"boxes-1","ok":false,"error":"A bot needs a job."}', decode), { ok = false, error = "A bot needs a job." }, "or not, with why")
	check.eq(Bot.answer('{"v":1', decode), nil, "half an answer is none yet")
end

-- Links the Bots plugin claims
do
	check.eq(Bot.link("bench"), "tern-bots:bot/bench", "the bot in the Bots pane")
	check.eq(Bot.link("bench", "activity"), "tern-bots:bot/bench/activity", "on one of its views")
	check.eq(Bot.link_stop(41), "tern-bots:stop/41", "stop its turn")
	check.eq(Bot.link_pane(41), "tern-bots:pane/41", "show its pane")
end

-- The Work view's parts
do
	check.same(Model.work_shown(nil), { "activity", "notes" }, "activity and the notebook")
	check.same(Model.work_shown({ journal = {} } :: any), { "activity", "notes" }, "no journal without days of it")
	check.same(Model.work_shown({ journal = { "2027-01-10" } } :: any), { "activity", "notes", "journal" }, "the journal last, while the home has days")
end

-- The files of a home as the tree shows them
do
	local files: { Model.HomeFile } = {
		{ path = "events", name = "events", dir = true, children = {
			{ path = "events/2026-03-01.jsonl", name = "2026-03-01.jsonl", dir = false },
			{ path = "events/old", name = "old", dir = true, children = { { path = "events/old/a.jsonl", name = "a.jsonl", dir = false } } },
		} },
		{ path = "NOTES.md", name = "NOTES.md", dir = false },
	}
	local function paths(open: { [string]: boolean }): string
		local out = {}
		for _, file in Model.rows(files, open) do
			table.insert(out, file.path)
		end
		return table.concat(out, " ")
	end
	check.eq(paths({}), "events NOTES.md", "closed folders show themselves only")
	check.eq(paths({ events = true }), "events events/2026-03-01.jsonl events/old NOTES.md", "an open folder shows its children")
	check.eq(paths({ ["events/old"] = true }), "events NOTES.md", "a folder open inside a closed one stays out of sight")
	check.eq((Model.file(files, "events/old/a.jsonl") :: any).name, "a.jsonl", "a file is found by its path")
	check.eq(Model.file(files, "events/none"), nil, "or not at all")
end
