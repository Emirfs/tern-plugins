--!strict
local check = require("./check")
local activity = require("../lib/activity")

local function entry(kind: string, text: string, more: { [string]: any }?): activity.Entry
	local e = { id = kind, when = "2026-12-22 10:15", key = "DEMO-142", kind = kind, text = text, by = "agent", undone = "", back = "Takes it back.", unconfirmed = false }
	for k, v in more or {} do
		(e :: any)[k] = v
	end
	return e
end

check.eq(activity.what(entry("comment", "\nBlock-level resume works.\nNext: power-cut test.")), "Comment: Block-level resume works.", "a comment shows its first line")
check.eq(activity.what(entry("move", "In Progress")), "Moved to In Progress", "a move names the new status")
check.eq(activity.what(entry("assign", "Dana Example")), "Assigned to Dana Example", "an assignment names the person")
check.eq(activity.what(entry("assign", "nobody")), "Left unassigned", "an unassignment")
check.eq(activity.what(entry("edit", 'summary "Resume the download", labels ota')), 'Edited summary "Resume the download", labels ota', "an edit lists what changed")

-- A long comment is cut between characters, never inside one.
local long = activity.what(entry("comment", string.rep("ğ", 200)))
check.eq(long, "Comment: " .. string.rep("ğ", 120) .. "…", "cut at 120 characters")
check.truthy(utf8.len(long), "still valid UTF-8")

check.eq(activity.who(entry("move", "x")), "an agent", "written by a tool call")
check.eq(activity.who(entry("move", "x", { by = "you" })), "you", "written from the board")

-- Undo is offered only for a write that stands and that the log knows how to take back.
local stands, undone, fixed = entry("move", "Done"), entry("move", "Done", { undone = "2026-12-22 10:20", back = "" }), entry("move", "Done", { back = "" })
check.eq(activity.undoable(stands), true, "a standing write")
check.eq(activity.undoable(undone), false, "an undone write is not undone twice")
check.eq(activity.undoable(fixed), false, "a write without an undo")
check.eq(activity.state(stands), "", "nothing to say about a standing write")
check.eq(activity.state(undone), "undone 2026-12-22 10:20", "when it was taken back")
check.eq(activity.state(fixed), "cannot be undone here", "why Undo is missing")

local ids = { "a", "b", "c" }
check.eq(activity.step(ids, "a", 1), "b", "down")
check.eq(activity.step(ids, "a", -1), "a", "up stops at the first row")
check.eq(activity.step(ids, "c", 1), "c", "down stops at the last row")
check.eq(activity.step(ids, "gone", 1), "a", "a selection that left the list restarts at the top")
check.eq(activity.step({}, nil, 1), nil, "an empty list selects nothing")

-- A write Jira never answered is flagged, and Undo stays on offer: it first checks whether the write arrived.
local unanswered = entry("edit", "summary", { unconfirmed = true })
check.eq(activity.state(unanswered), "unconfirmed: no reply from Jira", "the row says the reply never came")
-- A write logged a moment ago is on its way, not lost: it says so, and Undo waits for its answer.
local on_its_way = entry("move", "Done", { unconfirmed = true, sending = true })
check.eq(activity.state(on_its_way), "being sent", "a write still on its way")
check.eq(activity.undoable(on_its_way), false, "is not taken back before Jira answered")
check.eq(activity.undoable(unanswered), true, "one that never got an answer is")
check.eq(activity.undoable(unanswered), true, "and can still be taken back")
