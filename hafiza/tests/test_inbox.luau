--!strict
-- Inbox rows from what `inbox.py list` answers.
local check = require("./check")
local Inbox = require("../lib/inbox")

local LIST: any = {
	{ file = "inbox/20260102-101500-jira-task-1-summary.md", target = "jira/TASK-1", kind = "summary", source = "commit:abc123",
		why = "tests passed", text = "Recovery done.", when = "2026-01-02 10:15" },
	{ file = "inbox/20260102-111500-projects-clock-rule.md", target = "projects/clock", kind = "rule", source = "session:s1",
		why = "asked twice", text = "Always run the bench first.", when = "2026-01-02 11:15" },
	{ target = "jira/TASK-2", kind = "open" }, -- no file: cannot be accepted or rejected, so it is not listed
	{ file = "inbox/20260102-121500-x-custom.md", kind = "custom" },
}

do
	local items = Inbox.items(LIST)
	check.eq(#items, 3, "entries without a file are dropped")
	local rows = Inbox.rows(items)
	check.same(rows[1], {
		id = "inbox/20260102-101500-jira-task-1-summary.md", when = "2026-01-02 10:15", target = "jira/TASK-1",
		kind = "summary", tone = "accent", text = "Recovery done.",
	}, "a row carries the file as its id")
	check.eq(rows[2].kind, "rule idea", "rule proposals are labelled as ideas")
	check.eq(rows[2].tone, "warning", "and toned as a warning")
	check.same(rows[3], { id = "inbox/20260102-121500-x-custom.md", when = "", target = "", kind = "custom", tone = "accent", text = "" },
		"an unknown kind keeps its name; missing fields are blank")
	check.same(Inbox.items("junk"), {}, "an answer that is no list has no items")

	check.eq(Inbox.keep(items, items[2].file), items[2].file, "a pending selection is kept")
	check.eq(Inbox.keep(items, "inbox/accepted.md"), items[1].file, "a handled selection falls to the first proposal")
	check.eq(Inbox.keep({}, "inbox/accepted.md"), nil, "an empty inbox selects nothing")
	check.eq(Inbox.target_file("D:/vault", items[1]), "D:/vault/jira/TASK-1.md", "the note a proposal changes")
end
