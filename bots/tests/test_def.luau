--!strict
-- The definition file: version 2 as it validates, and version 1 files as they become version 2. The ten
-- version 1 definitions below have the shapes of the ones the plugin's first users wrote (their names and
-- texts are made up): the upgrade must keep every value of each.
local serde = require("@lune/serde")

local check = require("./check")
local Def = require("../lib/def")

local function no_problem(): string?
	return nil
end

local function spec_problem(spec: string): string?
	return if string.find(spec, "never", 1, true) then `"{spec}" is no time.` else nil
end

local LONG = string.rep("Look at every open pull request of the repository and say which one moved. ", 40)

-- Version 1 definitions, as the old plugin wrote them.
local OLD: { { [string]: any } } = {
	{
		handle = "pump-one",
		name = "Pump one",
		job = "Watch the first pump controller and work out what its frames mean.",
		instructions = "Write what you learn into the device's notebook.\nNever flash a board.",
		cwd = "C:\\work\\pumps\\one",
		model = "anthropic/claude-opus-5-5",
		enabled = true,
		paused = true,
		hours = "always",
		checks = {
			{ command = "python captures/analyze.py", quiet = "^since [^\\n]*: 0 change lines", every_minutes = 60 },
			{ command = 'python "C:\\tools\\boxes cli\\news.py" --device pump-one --since-last', every_minutes = 1 },
		},
		schedules = {},
	},
	{
		handle = "pump-two",
		name = "Pump two",
		job = "Watch the second pump controller.",
		instructions = "",
		cwd = "C:\\work\\pumps\\two",
		model = "anthropic/claude-opus-5-5",
		enabled = false,
		paused = true,
		hours = "always",
		checks = { { command = "python news.py --device pump-two", every_minutes = 1 } },
		schedules = {},
	},
	{
		handle = "home-review",
		name = "Home review",
		job = "Review what the on-call bot found in the home automation gateway.",
		instructions = "Answer in the owner's language.",
		cwd = "C:\\work\\home-gateway",
		model = "anthropic/claude-opus-5-5",
		enabled = true,
		paused = true,
		hours = "office",
		checks = { { command = "python duty/look.py", quiet = "^NONE", every_minutes = 1 } },
		schedules = {},
	},
	{
		handle = "home-duty",
		name = "Home duty",
		job = "Stand watch over the home automation gateway.",
		instructions = "",
		cwd = "C:\\work\\home-duty",
		model = "anthropic/claude-haiku-5-5",
		enabled = false,
		paused = true,
		hours = "office",
		checks = {},
		schedules = { { spec = "every 1 minutes" } },
	},
	{
		handle = "cooler",
		name = "Cooler",
		job = "Work out the protocol of the cooling unit's gateway.",
		instructions = "",
		cwd = "C:\\work\\cooler",
		model = "anthropic/claude-opus-5-5",
		enabled = false,
		paused = true,
		hours = "always",
		checks = { { command = "python news.py --device cooler --since-last", every_minutes = 1 } },
		schedules = {},
	},
	{
		handle = "test-board",
		name = "Test board",
		job = "Run the bench tests on the test board when its firmware changes.",
		instructions = "Say which test failed first.",
		cwd = "C:\\work\\test-board",
		model = "anthropic/claude-opus-5-5",
		enabled = true,
		paused = true,
		hours = "always",
		checks = { { command = "python news.py --device test-board --since-last", every_minutes = 1 } },
		schedules = {},
	},
	{
		handle = "follow-up-prs",
		name = "Follow the open pull requests of the main repository",
		job = "Follow the pull requests the owner asked about.",
		instructions = "",
		cwd = "C:\\work\\main",
		model = "anthropic/claude-sonnet-5-5",
		enabled = true,
		paused = true,
		hours = "always",
		checks = {},
		schedules = { { spec = "every 15 minutes", prompt = LONG } },
	},
	{
		handle = "pr-128",
		name = "Follow pull request 128",
		job = "Follow the pull requests the owner asked about.",
		instructions = "",
		cwd = "C:\\work\\main",
		enabled = false,
		paused = true,
		hours = "always",
		checks = {},
		schedules = { { spec = "every 15 minutes", prompt = LONG .. "Stop when it is merged." } },
	},
	{
		handle = "issue-1",
		name = "Follow issue 1",
		job = "Follow the pull requests the owner asked about.",
		instructions = "",
		cwd = "C:\\work\\meter",
		enabled = false,
		paused = true,
		hours = "always",
		checks = {},
		schedules = { { spec = "every 15 minutes", prompt = 'Read issue 1 again.\n\nSay "nothing new" when nothing moved.' } },
	},
	{
		handle = "pr-2",
		name = "Follow pull request 2",
		job = "Follow the pull requests the owner asked about.",
		instructions = "",
		cwd = "C:\\work\\meter",
		enabled = false,
		paused = true,
		hours = "always",
		checks = {},
		schedules = { { spec = "every 15 minutes", prompt = LONG } },
	},
}

local test_def = { OLD = OLD }

for _, old in OLD do
	local handle: string = old.handle
	local text = Def.encode(old)
	local raw = serde.decode("json", text)
	check.truthy(Def.is_v1(raw), `{handle} is a version 1 file`)
	local before, problem = Def.validate(raw, handle, no_problem)
	check.eq(problem, nil, `{handle} validates as it is`)

	local upgraded = Def.upgrade(raw)
	check.same(raw, serde.decode("json", text), `{handle}: upgrading leaves what was read alone`)
	check.eq(upgraded.version, 2, `{handle} becomes version 2`)
	check.eq(upgraded.checks, nil, `{handle} has no checks list any more`)
	check.eq(upgraded.schedules, nil, `{handle} has no schedules list any more`)
	for key, value in old do
		if key ~= "checks" and key ~= "schedules" then
			check.same(upgraded[key], value, `{handle} keeps its {key}`)
		end
	end
	check.eq(upgraded.paused, true, `{handle} stays paused`)
	check.eq(#upgraded.routines, #old.checks + #old.schedules, `{handle}: every check and schedule is a routine`)
	for i, was in old.checks :: { any } do
		local routine = upgraded.routines[i]
		check.eq(routine.id, `r{i}`, `{handle}: check {i} has an id`)
		check.same(routine.when, was, `{handle}: check {i} keeps its command, its pattern and its interval`)
		check.eq(routine.at, nil, `{handle}: check {i} starts on its command only`)
	end
	for i, was in old.schedules :: { any } do
		local routine = upgraded.routines[#old.checks + i]
		check.eq(routine.at, was.spec, `{handle}: schedule {i} keeps its time`)
		check.eq(routine.what, was.prompt or "", `{handle}: schedule {i} keeps its prompt, to the character`)
		check.eq(routine.does, "act", `{handle}: schedule {i} acts, as before`)
	end

	-- Written and read again, it is the same bot, with the same checks and schedules for the scheduler.
	local written = Def.encode(upgraded)
	local reread = serde.decode("json", written)
	check.truthy(not Def.is_v1(reread), `{handle}: the written file is no version 1 file`)
	local after, again = Def.validate(reread, handle, no_problem)
	check.eq(again, nil, `{handle} validates as version 2`)
	check.same(after, before, `{handle} is the same bot before and after`)
	check.eq(Def.encode(reread), written, `{handle}: writing it again changes nothing`)
	check.truthy(string.find(written, '^{\n\t"version": 2,\n\t"handle": "'), `{handle}: the file starts with its version`)
end

-- What the owner added to a file, at the top or inside a check, goes along.
do
	local upgraded = Def.upgrade({
		handle = "keeper",
		job = "Keep things.",
		cwd = "~",
		note = "mine",
		checks = { { command = "./look.sh", every_minutes = 5, label = "the look" } },
		schedules = { { spec = "daily 09:00", prompt = "Go.", owner = "me" } },
	})
	check.eq(upgraded.note, "mine", "a key the owner added stays")
	check.eq(upgraded.routines[1].label, "the look", "also inside a check")
	check.eq(upgraded.routines[2].owner, "me", "and inside a schedule")
end

-- Version 2: a routine starts at a time or on a check, never both, and says so when it is wrong.
do
	local function bot(routines: { any }): (Def.Bot?, string?)
		return Def.validate({ version = 2, handle = "keeper", job = "Keep things.", cwd = "~", routines = routines }, "keeper", spec_problem)
	end
	local valid, problem = bot({
		{ id = "brief", what = "Write the brief.", at = "weekdays 09:00", does = "tell" },
		{ id = "r2", when = { command = "./news.sh", every_minutes = 15, quiet = "^none" }, ["until"] = "the release is out", paused = true },
	})
	check.eq(problem, nil, "two routines validate")
	assert(valid)
	check.eq(valid.role, "", "a bot without a role has an empty one")
	check.eq(#valid.schedules, 1, "the one at a time is a schedule for the scheduler")
	check.eq(valid.schedules[1].spec, "weekdays 09:00", "with its time")
	check.eq(valid.schedules[1].prompt, "Write the brief.", "and its instruction")
	check.eq(valid.schedules[1].routine, 1, "that knows its routine")
	check.eq(#valid.checks, 1, "the one on a command is a check")
	check.eq(valid.checks[1].every_minutes, 15, "with its interval")
	check.eq(valid.checks[1].paused, true, "paused as its routine is")
	check.eq(valid.routines[2].does, "act", "a routine acts unless it says tell")
	check.eq(valid.routines[2].until_, "the release is out", "and keeps what ends it")
	check.eq(valid.routines[2].what, "", "a routine on a command may leave the instruction out")

	local cases: { { any } } = {
		{ { { id = "r1", what = "x" } }, 'needs either "at" (a time) or "when"' },
		{ { { id = "r1", at = "daily 09:00", when = { command = "x", every_minutes = 1 } } }, "not both" },
		{ { { id = "r1", at = "never o'clock" } }, "routines[1].at:" },
		{ { { id = "r1", when = { command = " ", every_minutes = 1 } } }, "routines[1].when.command" },
		{ { { id = "r1", when = { command = "x", every_minutes = 0 } } }, "routines[1].when.every_minutes" },
		{ { { id = "r1", at = "daily 09:00", does = "watch" } }, 'routines[1].does is "act" or "tell"' },
		{ { { id = "R 1", at = "daily 09:00" } }, "routines[1].id" },
		{ { { id = "r1", at = "daily 09:00" }, { id = "r1", at = "daily 10:00" } }, "each needs its own" },
		{ { "daily 09:00" }, "routines[1] must be an object" },
	}
	for _, case in cases do
		local none, why = bot(case[1])
		check.eq(none, nil, `a wrong routine does not validate ({case[2]})`)
		check.truthy(why and string.find(why, case[2], 1, true), `and says why: {case[2]} (got {tostring(why)})`)
	end
	local _, version = Def.validate({ version = 3, handle = "keeper", job = "x", cwd = "~" }, "keeper", no_problem)
	check.truthy(version and string.find(version, '"version" is 3', 1, true), "a version from the future is refused, not guessed at")
end

-- A routine written back says what it holds and nothing more.
do
	local bot = Def.validate({
		version = 2,
		handle = "keeper",
		job = "Keep things.",
		cwd = "~",
		routines = { { id = "r1", what = "Look.", when = { command = "./x", every_minutes = 5 }, does = "tell", paused = false } },
	}, "keeper", no_problem)
	assert(bot)
	check.same(
		Def.routine_json(bot.routines[1]),
		{ id = "r1", what = "Look.", does = "tell", when = { command = "./x", every_minutes = 5 } },
		"no until and no paused where there is none"
	)
	check.eq(Def.fresh_id({ { id = "r1" }, { id = "r3" } }), "r4", "a new routine gets an id no other has")
	check.eq(Def.fresh_id({ { id = "r1" }, { id = "r3" }, { id = "x" } }), "r4", "whatever the others are called")
	check.eq(Def.slug("Morning Brief!"), "morning-brief", "a handle is made from a name")
	check.eq(Def.slug("  "), "", "or not, when the name has nothing to keep")
end

return test_def
