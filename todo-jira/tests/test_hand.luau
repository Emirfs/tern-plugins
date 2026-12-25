--!strict
local check = require("./check")
local hand = require("../lib/hand")

-- The pane's link reaches the window half as the same card, and nothing else is taken for a handover.
check.eq(hand.parse(hand.link("DEMO-142")), "DEMO-142", "the link carries the card")
check.eq(hand.parse(hand.link("R2_D2-7")), "R2_D2-7", "a project key with digits and an underscore")
for _, url in { "https://example.atlassian.net/browse/DEMO-142", "tern-todo-jira:hand/demo-142", "tern-todo-jira:hand/DEMO-0",
	"tern-todo-jira:hand/DEMO-142/../x", "tern-todo-jira:undo/DEMO-142", "C:/notes/jira/DEMO-142.md" } do
	check.eq(hand.parse(url), nil, "not a handover: " .. url)
end

-- The folder is remembered for the card, and for the other cards of its Jira project.
local stored = hand.remember(nil, "DEMO-142", "C:/work/firmware")
stored = hand.remember(stored, "OPS-3", "~/ops")
check.eq(hand.last(stored, "DEMO-9"), "C:/work/firmware", "another card of the project gets its folder")
check.eq(hand.last(stored, "OPS-3"), "~/ops", "each project keeps its own")
check.eq(hand.last(stored, "NEW-1"), nil, "a project never handed over has none")
check.same(hand.folders(stored, "OPS-8"), { "~/ops", "C:/work/firmware" }, "the project's own folder is offered first")
check.same(hand.folders(stored, "NEW-1"), { "C:/work/firmware", "~/ops" }, "a new project is offered the known ones")
stored = hand.remember(stored, "DEMO-1", "C:/work/display")
check.eq(hand.last(stored, "DEMO-142"), "C:/work/firmware", "a card keeps its own folder when another card of its project got another")
check.eq(hand.last(stored, "DEMO-9"), "C:/work/display", "a new card gets the project's last one")
check.same(hand.folders(stored, "DEMO-142"), { "C:/work/firmware", "C:/work/display", "~/ops" }, "the card's, the project's, then the others")
stored = hand.remember(stored, "OPS-4", "c:\\work\\display\\")
check.same(hand.folders(stored, "DEMO-1"), { "C:/work/display", "C:/work/firmware", "~/ops" }, "a folder spelled two ways is offered once")
check.same(hand.folders({ DEMO = 7, [1] = "x", OPS = "" }, "DEMO-1"), {}, "a damaged setting offers nothing")

check.eq(hand.clean('  "C:\\work\\my firmware"  '), "C:\\work\\my firmware", "a pasted quoted path")
check.eq(hand.clean("   "), "", "only spaces is no folder")

-- A typed place is a GitHub project when it names one, else a folder.
for text, repo in {
	["acme/thermostat"] = "acme/thermostat", ["https://github.com/acme/thermostat"] = "acme/thermostat",
	["https://github.com/acme/thermostat.git"] = "acme/thermostat", ["github.com/acme/thermo.stat/tree/main?tab=readme"] = "acme/thermo.stat",
	["git@github.com:acme/thermostat.git"] = "acme/thermostat",
} do
	local folder, found = hand.typed(text)
	check.same({ folder, found }, { nil, repo } :: any, "a GitHub project: " .. text)
end
for _, text in { "C:/work/firmware", "C:\\work\\firmware", "~/ops", "/srv/ops", "./ops", "https://example.com/acme/thermostat", "acme/thermostat/src" } do
	local folder, found = hand.typed(text)
	check.eq(folder, text, "a folder: " .. text)
	check.eq(found, nil, "and no GitHub project: " .. text)
end
check.eq(hand.typed("  "), nil, "nothing typed is no place")

local places: hand.Places = {
	roots = { "C:/GitHub" },
	folders = {
		{ path = "C:/GitHub/tools/notes", name = "tools/notes", repo = "sam/notes" },
		{ path = "C:/GitHub/own/clock", name = "own/clock", repo = "sam/clock" },
		{ path = "C:/GitHub/own/lamp", name = "own/lamp", repo = "Sam/lamp" },
		{ path = "C:/GitHub/bench", name = "bench", repo = "" },
	},
}
-- A project that is here is worked on here; another is cloned beside its owner's.
check.eq(hand.here(places, "SAM/clock"), "C:/GitHub/own/clock", "GitHub names have no case")
check.eq(hand.here(places, "acme/clock"), nil, "another owner's project of the same name is another project")
check.eq(hand.clone_to(places, "sam/radio"), "C:/GitHub/own/radio", "beside most of the owner's clones")
check.eq(hand.clone_to(places, "acme/thermostat"), "C:/GitHub/acme/thermostat", "a new owner gets a folder under the root")
check.eq(hand.clone_to({ roots = {}, folders = {} }, "acme/thermostat"), "~/thermostat", "without a root, the home folder")

-- The picker: what was used before, the other folders, the GitHub projects not here yet, and any other place.
local repos: { hand.Repo } = {
	{ name = "sam/clock", about = "A clock", private = false }, { name = "acme/thermostat", about = "", private = true },
}
local function labels(rows: { hand.Row }): { string }
	local out = {}
	for i, row in rows do
		out[i] = row.label
	end
	return out
end
local rows = hand.rows({ DEMO = "c:/github/bench", OPS = "~/ops" }, "DEMO-1", places, repos, nil)
check.same(labels(rows), { "bench", "~/ops", "tools/notes", "own/clock", "own/lamp", "acme/thermostat", "Another folder or GitHub project…" },
	"each place once, the project's own folder first")
check.eq(rows[1].current, true, "the project's folder is marked")
check.eq(rows[4].detail, "sam/clock · C:/GitHub/own/clock", "a clone names its GitHub project and its folder")
check.same({ rows[6].repo, rows[6].folder }, { "acme/thermostat", nil } :: any, "a GitHub project is one to clone")
rows = hand.rows(nil, "DEMO-1", places, {}, "Not signed in to GitHub")
check.eq(rows[#rows - 1].why, "Not signed in to GitHub", "GitHub's silence is said, not hidden")
check.eq(rows[#rows].folder or rows[#rows].repo or rows[#rows].why, nil, "and another place can still be typed")
