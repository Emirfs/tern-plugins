--!strict
-- The `board` block end to end against a stand-in runtime: what the pane shows, and what it asks of the backend
-- and of the window half.
local check = require("./check")
local stub = require("./host_stub")

local function issue(key: string, title: string, status: string, name: string, more: { [string]: any }?): any
	local i: { [string]: any } = {
		key = key, id = "1" .. string.match(key, "%d+$") :: string, title = title, lane = "Todo", status = status, status_name = name,
		category = if status == "9" then "done" else "new", due = "", updated = "2026-12-20 10:00", created = "2026-11-30 09:00",
		resolved = "", url = "https://example.atlassian.net/browse/" .. key, description = "", comments = {}, type = "Task",
		subtask = false, priority = "Medium", labels = {}, project = "DEMO", project_name = "Thermostat firmware",
		reporter = "Dana Example", assignee = "Sam Owner", note = "C:/vault/jira/" .. key .. ".md",
	}
	for k, v in more or {} do
		i[k] = v
	end
	return i
end

local function data(): any
	return {
		site = "https://example.atlassian.net",
		me = "Sam Owner",
		issues = {
			issue("DEMO-142", "Retry the OTA download", "3", "In Progress", {
				description = "The download stops for good when the link drops once.",
				labels = { "ota" }, type = "Story", parent = { key = "DEMO-100", title = "Over-the-air updates" },
				comments = {
					{ id = "41", author = "Dana Example", mine = false, created = "2026-12-17 09:12", edited = false, text = "Use the bench router.", url = "u" },
					{ id = "42", author = "Sam Owner", mine = true, created = "2026-12-19 16:40", edited = false, text = "Retry works on the bench.", url = "u" },
				},
			}),
			issue("DEMO-137", "Show the firmware version", "1", "To Do", { labels = { "display" } }),
			issue("DEMO-151", "Wi-Fi reconnect loop", "3", "In Progress", { type = "Bug", priority = "Highest" }),
			issue("DEMO-120", "Bench test", "9", "Done"),
			issue("DEMO-160", "Factory reset from the menu", "1", "To Do"),
			issue("OPS-12", "Renew the certificate", "1", "To Do", { project = "OPS", project_name = "Operations" }),
		},
		board = {
			projects = { { key = "DEMO", name = "Thermostat firmware" }, { key = "OPS", name = "Operations" } },
			project = "DEMO", agile = true, boards = { { id = 7, name = "DEMO board", type = "scrum" } },
			board = { id = 7, name = "DEMO board", type = "scrum" },
			sprints = { { id = 31, name = "Sprint 12", start = "2026-12-14", ["end"] = "2026-12-28" } },
			columns = {
				{ name = "To Do", statuses = { "1" } }, { name = "In Progress", statuses = { "3" } },
				{ name = "In Review", statuses = { "5" } }, { name = "Done", statuses = { "9" } },
			},
			keys = { "DEMO-151", "DEMO-142", "DEMO-137", "DEMO-120" },
			backlog = { "DEMO-160" },
		},
	}
end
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
local OFFERED = {
	{ id = "21", name = "Send to review", to = "In Review", status = "5", category = "indeterminate" },
	{ id = "22", name = "Stop", to = "To Do", status = "1", category = "new" },
}
local CHANGED = "DEMO-142 was changed in Jira since this write; change it there."

local function key(name: string, more: { [string]: any }?): any
	local k: { [string]: any } = { name = name, text = if #name == 1 then name else nil, ctrl = false, alt = false, shift = false, meta = false }
	for field, v in more or {} do
		k[field] = v
	end
	return k
end

local h = stub.host("todo-jira")
local board = h.blocks.board

-- What each column holds, as the cards' keys, in drawing order.
local function lanes(view: any): { { string } }
	local out = {}
	for i, column in stub.role(view.main, "todo-jira.column") do
		out[i] = {}
		for _, card in stub.role(column, "todo-jira.card") do
			table.insert(out[i], card.p.key)
		end
	end
	return out
end

-- Answers every waiting run of `op` the same way.
local function drain(op: string, reply: any)
	while h.pending(op) > 0 do
		h.answer(op, reply)
	end
end

local function type_text(state: any, text: string)
	for ch in string.gmatch(text, ".") do
		board.key(state, key(if ch == " " then "space" else ch, { text = ch }), h.sender)
	end
end

-- Before Jira answers: the pane says it is reading, and asks for the board and for the history.
local state = board.init(h.cx, {}, nil)
check.truthy(string.find(stub.text(board.view(state, h.cx).main), "Reading your issues from Jira", 1, true), "it says what it waits for")
check.eq(h.pending("board") + h.pending("activity"), 2, "one read of each")
h.answer("board", { data = data() })
h.answer("activity", { data = LOG })

-- The board: Jira's columns in Jira's order, each issue a card under its status, the backlog not among them.
local view = board.view(state, h.cx)
check.same(lanes(view), { { "DEMO-137" }, { "DEMO-151", "DEMO-142" }, {}, { "DEMO-120" } }, "the sprint's issues by column, in the board's order")
local shown = stub.text(view.main)
check.truthy(string.find(shown, "Sprint 12", 1, true), "the running sprint is named")
check.eq(stub.keyed(view.main, "project").p.value, "DEMO", "and the project, in the menu of the account's projects")
check.eq(string.find(shown, "Renew the certificate", 1, true), nil, "another project's issue is not on this board")
check.eq(#stub.keyed(view.main, "backlog").c[1].c, 1, "the backlog lists what is in no sprint")
check.eq(board.title(state), "Jira · 5", "the title counts what is not done, over every project")
check.same(h.kv.board.board.keys, data().board.keys, "the board read is kept for the next pane")

-- A card says what it is at a glance.
local card = stub.text(stub.keyed(view.main, "DEMO-142"))
for _, part in { "Retry the OTA download", "DEMO-142", "Over-the-air updates", "ota", "2" } do
	check.truthy(string.find(card, part, 1, true), `a card shows {part}`)
end

-- Arrow keys walk the cards; Enter opens the selected issue in the sheet and asks Jira where it can go.
check.eq(state.selected, "DEMO-137", "the first card is selected")
board.key(state, key("right"), h.sender)
board.key(state, key("down"), h.sender)
check.eq(state.selected, "DEMO-142", "right, then down")
check.eq(board.view(state, h.cx).layer, nil, "no sheet until an issue is opened")
board.key(state, key("enter"), h.sender)
check.eq(h.answer("offered", { data = OFFERED }).key, "DEMO-142", "the open issue's transitions are asked for")
local sheet = board.view(state, h.cx).layer
local words = stub.text(sheet)
for _, part in { "DEMO-142", "Retry the OTA download", "The download stops for good", "Dana Example", "Use the bench router.", "Comments " } do
	check.truthy(string.find(words, part, 1, true), `the sheet shows {part}`)
end
check.truthy(string.find(words, "Retry works on the bench.", 1, true) < string.find(words, "Use the bench router.", 1, true), "comments are newest first")
local status = stub.keyed(sheet, "status")
check.eq(status.p.value, "In Progress", "the status menu shows where the issue is")
check.same({ status.p.options[2].value, status.p.options[3].value }, { "In Review", "To Do" }, "and where Jira lets it go")

-- A comment: `c` gives the field the keys, typing goes into it, Ctrl+Enter posts it once.
board.key(state, key("c"), h.sender)
check.eq(h.focused, "layer.issue.draft", "the comment field has the caret")
type_text(state, "Display text done")
board.key(state, key("enter"), h.sender)
type_text(state, "o")
check.eq(#h.opened, 0, "a letter typed into the field is text, not a command")
board.key(state, key("escape"), h.sender)
check.eq(h.focused, nil, "escape first leaves the field")
check.truthy(board.view(state, h.cx).layer, "and the sheet stays, with what was typed")
board.key(state, key("c"), h.sender)
board.key(state, key("enter", { ctrl = true }), h.sender)
board.key(state, key("enter", { ctrl = true }), h.sender)
check.eq(h.pending("comment"), 1, "one comment is sent however often the key is pressed")
check.eq(h.answer("comment", { error = "No reply from Jira." }).text, "Display text done\no", "with what was typed")
check.eq(stub.keyed(board.view(state, h.cx).layer, "draft").p.text, "Display text done\no", "a comment that was not posted stays in the field")
check.eq(h.toasts[#h.toasts].sub, "No reply from Jira.", "and the pane says why in the backend's words")
h.answer("board", { data = data() })
h.answer("activity", { data = LOG })
check.eq(h.pending("offered"), 1, "a board read asks again where the open issue can go")
board.key(state, key("enter", { ctrl = true }), h.sender)
h.answer("comment", { data = { id = "43", posted = true } })
local after = board.view(state, h.cx).layer
check.eq(stub.keyed(after, "draft").p.text, "", "a posted comment leaves the field")
check.eq(h.focused, nil, "and gives the keys back to the sheet")
check.truthy(string.find(stub.text(after), "Display text done", 1, true), "it is in the list at once")
check.eq(h.pending("board") + h.pending("activity"), 2, "then the board and the history are read again")
h.answer("board", { data = data() })
h.answer("activity", { data = LOG })

-- The status menu moves the issue; the card stands in its new column while Jira is asked.
drain("offered", { data = OFFERED })
board.event(state, { ev = "change", id = "layer.issue.facts.status", value = "In Review" }, h.sender)
check.same(lanes(board.view(state, h.cx)), { { "DEMO-137" }, { "DEMO-151" }, { "DEMO-142" }, { "DEMO-120" } }, "the card is drawn where it is going")
local sent = h.answer("move", { data = { to = "In Review", status = "5", category = "indeterminate", written = true } })
check.same({ sent.key, sent.to, sent.statuses }, { "DEMO-142", "In Review", nil }, "the move names the status that was picked")
check.same(lanes(board.view(state, h.cx)), { { "DEMO-137" }, { "DEMO-151" }, { "DEMO-142" }, { "DEMO-120" } }, "and stays there once Jira confirmed")
check.eq(h.pending("offered"), 1, "the open issue's transitions are asked for again")
h.answer("board", { data = data() })
h.answer("activity", { data = LOG })
drain("offered", { data = {} })
board.key(state, key("escape"), h.sender)
check.eq(board.view(state, h.cx).layer, nil, "escape closes the sheet")

-- A card dropped on a column asks for a move into that column's statuses; a refusal puts the card back.
board.event(state, { ev = "action", act = "move", id = "main.board.columns.c4.cards.DEMO-120", item = "main.board.columns.c1.cards.DEMO-137", value = "before" }, h.sender)
check.same(lanes(board.view(state, h.cx))[4], { "DEMO-137", "DEMO-120" }, "the dropped card stands in the column it was dropped on")
board.event(state, { ev = "action", act = "move", id = "main.board.columns.c2", item = "main.board.columns.c1.cards.DEMO-137", value = "after" }, h.sender)
check.eq(h.pending("move"), 1, "a card on its way is not moved again")
sent = h.answer("move", { error = 'Jira offers no transition to "Done" for DEMO-137 now. It offers: Start → In Progress.' })
check.same({ sent.key, sent.to, sent.statuses }, { "DEMO-137", "Done", { "9" } }, "the move names the column and its statuses")
check.same(lanes(board.view(state, h.cx))[1], { "DEMO-137" }, "a refused card is back where it was")
check.truthy(string.find(h.toasts[#h.toasts].sub :: string, "It offers: Start", 1, true), "and the pane says what Jira offers instead")
h.answer("board", { data = data() })
h.answer("activity", { data = LOG })

-- `>` sends the selected card one column on; a drop on its own column and a reorder inside it send nothing.
board.event(state, { ev = "action", act = "open", value = "DEMO-137" }, h.sender)
h.answer("offered", { data = {} })
board.key(state, key("escape"), h.sender)
board.key(state, key(">"), h.sender)
sent = h.answer("move", { data = { to = "In Progress", status = "3", category = "indeterminate", written = true } })
check.same({ sent.key, sent.statuses }, { "DEMO-137", { "3" } }, "into the column on the right")
h.answer("board", { data = data() })
h.answer("activity", { data = LOG })
board.event(state, { ev = "action", act = "move", id = "main.board.columns.c1", item = "main.board.columns.c1.cards.DEMO-137", value = "after" }, h.sender)
board.event(state, { ev = "action", act = "rank", id = "main.board.columns.c2.cards", item = "main.board.columns.c2.cards.DEMO-142", value = 0 }, h.sender)
check.eq(#h.procs, 0, "nothing is sent for a card that stays in its column")

-- The filter: `/` gives it the keys, the board keeps what matches, Escape clears it.
board.key(state, key("/"), h.sender)
check.eq(h.focused, "main.head.end.filter", "the filter has the caret")
type_text(state, "wi-fi")
check.same(lanes(board.view(state, h.cx)), { {}, { "DEMO-151" }, {}, {} }, "only what matches is on the board")
check.eq(state.selected, "DEMO-151", "the selection follows what is left")
board.key(state, key("escape"), h.sender)
check.eq(#lanes(board.view(state, h.cx))[2], 2, "escape brings everything back")
check.eq(h.focused, nil, "and gives the keys back to the board")

-- Hand to agent goes out as a link with the issue's key through the cx the key came with, naming no window:
-- that cx acts in the window that sent the event, and only there. So does Open in Jira.
board.key(state, key("h"), h.sender)
check.same(h.opened, { { target = "tern-todo-jira:hand/DEMO-151", from = "sender" } }, "one open, in the sending window only")
board.event(state, { ev = "action", act = "jira", value = "DEMO-142", window = "w2" }, h.sender)
check.same(h.opened[2], { target = "https://example.atlassian.net/browse/DEMO-142", from = "sender" }, "the card menu's Open in Jira")
board.event(state, { ev = "action", act = "link", value = "DEMO-142" }, h.sender)
check.same(h.copied, { "https://example.atlassian.net/browse/DEMO-142" }, "Copy link")
check.eq(#h.procs, 0, "none of them runs a backend operation in the pane")

-- Another project: the board is read again for it.
board.event(state, { ev = "change", id = "main.head.end.project", value = "OPS" }, h.sender)
check.eq(h.answer("board", { data = data() }).project, "OPS", "the project picked is asked for")

-- History: newest first, with who wrote and whether it still stands.
check.eq(board.key(state, key("tab"), h.sender), true, "tab switches the view")
h.answer("activity", { data = LOG })
view = board.view(state, h.cx)
local rows = stub.rows(view.main)
check.same({ rows[1].id, rows[2].id, rows[3].id, rows[4].id }, { "e4", "e3", "e2", "e1" }, "the log's order is kept: newest first")
check.eq(rows[1].text, '2026-12-22 11:00\nDEMO-137\nEdited summary "Show the version"\nan agent\nunconfirmed: no reply from Jira', "a write Jira never answered is shown as such")
check.eq(rows[2].text, "2026-12-22 10:15\nDEMO-142\nMoved to Resolved\nan agent\n", "when, issue, what, by, and no note while it stands")
check.eq(rows[3].text, "2026-12-22 09:40\nDEMO-137\nComment: Bench test passed.\nyou\n", "a write from the pane is yours")
check.eq(rows[4].text, "2026-12-21 16:05\nDEMO-142\nAssigned to Dana Example\nan agent\nundone 2026-12-21 16:20", "an undone write says so")
check.same(rows[2].menu, { "Undo", "Open in Jira" }, "a standing write offers Undo")
check.same(rows[4].menu, { "Open in Jira" }, "an undone write does not")
check.eq(view.layer, nil, "no question before Undo is asked")

-- Undo asks first and shows what will change; nothing is sent until the answer.
board.event(state, { ev = "select", item = "e3" }, h.sender)
board.key(state, key("u"), h.sender)
view = board.view(state, h.cx)
local question = stub.text(view.layer)
check.truthy(string.find(question, "Undo this write to DEMO-142?", 1, true), "the question names the issue")
check.truthy(string.find(question, 'Moves DEMO-142 back to "In Progress"', 1, true), "and says what will change")
check.eq(#h.procs, 0, "asking sends nothing")

-- Escape keeps the write.
board.key(state, key("escape"), h.sender)
check.eq(board.view(state, h.cx).layer, nil, "escape closes the question")
check.eq(#h.procs, 0, "and sends nothing")

-- Enter takes it back once, however often it is pressed while Jira answers.
board.event(state, { ev = "action", act = "undo" }, h.sender)
board.key(state, key("enter"), h.sender)
board.key(state, key("enter"), h.sender)
board.event(state, { ev = "action", act = "confirm" }, h.sender)
check.eq(h.pending("undo"), 1, "one undo is sent")
board.key(state, key("escape"), h.sender)
check.truthy(board.view(state, h.cx).layer, "the question stays up while the undo runs")
sent = h.answer("undo", { data = { text = 'Moved DEMO-142 back to "In Progress".' } })
check.eq(sent.id, "e3", "for the selected write")
check.eq(h.toasts[#h.toasts].text, 'Moved DEMO-142 back to "In Progress".', "the result is told")
check.eq(board.view(state, h.cx).layer, nil, "the question is gone")
check.eq(h.pending("activity"), 1, "the log is read again")
check.eq(h.pending("board"), 1, "and the board, whose state changed in Jira")
h.answer("board", { data = data() })
h.answer("activity", { data = LOG })

-- A refusal (the issue changed in Jira since the write) is shown in the question itself, in the backend's
-- words; nothing more can be sent from it.
local toasts = #h.toasts
board.event(state, { ev = "action", act = "Undo", item = "e3" }, h.sender)
board.event(state, { ev = "action", act = "confirm" }, h.sender)
check.eq(h.answer("undo", { error = CHANGED }).id, "e3", "the row the menu was opened on")
local refused = stub.text(board.view(state, h.cx).layer)
check.truthy(string.find(refused, CHANGED, 1, true), "the question shows why the write was not taken back")
check.truthy(string.find(refused, "The write to DEMO-142 was not taken back", 1, true), "under a head that says so")
check.eq(string.find(refused, "Undo in Jira", 1, true), nil, "and offers no second try")
check.eq(#h.toasts, toasts, "no toast repeats it")
check.eq(h.pending("board"), 0, "the board is not read again after a refusal")
h.answer("activity", { data = LOG })
board.key(state, key("enter"), h.sender)
check.eq(board.view(state, h.cx).layer, nil, "enter closes the refusal")
check.eq(h.pending("undo"), 0, "without sending the undo again")

-- A write that was already taken back is not asked about again.
board.event(state, { ev = "select", item = "e1" }, h.sender)
board.key(state, key("u"), h.sender)
check.eq(board.view(state, h.cx).layer, nil, "no question for an undone write")
check.eq(h.toasts[#h.toasts].text, "This was already taken back.", "it says why")
check.eq(#h.procs, 0, "and nothing is sent")

-- A second pane draws the board at once from what the first one read, and reads Jira behind it.
board.key(state, key("tab"), h.sender)
local other = board.init(h.pane(2), {}, nil)
check.eq(#lanes(board.view(other, h.cx)), 4, "the kept board is on screen before Jira answers")
check.eq(h.pending("board"), 1, "and Jira is asked")
h.answer("board", { data = data() })
h.answer("activity", { data = LOG })

-- The window half's pane commands switch the one pane they focused, to either view.
check.eq(h.hooks.message({ data = { op = "show", view = "history", pane = 2 } }, h.cx), true, "the History command is answered")
check.eq(#stub.rows(board.view(other, h.cx).main), 4, "the pane it names shows the history")
check.eq(#lanes(board.view(state, h.cx)), 4, "the other pane stays on its board")
check.eq(h.pending("activity"), 1, "and only the named pane reads the log")
h.answer("activity", { data = LOG })
check.eq(h.hooks.message({ data = { op = "show", view = "board", pane = 2 } }, h.cx), true, "the Board command is answered")
check.eq(#lanes(board.view(other, h.cx)), 4, "and brings that pane back to its board")

-- A write from the TODO board makes every open pane read again; a closed pane hears nothing more.
check.eq(h.hooks.message({ data = { op = "changed" } }, h.cx), true, "a write from the TODO board is answered")
check.eq(h.pending("activity") + h.pending("board"), 4, "both panes read both views again")
check.eq(h.hooks.message({ data = { op = "something else" } }, h.cx), nil, "an unknown message is left to other hooks")
for _ = 1, 2 do
	h.answer("board", { data = data() })
	h.answer("activity", { data = LOG })
end
board.unmount(other, h.cx)
h.hooks.message({ data = { op = "changed" } }, h.cx)
check.eq(#h.procs, 2, "only the open pane reads again")
h.answer("board", { data = data() })
h.answer("activity", { data = LOG })

-- Jira cannot be read: with nothing to show the pane says why and offers Retry; with a board on screen it stays.
local fresh = stub.host("todo-jira")
local alone = fresh.blocks.board.init(fresh.cx, {}, nil)
fresh.answer("board", { error = 'The Jira address must look like https://<site>.atlassian.net: set "jira_url" in the plugin\'s config.json, or TERN_JIRA_URL.' })
fresh.answer("activity", { data = {} })
local failed = stub.text(fresh.blocks.board.view(alone, fresh.cx).main)
check.truthy(string.find(failed, "Could not read Jira", 1, true), "an error with no board says so")
check.truthy(string.find(failed, "The Jira address must look like", 1, true), "in the backend's words")
check.truthy(string.find(failed, "Retry", 1, true), "and offers Retry")
fresh.blocks.board.key(alone, key("r"), fresh.sender)
fresh.answer("board", { data = data() })
fresh.blocks.board.key(alone, key("r"), fresh.sender)
fresh.answer("board", { error = "No reply from Jira." })
local stale = fresh.blocks.board.view(alone, fresh.cx)
check.eq(#lanes(stale), 4, "the board read before stays on screen")
check.truthy(string.find(stub.text(stale.main), "No reply from Jira.", 1, true), "under a line that says Jira was not read")

-- A pane opened by the History command starts in that view.
local third = board.init(h.pane(3), { "history" }, nil)
check.truthy(string.find(stub.text(board.view(third, h.cx).main), "Everything written to Jira from Tern", 1, true), "it is the history")
