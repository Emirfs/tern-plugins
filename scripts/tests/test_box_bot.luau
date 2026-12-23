--!strict
-- "A box's agent is its bot", both sides against each other: the real `bots` host half (under its own test
-- stub, its files in memory) writes the directory, a conversation and an activity log, and `boxes/lib/bot`
-- reads them; what `boxes/lib/bot` writes for a bot (the owner's message, the answer to a question, the
-- request to make a bot) is taken by that host half. Each plugin tests its own side against samples; this is
-- where a change to one side's files meets the other side's reader. Runs from the repository root.
local fs = require("@lune/fs")
local serde = require("@lune/serde")

local Bot = require("../../boxes/lib/bot")
local check = require("./check")
local stub = require("../../bots/tests/stub")

local function decode(text: string): any
	return serde.decode("json", text)
end

local BENCH = "C:/boxes/homes/bench"
local ROOF = "C:/boxes/homes/roof"

local world = stub.world()
world.dirs[BENCH] = true
world.dirs[ROOF] = true
world.files["/data/bots/bench/bot.json"] = serde.encode("json", {
	version = 2,
	handle = "bench",
	name = "Bench",
	role = "Looks after the box Bench",
	job = "Look after the bench box.",
	cwd = BENCH,
	enabled = true,
	paused = false,
	hours = "always",
	routines = {},
})
local host = stub.host("bots", world)
local files = Bot.files("/data")

local function tick(seconds: number)
	world.now += seconds
	host.tick()
end

local function directory(): { Bot.Entry }
	local bots = Bot.directory(world.files[files.directory] or "", decode)
	check.truthy(bots, "Boxes reads the directory Bots writes")
	return bots :: { Bot.Entry }
end

local function chat(handle: string): { Bot.Row }
	return Bot.chat(world.files[files.chat(handle)] or "", decode)
end

-- The link: the bot whose folder is the box's home, however the two are spelled.
tick(0)
local bench = Bot.find(directory(), "c:\\BOXES\\homes\\bench\\", true)
check.truthy(bench, "the bot whose folder is the box's home is found")
check.same(
	{ (bench :: Bot.Entry).handle, (bench :: Bot.Entry).name, (bench :: Bot.Entry).role, (bench :: Bot.Entry).state },
	{ "bench", "Bench", "Looks after the box Bench", "idle" },
	"with its name, role and state as Bots lists them"
)
check.eq(Bot.find(directory(), ROOF, true), nil, "a home no bot works in has none")
local picked, was_picked = Bot.of(directory(), "bench", ROOF, true)
check.same({ picked and picked.handle, was_picked }, { "bench", true }, "a picked bot is the box's bot wherever its folder is")

-- The owner writes in the Boxes pane.
local said = 'Why did it drop off Wi-Fi?\nIt said "offline" at 08:12.'
local first = Bot.id(1000, 1)
world.files[files.wake(first)] = Bot.wake_text(first, "bench", said)
tick(2)
check.eq(world.files[files.wake(first)], nil, "Bots takes the wake file Boxes wrote")
local rows = chat("bench")
check.same({ rows[#rows].kind, rows[#rows].text }, { "owner", said }, "as the owner's own words in the conversation")

-- The bot asks, Boxes shows the question and answers it.
world.files["/data/told/q.json"] = serde.encode("json", {
	v = 1,
	handle = "bench",
	kind = "ask",
	id = "q1",
	text = "Keep it or reboot it?",
	choices = { "Keep it and wait", "Reboot" },
	at = world.now,
})
tick(2)
local asking = Bot.find(directory(), BENCH, true) :: Bot.Entry
check.truthy(asking.ask, "the directory carries the open question")
check.same(
	{ (asking.ask :: Bot.Ask).id, (asking.ask :: Bot.Ask).text, (asking.ask :: Bot.Ask).choices },
	{ "q1", "Keep it or reboot it?", { "Keep it and wait", "Reboot" } },
	"with its id, words and choices"
)
rows = chat("bench")
check.same({ rows[#rows].kind, rows[#rows].id, rows[#rows].choices }, { "ask", "q1", { "Keep it and wait", "Reboot" } }, "and so does the conversation")

local second = Bot.id(2000, 2)
world.files[files.wake(second)] = Bot.wake_text(second, "bench", "Keep it and wait", "q1")
tick(2)
check.eq(world.files[files.wake(second)], nil, "the answer is taken")
rows = chat("bench")
check.same({ rows[#rows].kind, rows[#rows].ask, rows[#rows].text }, { "answer", "q1", "Keep it and wait" }, "as the answer to that question")
check.eq((Bot.find(directory(), BENCH, true) :: Bot.Entry).ask, nil, "and the question no longer waits")

-- What the bot did.
local acts = Bot.activity(world.files[files.activity("bench")] or "", decode)
check.truthy(#acts >= 2, "the activity log reads as rows")
check.truthy(acts[1].at >= acts[#acts].at, "newest first")
local kinds: { [string]: boolean } = {}
for _, act in acts do
	kinds[act.kind] = true
	check.truthy(act.what ~= "" and act.text ~= "", "each with what happened in words")
end
check.truthy(kinds.ask and kinds.answer, "the question and its answer among them")

-- Boxes has Bots make a box's bot.
local roof = { id = "fa-0000bbbb", label = "Roof", aliases = { "outdoor unit" }, board = "mhi" }
local request = Bot.id(3000, 3)
world.files[files.request(request)] = Bot.create_text(roof, ROOF, "COM7")
tick(2)
check.eq(world.files[files.request(request)], nil, "Bots takes the request")
local made = Bot.answer(world.files[files.answer(request)] or "", decode)
check.same(made, { ok = true, handle = "roof" }, "and answers with the new bot's handle")
local roof_bot = Bot.find(directory(), ROOF, true)
check.truthy(roof_bot, "the new bot is the box's bot by its folder")
check.same(
	{ (roof_bot :: Bot.Entry).handle, (roof_bot :: Bot.Entry).name, (roof_bot :: Bot.Entry).role, (roof_bot :: Bot.Entry).problem },
	{ "roof", "Roof", "Looks after the box Roof", nil },
	"named after the box, with nothing to fix"
)

local refused = Bot.id(4000, 4)
world.files[files.request(refused)] = Bot.create_text(roof, "C:/boxes/homes/nowhere", nil)
tick(2)
local why = Bot.answer(world.files[files.answer(refused)] or "", decode)
check.truthy(why and why.ok == false and string.find(why.error or "", "nowhere", 1, true), "a home that is not there is refused in Bots' own words")

-- Each side's samples, read by the other side.
local sample = "boxes/tests/contract/"
local wake = fs.readFile(sample .. "wake.json")
world.files["/data/wake/sample.json"] = wake
tick(2)
check.eq(world.files["/data/wake/sample.json"], nil, "the wake sample Boxes keeps is a wake to Bots")
rows = chat("bench")
check.same({ rows[#rows].kind, rows[#rows].text }, { "owner", decode(wake).text }, "with its words whole")

local create = fs.readFile(sample .. "create.json")
world.dirs[decode(create).cwd] = true
world.files["/data/requests/sample.json"] = create
tick(2)
local sampled = Bot.answer(world.files["/data/answers/sample.json"] or "", decode)
check.truthy(sampled and sampled.ok and sampled.handle, "the create sample Boxes keeps makes a bot")

sample = "bots/tests/contract/"
local listed = Bot.directory(fs.readFile(sample .. "bots.json"), decode)
check.truthy(listed and #listed > 0, "the directory sample Bots keeps reads as a directory")
local with_ask, with_folder = 0, 0
for _, bot in listed :: { Bot.Entry } do
	check.truthy(bot.handle ~= "" and bot.state ~= "", "each bot with a handle and a state")
	with_ask += if bot.ask then 1 else 0
	with_folder += if bot.folder then 1 else 0
end
check.truthy(with_ask > 0 and with_folder > 0, "one of them asks, and they say where they work")

local function count(text: string): number
	local n = 0
	for _ in string.gmatch(text, "[^\r\n]+") do
		n += 1
	end
	return n
end

local KNOWN = { owner = true, bot = true, ask = true, answer = true, wake = true, routine = true }
local chat_sample = fs.readFile(sample .. "chat.jsonl")
local sampled_rows = Bot.chat(chat_sample, decode)
check.eq(#sampled_rows, count(chat_sample), "every line of the conversation sample is a row")
for _, row in sampled_rows do
	check.truthy(KNOWN[row.kind], `Boxes knows the kind {row.kind}`)
end
local activity_sample = fs.readFile(sample .. "activity.jsonl")
check.eq(#Bot.activity(activity_sample, decode), count(activity_sample), "and every line of the activity sample")
