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

-- The folder is remembered per Jira project, not per card.
local stored = hand.remember(nil, "DEMO-142", "C:/work/firmware")
stored = hand.remember(stored, "OPS-3", "~/ops")
check.eq(hand.last(stored, "DEMO-9"), "C:/work/firmware", "another card of the project gets its folder")
check.eq(hand.last(stored, "OPS-3"), "~/ops", "each project keeps its own")
check.eq(hand.last(stored, "NEW-1"), nil, "a project never handed over has none")
check.same(hand.folders(stored, "OPS-8"), { "~/ops", "C:/work/firmware" }, "the project's own folder is offered first")
check.same(hand.folders(stored, "NEW-1"), { "C:/work/firmware", "~/ops" }, "a new project is offered the known ones")
stored = hand.remember(stored, "DEMO-1", "~/ops")
check.same(hand.folders(stored, "DEMO-1"), { "~/ops" }, "a folder two projects share is offered once")
check.same(hand.folders({ DEMO = 7, [1] = "x", OPS = "" }, "DEMO-1"), {}, "a damaged setting offers nothing")

check.eq(hand.clean('  "C:\\work\\my firmware"  '), "C:\\work\\my firmware", "a pasted quoted path")
check.eq(hand.clean("   "), "", "only spaces is no folder")
