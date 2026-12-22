--!strict
-- The `board` block end to end against a stand-in runtime: what the pane shows, and what it asks of the backend
-- and of the window half.
local check = require("./check")
local stub = require("./host_stub")

local CARDS = {
	{ key = "DEMO-142", title = "Retry the OTA download", lane = "Doing", status_name = "In Progress", updated = "2026-12-20 10:00",
		url = "https://example.atlassian.net/browse/DEMO-142", description = "", comments = {} },
	{ key = "DEMO-137", title = "Show the firmware version", lane = "Todo", status_name = "To Do", updated = "2026-12-19 10:00",
		url = "https://example.atlassian.net/browse/DEMO-137", description = "", comments = {} },
}
local LOG = {
	{ id = "e4", when = "2026-12-22 11:00", key = "DEMO-137", kind = "edit", text = 'summary "Show the version"', by = "agent", undone = "",
		unconfirmed = true, back = 'Jira never answered this write: Undo first checks whether it arrived. Puts back on DEMO-137: summary "Show the firmware version".' },
	{ id = "e3", when = "2026-12-22 10:15", key = "DEMO-142", kind = "move", text = "Resolved", by = "agent", undone = "",
		unconfirmed = false, back = 'Moves DEMO-142 back to "In Progress", through a transition Jira offers now.' },
	{ id = "e2", when = "2026-12-22 09:40", key = "DEMO-137", kind = "comment", text = "Bench test passed.", by = "you", undone = "",
		unconfirmed = false, back = "Deletes the comment this posted on DEMO-137, unless it was edited since. Nothing else on the card changes." },
	{ id = "e1", when = "2026-12-21 16:05", key = "DEMO-142", kind = "assign", text = "Dana Example", by = "agent",
		undone = "2026-12-21 16:20", unconfirmed = false, back = "" },
}
local CHANGED = "DEMO-142 was changed in Jira since this write; change it there."

local function key(name: string): any
	return { name = name, text = if #name == 1 then name else nil, ctrl = false, alt = false, shift = false, meta = false }
end

local h = stub.host("todo-jira")
local board = h.blocks.board
local state = board.init(h.cx, {}, nil)
h.answer("overview", { data = CARDS })
h.answer("activity", { data = LOG })

-- Cards view: every row offers the handover. It goes out as a link with the card's key through the cx the click
-- came with, naming no window: that cx acts in the window that sent the event, and only there.
local rows = stub.rows(board.view(state, h.cx).main)
check.eq(#rows, 2, "both open cards are listed")
check.eq(rows[1].menu[1], "Hand to agent", "the row menu starts with the handover")
board.event(state, { ev = "action", act = "Hand to agent", item = "DEMO-137", window = "w2" }, h.sender)
check.same(h.opened, { { target = "tern-todo-jira:hand/DEMO-137", from = "sender" } }, "one open, in the sending window only")
board.key(state, key("h"), h.sender)
check.same(h.opened[2], { target = "tern-todo-jira:hand/DEMO-142", from = "sender" }, "h hands over the selected card the same way")
board.event(state, { ev = "activate", item = "DEMO-137", window = "w2" }, h.sender)
check.same(h.opened[3], { target = "https://example.atlassian.net/browse/DEMO-137", from = "sender" }, "so does Open in Jira")
check.eq(#h.procs, 0, "handing over runs no backend operation in the pane")

-- Activity view: newest first, with who wrote and whether it still stands.
check.eq(board.key(state, key("a"), h.sender), true, "a switches the view")
h.answer("activity", { data = LOG })
local view = board.view(state, h.cx)
rows = stub.rows(view.main)
check.same({ rows[1].id, rows[2].id, rows[3].id, rows[4].id }, { "e4", "e3", "e2", "e1" }, "the log's order is kept: newest first")
check.eq(rows[1].text, '2026-12-22 11:00\nDEMO-137\nEdited summary "Show the version"\nan agent\nunconfirmed: no reply from Jira', "a write Jira never answered is shown as such")
check.eq(rows[2].text, "2026-12-22 10:15\nDEMO-142\nMoved to Resolved\nan agent\n", "when, card, what, by, and no note while it stands")
check.eq(rows[3].text, "2026-12-22 09:40\nDEMO-137\nComment: Bench test passed.\nyou\n", "a write from the board is yours")
check.eq(rows[4].text, "2026-12-21 16:05\nDEMO-142\nAssigned to Dana Example\nan agent\nundone 2026-12-21 16:20", "an undone write says so")
check.same(rows[2].menu, { "Undo", "Open in Jira" }, "a standing write offers Undo")
check.same(rows[4].menu, { "Open in Jira" }, "an undone write does not")
check.eq(view.layer, nil, "no question before Undo is asked")

-- Undo asks first and shows what will change; nothing is sent until the answer.
board.event(state, { ev = "select", item = "e3" }, h.sender)
board.key(state, key("u"), h.sender)
view = board.view(state, h.cx)
local question = stub.text(view.layer)
check.truthy(string.find(question, "Undo this write to DEMO-142?", 1, true), "the question names the card")
check.truthy(string.find(question, 'Moves DEMO-142 back to "In Progress"', 1, true), "and says what will change")
check.eq(#h.procs, 0, "asking sends nothing")

-- Escape keeps the write.
board.key(state, key("escape"), h.sender)
check.eq(board.view(state, h.cx).layer, nil, "escape closes the question")
check.eq(#h.procs, 0, "and sends nothing")

-- Enter takes it back once, however often it is pressed while Jira answers.
board.key(state, key("u"), h.sender)
board.key(state, key("enter"), h.sender)
board.key(state, key("enter"), h.sender)
board.event(state, { ev = "action", act = "confirm" }, h.sender)
check.eq(h.pending("undo"), 1, "one undo is sent")
board.key(state, key("escape"), h.sender)
check.truthy(board.view(state, h.cx).layer, "the question stays up while the undo runs")
local sent = h.answer("undo", { data = { text = 'Moved DEMO-142 back to "In Progress".' } })
check.eq(sent.id, "e3", "for the selected write")
check.eq(h.toasts[#h.toasts].text, 'Moved DEMO-142 back to "In Progress".', "the result is told")
check.eq(board.view(state, h.cx).layer, nil, "the question is gone")
check.eq(h.pending("activity"), 1, "the log is read again")
check.eq(h.pending("overview"), 1, "and the cards, whose state changed in Jira")
h.answer("overview", { data = CARDS })
h.answer("activity", { data = LOG })

-- A refusal (the card changed in Jira since the write) is shown in the question itself, in the backend's words;
-- nothing more can be sent from it.
local toasts = #h.toasts
board.event(state, { ev = "action", act = "Undo", item = "e3" }, h.sender)
board.event(state, { ev = "action", act = "confirm" }, h.sender)
check.eq(h.answer("undo", { error = CHANGED }).id, "e3", "the row the menu was opened on")
local refused = stub.text(board.view(state, h.cx).layer)
check.truthy(string.find(refused, CHANGED, 1, true), "the question shows why the write was not taken back")
check.truthy(string.find(refused, "The write to DEMO-142 was not taken back", 1, true), "under a head that says so")
check.eq(string.find(refused, "Undo in Jira", 1, true), nil, "and offers no second try")
check.eq(#h.toasts, toasts, "no toast repeats it")
check.eq(h.pending("overview"), 0, "the cards are not read again after a refusal")
h.answer("activity", { data = LOG })
board.key(state, key("enter"), h.sender)
check.eq(board.view(state, h.cx).layer, nil, "enter closes the refusal")
check.eq(h.pending("undo"), 0, "without sending the undo again")
board.key(state, key("u"), h.sender)
check.truthy(string.find(stub.text(board.view(state, h.cx).layer), "Undo this write to DEMO-142?", 1, true), "asking again starts from the question")
board.key(state, key("escape"), h.sender)

-- A write that was already taken back is not asked about again.
board.event(state, { ev = "select", item = "e1" }, h.sender)
board.key(state, key("u"), h.sender)
check.eq(board.view(state, h.cx).layer, nil, "no question for an undone write")
check.eq(h.toasts[#h.toasts].text, "This was already taken back.", "it says why")
check.eq(#h.procs, 0, "and nothing is sent")

-- The window half's pane commands switch the one pane they focused, to either view.
board.key(state, key("a"), h.sender)
local other = board.init(h.pane(2), {}, nil)
h.answer("overview", { data = CARDS })
h.answer("activity", { data = LOG })
check.eq(h.hooks.message({ data = { op = "show", view = "activity", pane = 2 } }, h.cx), true, "the Activity command is answered")
check.eq(#stub.rows(board.view(other, h.cx).main), 4, "the pane it names shows the activity")
check.eq(#stub.rows(board.view(state, h.cx).main), 2, "the other pane stays on its cards")
check.eq(h.pending("activity"), 1, "and only the named pane reads the log")
h.answer("activity", { data = LOG })
check.eq(h.hooks.message({ data = { op = "show", view = "cards", pane = 2 } }, h.cx), true, "the Jira pane command is answered")
check.eq(#stub.rows(board.view(other, h.cx).main), 2, "and brings that pane back to its cards")

-- A write from the board makes every open pane read again; a closed pane hears nothing more.
check.eq(h.hooks.message({ data = { op = "changed" } }, h.cx), true, "a write from the board is answered")
check.eq(h.pending("activity") + h.pending("overview"), 4, "both panes read both views again")
check.eq(h.hooks.message({ data = { op = "something else" } }, h.cx), nil, "an unknown message is left to other hooks")
for _ = 1, 2 do
	h.answer("overview", { data = CARDS })
	h.answer("activity", { data = LOG })
end
board.unmount(other, h.cx)
h.hooks.message({ data = { op = "changed" } }, h.cx)
check.eq(#h.procs, 2, "only the open pane reads again")
h.answer("overview", { data = CARDS })
h.answer("activity", { data = LOG })

-- A pane opened by the Activity command starts in that view.
local third = board.init(h.pane(3), { "activity" }, nil)
check.truthy(string.find(stub.text(board.view(third, h.cx).main), "writes to Jira", 1, true), "it is the activity view")
