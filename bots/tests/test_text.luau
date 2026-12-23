--!strict
-- The command line that starts a bot's agent, and the definition file as it is written back.
local serde = require("@lune/serde")

local check = require("./check")
local Def = require("../lib/def")
local Text = require("../lib/text")

local function bot(fields: { [string]: any }): Def.Bot
	local raw: { [string]: any } = { handle = "keeper", job = "Keep things.", cwd = "C:\\work" }
	for key, value in fields do
		raw[key] = value
	end
	local valid, problem = Def.validate(raw, "keeper", function(): string?
		return nil
	end)
	if not valid then
		error(problem)
	end
	return valid
end

-- A data folder under a user name with a space must still be one argument.
local brief = "C:\\Users\\Jane Doe\\AppData\\Local\\Tern\\plugin-data\\bots\\bots\\keeper\\BRIEF.md"
local session = "C:\\Users\\Jane Doe\\.omp\\agent\\sessions\\--work--\\2026-01-05.jsonl"
local command, prompt = Text.launch(bot({}), "[Routine] Go", "the brief\n", brief, session)
check.eq(
	command,
	'omp --resume "C:/Users/Jane Doe/.omp/agent/sessions/--work--/2026-01-05.jsonl" --append-system-prompt "C:/Users/Jane Doe/AppData/Local/Tern/plugin-data/bots/bots/keeper/BRIEF.md"',
	"paths with a space are quoted, Windows paths go with forward slashes"
)
check.eq(prompt, "[Routine] Go", "omp's first prompt is the wake alone")

-- The owner's own omp command keeps its flags and still resumes.
command = Text.launch(bot({ command = "omp --auto-approve --profile work" }), "x", "b", "/data/BRIEF.md", "/s/one.jsonl")
check.eq(command, "omp --auto-approve --profile work --resume /s/one.jsonl --append-system-prompt /data/BRIEF.md", "flags of the owner's omp command stay")
check.eq(Text.is_omp('"C:\\Program Files\\omp\\omp.exe" --auto-approve'), true, "a quoted full path to omp is omp")
check.eq(Text.is_omp("ompx"), false, "a program that only starts like omp is not")

-- A bot whose folder is the home folder: omp is told so, or it would move to a temporary folder.
local home = "C:\\Users\\Jane Doe"
for cwd, at_home in
	{
		["~"] = true,
		["~/"] = true,
		["C:/Users/Jane Doe"] = true,
		["c:\\users\\jane doe\\"] = true,
		["~/work"] = false,
		["C:\\Users\\Jane Doe\\work"] = false,
		["C:\\work"] = false,
	} :: { [string]: boolean }
do
	command = Text.launch(bot({ cwd = cwd }), "x", "b", "/data/BRIEF.md", nil, home)
	check.eq(
		command,
		if at_home then "omp --allow-home --append-system-prompt /data/BRIEF.md" else "omp --append-system-prompt /data/BRIEF.md",
		`a bot in {cwd} {if at_home then "runs in the home folder" else "gets no home flag"}`
	)
end
command = Text.launch(bot({ cwd = "~", command = "claude" }), "x", "b", "/data/BRIEF.md", nil, home)
check.eq(command, "claude", "another agent is not given omp's home flag")

-- Another agent takes no omp flags.
command, prompt = Text.launch(bot({ command = "claude --model sonnet" }), "[Routine] Go", "the brief\n", brief, session)
check.eq(command, "claude --model sonnet", "another agent's command is not given omp's flags")
check.eq(prompt, "the brief\n\n[Routine] Go", "it reads the brief before the wake")

-- Cutting text never leaves half a character behind.
check.eq(Text.cut("aé", 2), "a", "a cut does not split a UTF-8 character")
check.eq(Text.clip("one\n  two\tthree", 8), "one two…", "a clip is one line with an ellipsis")

-- A definition written back keeps its meaning, its readable order and what the owner added.
local raw = {
	schedules = { { prompt = 'Say "hi"\nand go.', spec = "daily 09:00" } },
	checks = {},
	paused = false,
	job = "Keep things.",
	cwd = "C:\\work",
	handle = "keeper",
	extra = { nested = { 1, 2 } },
	name = "Keeper",
}
local written = Def.encode(raw)
check.same(serde.decode("json", written), raw, "an encoded definition decodes to the same values")
local order: { number } = {}
for _, key in { "handle", "name", "job", "cwd", "paused", "checks", "schedules", "extra" } do
	table.insert(order, (string.find(written, `"{key}":`, 1, true)) :: number)
end
local sorted = table.clone(order)
table.sort(sorted)
check.same(order, sorted, "keys are written in the order a person reads them, the owner's own last")
check.truthy(string.find(written, '"checks": []', 1, true), "an empty list stays a list")
check.truthy(string.find(written, '{\n\t\t\t"spec": "daily 09:00",\n\t\t\t"prompt":', 1, true), "a schedule says when before what")

-- What a new bot's file holds is a valid definition, whichever starting point it comes from.
for _, start in Def.STARTS do
	local routine: { [string]: any }? = if start.routine then table.clone(start.routine) else nil
	if routine and routine.when then
		routine.when = { command = "./news.sh", every_minutes = 15 }
	end
	local template = Def.template({
		handle = "site-watch",
		name = "Site watch",
		role = start.role,
		job = if start.job ~= "" then start.job else "Watch the site.",
		cwd = "~/sites",
		routine = routine,
	})
	local valid, problem = Def.validate(serde.decode("json", Def.encode(template)), "site-watch", function(): string?
		return nil
	end)
	check.eq(problem, nil, `the bot made from "{start.label}" validates`)
	check.eq(valid and valid.enabled, true, "and is on")
	check.eq(valid and #valid.routines, if start.routine then 1 else 0, "with the routine its starting point brings")
end
