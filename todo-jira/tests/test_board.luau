--!strict
local check = require("./check")
local Board = require("../lib/board")

local function issue(key: string, status: string, more: { [string]: any }?): Board.Issue
	local i = {
		key = key, id = "1", title = "Card " .. key, lane = "Todo", status = status, status_name = "Status " .. status,
		category = "new", due = "", updated = "2026-12-20 10:00", created = "", resolved = "", url = "", description = "",
		comments = {}, type = "Task", subtask = false, priority = "Medium", labels = {}, project = "DEMO",
		project_name = "Demo", parent = nil, reporter = "", assignee = "Sam Owner",
	}
	for k, v in more or {} do
		(i :: any)[k] = v
	end
	return i
end

local view: Board.View = {
	projects = { { key = "DEMO", name = "Demo" } }, project = "DEMO", agile = true, boards = {}, board = nil, sprints = {},
	columns = { { name = "To Do", statuses = { "1" } }, { name = "Doing", statuses = { "3", "4" } }, { name = "Review", statuses = { "5" } }, { name = "Done", statuses = { "9" } } },
	keys = { "DEMO-3", "DEMO-1", "DEMO-2", "DEMO-4", "DEMO-9", "DEMO-7" },
	backlog = { "DEMO-5", "DEMO-6" },
}
local by = Board.index({
	issue("DEMO-1", "1", { title = "Show the firmware version", labels = { "display" } }),
	issue("DEMO-2", "3", { title = "Retry the download", type = "Story" }),
	issue("DEMO-3", "1"),
	issue("DEMO-4", "4", { title = "Reconnect loop", type = "Bug" }),
	issue("DEMO-5", "1", { title = "Factory reset" }),
	issue("DEMO-6", "1", { title = "Provisioning spike" }),
	issue("DEMO-7", "77"),
	issue("DEMO-9", "9"),
})

local function keys(placed: { Board.Placed }): { { string } }
	local out = {}
	for i, into in placed do
		out[i] = {}
		for _, card in into.issues do
			table.insert(out[i], card.key)
		end
	end
	return out
end

-- Every column in the board's order, each issue under the column that holds its status, in the board's order.
local placed = Board.place(view, by, {}, "")
check.same(keys(placed), { { "DEMO-3", "DEMO-1" }, { "DEMO-2", "DEMO-4" }, {}, { "DEMO-9" } }, "issues by column; a status no column holds is off the board")

-- An issue on its way stands in the column it is going to; one whose column is not known waits where it is.
check.same(keys(Board.place(view, by, { ["DEMO-1"] = "Review", ["DEMO-2"] = "" }, "")),
	{ { "DEMO-3" }, { "DEMO-2", "DEMO-4" }, { "DEMO-1" }, { "DEMO-9" } }, "a moving card is drawn where it goes")

-- A filter keeps the issues that hold every word, in the key, the summary, a label, the type or the status.
check.same(keys(Board.place(view, by, {}, "DISPLAY")), { { "DEMO-1" }, {}, {}, {} }, "a label, whatever the case")
check.same(keys(Board.place(view, by, {}, "bug loop")), { {}, { "DEMO-4" }, {}, {} }, "every word must be there")
check.same(keys(Board.place(view, by, {}, "demo-9")), { {}, {}, {}, { "DEMO-9" } }, "the key")
check.eq(#Board.backlog(view, by, ""), 2, "the backlog is beside the board, never in it")
check.eq(Board.backlog(view, by, "spike")[1].key, "DEMO-6", "and is filtered the same way")

-- Arrow keys: up and down stay in the column, sideways skips an empty column and keeps the row when it can.
check.eq(Board.step(placed, nil, 0, 0), "DEMO-3", "nothing selected: the first card")
check.eq(Board.step(placed, "DEMO-3", 0, 1), "DEMO-1", "down")
check.eq(Board.step(placed, "DEMO-1", 0, 1), "DEMO-1", "down at the end stays")
check.eq(Board.step(placed, "DEMO-1", 1, 0), "DEMO-4", "right keeps the row")
check.eq(Board.step(placed, "DEMO-4", 1, 0), "DEMO-9", "right over the empty column, to its last card")
check.eq(Board.step(placed, "DEMO-9", 1, 0), "DEMO-9", "right at the edge stays")
check.eq(Board.step(placed, "DEMO-9", -1, 0), "DEMO-2", "left over the empty column")
check.eq(Board.step(placed, "DEMO-5", 0, 1), "DEMO-3", "a card that is not on the board: the first card")
check.eq(Board.step({}, nil, 0, 1), nil, "an empty board has nothing to select")

-- A move by key goes to the column beside, empty or not.
check.eq((Board.beside(placed, "DEMO-4", 1) :: Board.Column).name, "Review", "the empty column on the right")
check.eq((Board.beside(placed, "DEMO-4", -1) :: Board.Column).name, "To Do", "the column on the left")
check.eq(Board.beside(placed, "DEMO-9", 1), nil, "nothing beyond the last column")
check.eq(Board.beside(placed, "DEMO-5", 1), nil, "nor for a card that is not on the board")

-- A drop names the column by its node, wherever in it the card was dropped, and the card by the end of its id.
check.same({ Board.dropped("main.board.columns.c3", "main.board.columns.c1.cards.DEMO-1") }, { 3, "DEMO-1" }, "on the column")
check.same({ Board.dropped("main.board.columns.c2.cards.DEMO-4", "main.board.columns.c1.cards.DEMO-1") }, { 2, "DEMO-1" }, "on a card in it")
check.same({ Board.dropped("main.board.columns.c12.cards", "main.board.columns.c1.cards.DEMO-1") }, { 12, "DEMO-1" }, "on its cards, two digits")
check.eq((Board.dropped("main.head", "main.board.columns.c1.cards.DEMO-1")), nil, "a drop elsewhere names no column")

-- Marks.
check.same({ Board.type_mark("Bug", false) }, { "bug", "error" }, "a bug")
check.same({ Board.type_mark("Story", false) }, { "note", "success" }, "a story")
check.same({ Board.type_mark("Epic", false) }, { "bolt", "pending" }, "an epic")
check.same({ Board.type_mark("Alt görev", true) }, { "corner-down-right", "info" }, "a sub-task by Jira's flag, whatever its name")
check.same({ Board.type_mark("Görev", false) }, { "check", "info" }, "anything else is a task")
check.same({ Board.priority_mark("Highest") }, { "arrow-up", "error" }, "highest")
check.same({ Board.priority_mark("Low") }, { "arrow-down", "info" }, "low")
check.eq((Board.priority_mark("Medium")), nil, "the middle priority is not marked")
check.eq((Board.priority_mark("")), nil, "nor is none")

-- Dates.
check.eq(Board.days("2026-12-22", "2026-12-24"), 2, "days ahead")
check.eq(Board.days("2026-12-22", "2027-01-08"), 17, "over a year's end")
check.eq(Board.days("2028-02-28", "2028-03-01"), 2, "over a leap day")
check.eq(Board.days("2026-12-22 10:00", "2026-12-20"), -2, "days back, with a time after the date")
check.eq(Board.days("soon", "2026-12-20"), nil, "no date")
check.eq(Board.short_date("2026-12-24", "2026-12-22"), "24 Dec", "this year")
check.eq(Board.short_date("2027-01-08", "2026-12-22"), "8 Jan 2027", "another year says so")
check.eq(Board.short_date("soon"), "soon", "text that is no date stays")
check.same({ Board.due(issue("D-1", "1", { due = "2026-12-21" }), "2026-12-22") }, { "21 Dec", "error" }, "past due")
check.same({ Board.due(issue("D-1", "1", { due = "2026-12-24" }), "2026-12-22") }, { "24 Dec", "warning" }, "due in two days")
check.same({ Board.due(issue("D-1", "1", { due = "2026-12-30" }), "2026-12-22") }, { "30 Dec", "muted" }, "due later")
check.same({ Board.due(issue("D-1", "9", { due = "2026-12-01", category = "done" }), "2026-12-22") }, { "1 Dec", "muted" }, "a finished issue's date is only a fact")
check.eq((Board.due(issue("D-1", "1"), "2026-12-22")), nil, "no due date, no mark")
check.eq(Board.sprint_line({ id = 1, name = "Sprint 12", start = "2026-12-14", ["end"] = "2026-12-28" }, "2026-12-22"), "14 Dec – 28 Dec · 6 days left", "a running sprint")
check.eq(Board.sprint_line({ id = 1, name = "Sprint 12", start = "2026-12-14", ["end"] = "2026-12-22" }, "2026-12-22"), "14 Dec – 22 Dec · ends today", "its last day")
check.eq(Board.sprint_line({ id = 1, name = "Sprint 12", start = "", ["end"] = "" }, "2026-12-22"), "", "a sprint without dates says nothing more")
