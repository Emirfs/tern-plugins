--!strict
-- `board` block: the Jira pane, laid out as Jira's own board and showing only what is assigned to this account.
--
-- Board: the project's board as Jira Software has it (its columns in its order, the running sprint's issues, the
-- backlog folded under them), each issue a card. A card dropped on a column, or sent there with < and >, moves
-- the issue through a transition Jira offers; a card opens the issue in a sheet at the right: its facts, its
-- status as a menu of where it can go, its description, and its comments with a field to add one.
-- History: what this plugin wrote to Jira, newest first (the pane's own moves and comments, the TODO board's
-- Send to Jira and Fill, the agents' MCP tools), each with Undo after a question that says what will change.
--
-- "Hand to agent" is asked of the window half with a link (`tern-todo-jira:hand/<KEY>`) opened in the window
-- the click or key came from: the picker of where it works and `cx.agents:start` exist only there.

local activity = require("./lib/activity")
local Board = require("./lib/board")
local Field = require("./lib/field")
local hand = require("./lib/hand")
local runner = require("./lib/runner")

local ui = tern.ui

local REFRESH_MS = 5 * 60 * 1000
-- The last board read, kept so a new pane draws at once and reads Jira behind it.
local CACHE = "board"
local ACT_UNDO = "Undo"
local ACT_OPEN = "Open in Jira"
-- Node ids the handlers answer to.
local NAV = "main.nav"
local FILTER = "main.head.end.filter"
local PROJECT = "main.head.end.project"
local BACKLOG = "main.board.backlog"
-- How wide a column gets, and the room between two, in character cells: a wider pane has the board in its middle.
local COLUMN_W = 46
local GAP_W = 2
local STATUS = "layer.issue.facts.status"
local DRAFT = "layer.issue.draft"

type Issue = Board.Issue
type Entry = activity.Entry
type Transition = { id: string, name: string, to: string, status: string, category: string }
type State = {
	cx: BlockCx,
	view: "board" | "history",
	data: Board.Data?,
	by: { [string]: Issue },
	loading: boolean,
	-- A read was asked for while one ran: read once more when it ends.
	again: boolean,
	err: string?,
	fetched: number?,
	-- The project asked for; nil leaves the choice to the backend.
	project: string?,
	-- The card the keys act on, and the issue whose sheet is open.
	selected: string?,
	open: string?,
	filter: Field.Field,
	-- Which text field has the keys.
	focus: ("filter" | "draft")?,
	-- Issues on their way to another column (key -> its name): drawn there until Jira answers.
	moved: { [string]: string },
	-- Where each opened issue can go from its status, and how often each was asked: only the last answer counts.
	offered: { [string]: { Transition } },
	asked: { [string]: number },
	draft: Field.Field,
	sending: boolean,
	backlog: boolean,
	-- The history, newest first; `picked` is the selected row, `confirm` the write Undo is asking about,
	-- `refusal` why that write was not taken back (the question then shows it instead of asking).
	entries: { Entry },
	entriesErr: string?,
	picked: string?,
	confirm: Entry?,
	refusal: string?,
	undoing: boolean,
	closed: boolean,
}

-- Every open pane, so a message from the window half reaches them.
local panes: { State } = {}

local function with(node: Node, props: { [string]: any }): Node
	local p: { [string]: any } = node.p or {}
	for k, v in props do
		p[k] = v
	end
	node.p = p
	return node
end

local function render(state: State)
	-- A pane closed with Tern's × button may not reach `unmount`: if drawing fails, end the chain.
	if not state.closed and not pcall(state.cx.render, state.cx) then
		state.closed = true
	end
end

-- One backend operation; `done` gets the reply's data or the text of what went wrong.
local function run(request: { [string]: any }, done: (any, string?) -> ())
	local ok, err = pcall(function()
		tern.process.run(runner.argv(), {
			cwd = tern.plugin.dir, timeout_ms = runner.TIMEOUT_MS, env = runner.env(), stdin = tern.json.encode(request),
		}, function(result: ProcessResult, _)
			done(runner.decode(result))
		end)
	end)
	if not ok then
		done(nil, `Could not start Python: {err}`)
	end
end

local function today(): string
	return os.date("%Y-%m-%d") :: string
end

local function placed(state: State): { Board.Placed }
	local data = state.data
	return if data then Board.place(data.board, state.by, state.moved, state.filter.text) else {}
end

-- Asks Jira where the issue can go from its status, for its sheet's status menu. What was known stays on screen
-- until the answer comes.
local function offer(state: State, issue: Issue)
	local turn = (state.asked[issue.key] or 0) + 1
	state.asked[issue.key] = turn
	run({ op = "offered", key = issue.key, id = issue.id }, function(data, why)
		if not why and type(data) == "table" and state.asked[issue.key] == turn then
			state.offered[issue.key] = data
			render(state)
		end
	end)
end

local function adopt(state: State, data: Board.Data)
	state.data = data
	state.by = Board.index(data.issues)
	local shown = state.by[state.open or ""]
	if state.open and not shown then
		state.open = nil
		state.focus = nil
	end
	-- What Jira offered before this read may no longer hold: only the open issue's is kept, and asked for again.
	state.offered = if shown then { [shown.key] = state.offered[shown.key] } else {}
	if shown and state.fetched then
		offer(state, shown)
	end
	if not state.by[state.selected or ""] or not Board.find(placed(state), state.selected) then
		state.selected = Board.step(placed(state), nil, 0, 0)
	end
end

local load_history: (State) -> ()

local function refresh(state: State)
	if state.closed then
		return
	end
	if state.loading then
		state.again = true
		return
	end
	-- The first call happens in `init`: nothing is drawn here, the view already shows `loading`.
	state.loading = true
	run({ op = "board", project = state.project }, function(data, why)
		state.loading = false
		if why or type(data) ~= "table" or type(data.board) ~= "table" then
			state.err = why or "Could not read the Jira reply."
		else
			state.err = nil
			state.fetched = os.time()
			adopt(state, data)
			tern.kv.set(CACHE, data)
		end
		render(state)
		if state.again then
			state.again = false
			refresh(state)
		end
	end)
end

-- Reads the log file through the backend: no Jira call, so it also works offline.
load_history = function(state: State)
	if state.closed then
		return
	end
	run({ op = "activity" }, function(data, why)
		if why or type(data) ~= "table" then
			state.entriesErr = why or "Could not read the history."
		else
			state.entries = data
			state.entriesErr = nil
			if activity.find(state.entries, state.picked) == nil then
				state.picked = if state.entries[1] then state.entries[1].id else nil
			end
		end
		render(state)
	end)
end

local function schedule(state: State)
	tern.timer(REFRESH_MS, function()
		if state.closed then
			return
		end
		refresh(state)
		load_history(state)
		schedule(state)
	end)
end

local function focus(state: State, cx: BlockCx, field: ("filter" | "draft")?)
	state.focus = field
	cx:frame({ { "focus", if field == "filter" then FILTER elseif field == "draft" then DRAFT else tern.json.null } :: { any } })
end

local function show(state: State, cx: BlockCx, view: "board" | "history")
	state.view = view
	state.open = nil
	state.confirm = nil
	state.refusal = nil
	if state.focus then
		focus(state, cx, nil)
	end
	if view == "history" then
		load_history(state)
	end
end

local function open(state: State, cx: BlockCx, key: string?)
	local issue = state.by[key or ""]
	if not issue then
		return
	end
	if state.open ~= issue.key then
		state.draft = Field.new("", true)
	end
	state.open = issue.key
	state.selected = issue.key
	if state.focus then
		focus(state, cx, nil)
	end
	if not state.offered[issue.key] then
		offer(state, issue)
	end
end

local function close(state: State, cx: BlockCx)
	state.open = nil
	if state.focus then
		focus(state, cx, nil)
	end
end

-- Sends the issue into a board column, or to a status by name. The card stands in its new column while Jira
-- is asked; a refusal puts it back and says why in Jira's words.
local function move(state: State, key: string?, column: Board.Column?, to: string?)
	local issue = state.by[key or ""]
	if not issue or state.moved[issue.key] then
		return
	end
	if (column and table.find(column.statuses, issue.status)) or (to and to == issue.status_name) then
		return
	end
	local target = column
	if not target and to and state.data then
		-- The column that holds the status picked on the sheet, so the card stands there meanwhile.
		local offers: { Transition } = state.offered[issue.key] or {}
		for _, offer in offers do
			if offer.to == to then
				for _, known in state.data.board.columns do
					if table.find(known.statuses, offer.status) then
						target = known
					end
				end
			end
		end
	end
	state.moved[issue.key] = if target then target.name else ""
	run({
		op = "move", key = issue.key, id = issue.id,
		statuses = if column then column.statuses else nil,
		to = to or (if column then column.name else nil),
	}, function(data, why)
		state.moved[issue.key] = nil
		if why or type(data) ~= "table" then
			state.cx:toast("error", `{issue.key} was not moved`, why or "Could not read the reply.")
		else
			-- The card is where Jira put it without waiting for the next read.
			issue.status, issue.status_name = tostring(data.status), tostring(data.to)
			issue.category = tostring(data.category)
			state.offered[issue.key] = nil
			if state.open == issue.key then
				offer(state, issue)
			end
		end
		render(state)
		refresh(state)
		load_history(state)
	end)
end

local function send_comment(state: State)
	local issue = state.by[state.open or ""]
	local text = Field.value(state.draft)
	if not issue or state.sending or text == "" then
		return
	end
	state.sending = true
	run({ op = "comment", key = issue.key, id = issue.id, text = text }, function(data, why)
		state.sending = false
		if why or type(data) ~= "table" then
			-- The text stays in the field: nothing typed is lost to a failed send.
			state.cx:toast("error", `The comment on {issue.key} was not posted`, why or "Could not read the reply.")
		else
			Field.clear(state.draft)
			-- The comment is in the list now: the keys go back to the sheet.
			if state.focus == "draft" then
				focus(state, state.cx, nil)
			end
			if data.posted then
				table.insert(issue.comments, {
					id = tostring(data.id), author = if state.data then state.data.me else "", mine = true,
					created = os.date("%Y-%m-%d %H:%M") :: string, edited = false, text = text, url = issue.url,
				})
			else
				state.cx:toast("info", `{issue.key} already has this comment`)
			end
		end
		render(state)
		refresh(state)
		load_history(state)
	end)
end

-- `cx` is the one the event or key came with: what it opens or copies acts in the window that sent it, and
-- only there.
local function act(state: State, cx: BlockCx, name: string, key: string?)
	local issue = state.by[key or ""]
	if issue == nil then
		return
	end
	if name == "hand" then
		-- Claimed by the window half's link route, which asks for the folder and starts the agent.
		cx:open(hand.link(issue.key))
	elseif name == "jira" then
		cx:open(issue.url)
	elseif name == "link" then
		cx:copy(issue.url)
		cx:toast("info", `Copied the link to {issue.key}`)
	elseif name == "note" and issue.note then
		cx:open(issue.note)
	end
end

local function ask_undo(state: State, id: string?)
	local entry = activity.find(state.entries, id)
	if entry == nil then
		return
	end
	if activity.undoable(entry) then
		state.confirm = entry
		state.refusal = nil
	else
		state.cx:toast("info", if entry.undone ~= "" then "This was already taken back." else "This write cannot be taken back from here; change it in Jira.")
	end
end

local function undo(state: State)
	local entry = state.confirm
	if entry == nil or state.undoing or state.refusal then
		return
	end
	state.undoing = true
	run({ op = "undo", id = entry.id }, function(data, why)
		state.undoing = false
		if why or type(data) ~= "table" then
			-- The sheet stays up and says why, as the backend worded it.
			state.refusal = why or "Could not read the reply."
		else
			state.confirm = nil
			state.cx:toast("success", tostring(data.text))
			-- The issue changed in Jira.
			refresh(state)
		end
		load_history(state)
	end)
end

local function act_entry(state: State, cx: BlockCx, name: string, id: string?)
	local entry = activity.find(state.entries, id)
	if entry == nil then
		return
	end
	if name == ACT_UNDO then
		state.picked = entry.id
		ask_undo(state, entry.id)
	elseif name == ACT_OPEN then
		act(state, cx, "jira", entry.key)
	end
end

-- ---------------------------------------------------------------------------------------------------- view

local function legend(keys: { { any } }): Node
	local spans: { Span | string } = {}
	for _, entry in keys do
		for _, k in entry[1] :: { string } do
			table.insert(spans, ui.span(k, "key"))
		end
		table.insert(spans, ui.span(" " .. tostring(entry[2]) .. "   ", "muted"))
	end
	return ui.node("text", { key = "keys", spans = spans })
end

local function head(state: State): Node
	local data = state.data
	local parts: { string } = {}
	local tail: { Node } = {}
	if data then
		local view = data.board
		if #view.projects > 1 then
			-- Several projects: the menu names the one shown.
			local options: { any } = {}
			for _, project in view.projects do
				table.insert(options, { value = project.key, label = project.name, detail = project.key })
			end
			table.insert(tail, ui.node("select", { key = "project", variant = "quiet", value = view.project, options = options }))
		else
			for _, project in view.projects do
				table.insert(parts, project.name)
			end
		end
		if view.board and #view.boards > 1 then
			table.insert(parts, view.board.name)
		end
	end
	if state.fetched then
		table.insert(parts, "read " .. (os.date("%H:%M", state.fetched) :: string))
	end
	if state.view == "board" then
		table.insert(tail, ui.node("input", {
			key = "filter", text = state.filter.text, cursor = Field.caret(state.filter), placeholder = "Filter",
			icon = "search", keys = { "/" }, clear = true, min = { w = "16ch" }, max = { w = "28ch" },
			actions = { outside = "blur" },
		}))
	end
	table.insert(tail, ui.button("Refresh", { key = "refresh", icon = "repeat", keys = { "r" }, busy = state.loading, actions = { click = "refresh" } }))
	return ui.node("row", { key = "head", justify = "between", align = "center" }, {
		ui.text({ ui.span("Jira", "title"), ui.span("   " .. table.concat(parts, " · "), "muted") }),
		ui.node("row", { key = "end", gap = "sm", align = "center" }, tail),
	})
end

local function nav(state: State, shown: number): Node
	return ui.node("tabs", { key = "nav", active = state.view, items = {
		{ id = "board", label = "Board", badge = tostring(shown) },
		{ id = "history", label = "History", badge = tostring(#state.entries) },
	} })
end

local function due_badge(issue: Issue): Node?
	local text, tone = Board.due(issue, today())
	if not text then
		return nil
	end
	return ui.node("badge", { key = "due", text = text, tone = if tone == "muted" then nil else tone, title = "Due " .. issue.due })
end

local function card(state: State, issue: Issue, columns: { Board.Placed }): Node
	local children: { Node } = {}
	if issue.parent then
		table.insert(children, ui.node("text", {
			key = "parent", role = "todo-jira.parent", spans = { ui.span(issue.parent.title, "muted") }, lines = 1,
			title = `{issue.parent.key} {issue.parent.title}`,
		}))
	end
	table.insert(children, ui.node("text", { key = "title", spans = { ui.span(issue.title) }, lines = 3 }))
	if #issue.labels > 0 then
		local labels: { Node } = {}
		for _, label in issue.labels do
			table.insert(labels, ui.node("badge", { key = label, text = label }))
		end
		table.insert(children, ui.node("row", { key = "labels", gap = "xs", wrap = true }, labels))
	end
	local icon, tone = Board.type_mark(issue.type, issue.subtask)
	local facts: { Node } = {}
	if state.moved[issue.key] then
		table.insert(facts, ui.node("spinner", { key = "moving", style = "dots", title = "Moving in Jira" }))
	end
	local due = due_badge(issue)
	if due then
		table.insert(facts, due)
	end
	if #issue.comments > 0 then
		table.insert(facts, ui.node("row", { key = "comments", gap = "xs", align = "center", title = `{#issue.comments} comments` }, {
			ui.node("icon", { name = "message", tone = "muted" }),
			ui.text({ ui.span(tostring(#issue.comments), "muted mono") }),
		}))
	end
	local mark, urgency = Board.priority_mark(issue.priority)
	if mark then
		table.insert(facts, ui.node("icon", { key = "priority", name = mark, tone = urgency, title = issue.priority .. " priority" }))
	end
	table.insert(children, ui.node("row", { key = "foot", justify = "between", align = "center", wrap = true, gap = "sm" }, {
		ui.node("row", { key = "id", gap = "xs", align = "center" }, {
			ui.node("icon", { name = icon, tone = tone, title = issue.type }),
			ui.node("text", { spans = { ui.span(issue.key, "mono muted") }, wrap = "none" }),
		}),
		ui.node("row", { key = "facts", gap = "sm", align = "center" }, facts),
	}))
	local targets: { any } = {}
	for i, into in columns do
		table.insert(targets, {
			id = `column={issue.key}|{i}`, label = into.column.name,
			disabled = table.find(into.column.statuses, issue.status) ~= nil,
		})
	end
	local menu: { any } = {
		{ id = "open=" .. issue.key, label = "Open", icon = "expand", keys = "enter" },
		{ id = "jira=" .. issue.key, label = "Open in Jira", icon = "globe", keys = "o" },
		{ id = "hand=" .. issue.key, label = "Hand to agent…", icon = "forward", keys = "h" },
		{ id = "to", label = "Move to", icon = "arrow-right", items = targets },
		"-",
		{ id = "link=" .. issue.key, label = "Copy link", icon = "link" },
		{ id = "note=" .. issue.key, label = "Open memory note", icon = "brain" },
		{ id = "copy", hidden = true },
	}
	return ui.node("col", {
		key = issue.key, role = "todo-jira.card", gap = "sm", drop = "move",
		mark = if state.selected == issue.key then "pick" elseif state.moved[issue.key] then "drop" else nil,
		actions = { click = "open=" .. issue.key, menu = menu },
	}, children)
end

local function board_view(state: State, columns: { Board.Placed }): Node
	local data = assert(state.data)
	local view = data.board
	local children: { Node } = {}
	local about: { Span | string } = {}
	if #view.sprints > 0 then
		for i, sprint in view.sprints do
			table.insert(about, ui.span((if i > 1 then "   " else "") .. sprint.name, "strong"))
			local line = Board.sprint_line(sprint, today())
			if line ~= "" then
				table.insert(about, ui.span("  " .. line, "muted"))
			end
		end
	elseif view.board then
		table.insert(about, ui.span("Not done, and done in the last two weeks", "muted"))
	else
		table.insert(about, ui.span("Your issues by status: this project has no board in Jira Software", "muted"))
	end
	table.insert(children, ui.node("row", { key = "bar", justify = "between", align = "center" }, {
		ui.node("text", { key = "about", spans = about }),
		ui.text({ ui.span("Assigned to you", "muted") }),
	}))
	local lanes: { Node } = {}
	for i, into in columns do
		local cards: { Node } = {}
		for _, issue in into.issues do
			table.insert(cards, card(state, issue, columns))
		end
		table.insert(lanes, ui.node("col", {
			key = "c" .. i, role = "todo-jira.column", grow = 1, basis = 0, min = { w = "22ch" }, gap = "sm", drop = "move",
		}, {
			ui.node("text", {
				key = "name", role = "todo-jira.column-name",
				spans = { ui.span(into.column.name), ui.span("  " .. tostring(#into.issues), "muted") },
			}),
			ui.node("col", { key = "cards", gap = "sm", drag = "rank" }, cards),
		}))
	end
	table.insert(children, ui.node("row", { key = "columns", role = "todo-jira.columns", gap = "md", align = "stretch" }, lanes))
	local backlog = Board.backlog(view, state.by, state.filter.text)
	if #view.backlog > 0 then
		local items: { Node } = {}
		for _, issue in backlog do
			local icon, tone = Board.type_mark(issue.type, issue.subtask)
			table.insert(items, ui.node("item", { key = issue.key, label = issue.title, detail = issue.key, value = issue.status_name, icon = icon, tone = tone }))
		end
		table.insert(children, ui.node("section", {
			key = "backlog", collapsible = true, collapsed = not state.backlog,
			head = { ui.span("Backlog "), ui.span(tostring(#backlog), "muted") },
		}, {
			ui.node("list", {
				key = "items", empty = { ui.span("Nothing in the backlog matches the filter.", "muted") },
				selected = if state.selected then `{BACKLOG}.items.{state.selected}` else nil,
			}, items),
		}))
	end
	return ui.node("col", {
		key = "board", role = "todo-jira.board", gap = "md", max = { w = `{#columns * (COLUMN_W + GAP_W) - GAP_W}ch` },
	}, children)
end

-- The board's place while there is none to show: reading, an error, or nothing assigned.
local function board_state(state: State, columns: { Board.Placed }): Node
	if state.data == nil then
		if state.err then
			return ui.card("Could not read Jira", {
				ui.button("Retry", { key = "end", icon = "repeat", keys = { "r" }, actions = { click = "refresh" } }),
				ui.node("text", { key = "why", spans = { ui.span(state.err) } }),
			}, { key = "board", icon = "warn", tone = "error", ["end"] = "main.board.end" })
		end
		return ui.node("col", { key = "board", gap = "md" }, {
			ui.node("shimmer", { key = "reading", text = "Reading your issues from Jira…" }),
			ui.node("skeleton", { key = "bones", shape = "card", tiles = 4 }),
		})
	end
	if #state.data.issues == 0 then
		return ui.node("col", { key = "board" }, {
			ui.node("empty", { key = "none", icon = "kanban", title = "No issue is assigned to you", text = "Issues assigned to this Jira account show up here." }, {
				ui.button("Refresh", { key = "again", icon = "repeat", actions = { click = "refresh" } }),
			}),
		})
	end
	return board_view(state, columns)
end

local function history_view(state: State): Node
	local rows: { TableRow } = {}
	for _, entry in state.entries do
		local menu: { string } = {}
		if activity.undoable(entry) then
			table.insert(menu, ACT_UNDO)
		end
		if state.by[entry.key] then
			table.insert(menu, ACT_OPEN)
		end
		local undone = entry.undone ~= ""
		table.insert(rows, {
			id = entry.id,
			menu = menu,
			title = if entry.kind == "comment" then entry.text else nil,
			cells = {
				ui.span(entry.when, "muted"),
				ui.span(entry.key, "mono"),
				if undone then ui.span(activity.what(entry), "muted") else activity.what(entry),
				{ text = activity.who(entry), dot = if entry.by == "agent" then "accent" else "muted" },
				ui.span(activity.state(entry), "muted"),
			},
		})
	end
	local picked = activity.find(state.entries, state.picked)
	local children: { Node } = {
		ui.node("row", { key = "bar", justify = "between", align = "center" }, {
			ui.text({ ui.span("Everything written to Jira from Tern, newest first", "muted") }),
			ui.button("Undo", {
				key = "undo", size = "sm", icon = "undo", keys = { "u" }, actions = { click = "undo" },
				disabled = if picked and activity.undoable(picked) then nil else "Pick a write that still stands",
			}),
		}),
	}
	if state.entriesErr then
		table.insert(children, ui.card("Could not read the history", { ui.node("text", { spans = { ui.span(state.entriesErr) } }) }, { key = "err", icon = "warn", tone = "error" }))
	end
	table.insert(children, with(ui.table({
		{ id = "when", head = "When", mono = true, priority = 6 },
		{ id = "key", head = "Issue", mono = true, priority = 8 },
		{ id = "what", head = "What", grow = 1, priority = 9 },
		{ id = "by", head = "By", priority = 5 },
		{ id = "state", head = "", priority = 1 },
	}, rows, {
		selectable = true,
		selected = state.picked,
		empty = "Nothing was written to Jira from Tern yet.",
	}), { key = "writes" }))
	return ui.node("col", { key = "history", gap = "md" }, children)
end

-- The question Undo asks first: the write, and what taking it back will change. When the backend then refuses
-- (the issue changed in Jira since, no transition leads back), the same sheet says so in the backend's words.
local function confirm_sheet(state: State): Node?
	local entry = state.confirm
	if entry == nil then
		return nil
	end
	local refusal = state.refusal
	local buttons: { Node } = { ui.button(if refusal then "Close" else "Keep", { variant = "quiet", keys = { "esc" }, actions = { click = "cancel" } }) }
	if not refusal then
		table.insert(buttons, ui.button("Undo in Jira", { variant = "danger", keys = { "enter" }, busy = state.undoing, actions = { click = "confirm" } }))
	end
	return ui.node("overlay", {
		key = "confirm",
		icon = "undo",
		head = { ui.span(if refusal then `The write to {entry.key} was not taken back` else `Undo this write to {entry.key}?`) },
		size = "sm",
		modal = true,
		foot = "layer.confirm.foot",
	}, {
		ui.text({ ui.span(activity.what(entry), "strong") }),
		ui.text({ ui.span(`{entry.when} · by {activity.who(entry)}`, "muted") }),
		ui.text(if refusal then { ui.span(refusal, "warning") } else { entry.back }),
		ui.node("row", { key = "foot", gap = "sm", justify = "end" }, buttons),
	})
end

-- The open issue, as Jira's own issue view lays it out, in a sheet at the right of the board.
local function issue_sheet(state: State): Node?
	local issue = state.by[state.open or ""]
	if not issue then
		return nil
	end
	local icon = Board.type_mark(issue.type, issue.subtask)
	local options: { any } = { { value = issue.status_name, label = issue.status_name } }
	local offered = state.offered[issue.key]
	local offers: { Transition } = offered or {}
	for _, offer in offers do
		if offer.to ~= issue.status_name then
			table.insert(options, { value = offer.to, label = offer.to, detail = if offer.name ~= offer.to then offer.name else nil })
		end
	end
	local moving = state.moved[issue.key] ~= nil
	local facts: { Node } = {
		ui.node("select", {
			key = "status", size = "sm", value = issue.status_name, options = options,
			disabled = if moving then "Moving in Jira" elseif not offered then "Reading where Jira lets it go" else nil,
		}),
	}
	local mark, urgency = Board.priority_mark(issue.priority)
	if issue.priority ~= "" then
		table.insert(facts, ui.node("row", { key = "priority", gap = "xs", align = "center" }, {
			ui.node("icon", { name = mark or "minus", tone = urgency or "muted" }),
			ui.text({ ui.span(issue.priority, "muted") }),
		}))
	end
	local due = due_badge(issue)
	if due then
		table.insert(facts, due)
	end
	for _, label in issue.labels do
		table.insert(facts, ui.node("badge", { key = "l:" .. label, text = label }))
	end
	local rows: { { any } } = {}
	local function fact(name: string, value: { Span | string })
		table.insert(rows, { name :: any, value })
	end
	if issue.parent then
		fact("Parent", { ui.span(issue.parent.key, "mono"), ui.span("  " .. issue.parent.title, "muted") })
	end
	fact("Assignee", { ui.span(issue.assignee), ui.span("  you", "muted") })
	if issue.reporter ~= "" then
		fact("Reporter", { ui.span(issue.reporter) })
	end
	if issue.created ~= "" then
		fact("Created", { ui.span(issue.created, "mono") })
	end
	fact("Updated", { ui.span(issue.updated, "mono") })
	local folder = hand.last(tern.kv.get("folders"), issue.key)
	if folder then
		fact("Agent folder", { ui.span(folder, "mono") })
	end

	local children: { Node } = {
		ui.button("", { key = "end", size = "sm", variant = "quiet", icon = "x", title = "Close", keys = { "esc" }, actions = { click = "close" } }),
		ui.node("text", { key = "title", role = "todo-jira.title", spans = { ui.span(issue.title) } }),
		ui.node("row", { key = "facts", gap = "sm", align = "center", wrap = true }, facts),
		ui.node("row", { key = "actions", gap = "sm", align = "center", wrap = true }, {
			ui.button("Open in Jira", { key = "jira", size = "sm", icon = "globe", keys = { "o" }, actions = { click = "jira" } }),
			ui.button("Hand to agent", { key = "hand", size = "sm", icon = "forward", keys = { "h" }, actions = { click = "hand" } }),
			ui.button("Copy link", { key = "link", size = "sm", variant = "quiet", icon = "link", actions = { click = "link" } }),
		}),
		with(ui.kv(rows), { key = "details" }),
		ui.node("text", { key = "dh", role = "todo-jira.heading", spans = { ui.span("Description") } }),
		if issue.description ~= "" then with(ui.md(issue.description), { key = "description" })
			else ui.node("text", { key = "description", spans = { ui.span("No description.", "muted") } }),
		ui.node("text", { key = "ch", role = "todo-jira.heading", spans = { ui.span("Comments "), ui.span(tostring(#issue.comments), "muted") } }),
		ui.node("editor", {
			key = "draft", variant = "field", text = state.draft.text, cursor = Field.caret(state.draft),
			placeholder = "Add a comment…", maxLines = 10, readonly = state.sending,
			buttons = { { act = "comment", text = if state.sending then "Posting…" else "Save", variant = "primary", keys = { "ctrl", "enter" } } },
			actions = { outside = "blur" },
		}),
	}
	-- Newest first, as Jira lists them.
	local comments: { Node } = {}
	for i = #issue.comments, 1, -1 do
		local c = issue.comments[i]
		local id = "c" .. c.id
		table.insert(comments, ui.node("message", {
			key = id, variant = "flat", author = c.author, avatar = `layer.issue.comments.{id}.who`,
			time = c.created .. (if c.edited then " · edited" else ""),
		}, {
			ui.node("avatar", { key = "who", text = c.author }),
			ui.md(c.text),
		}))
	end
	table.insert(children, ui.node("col", { key = "comments" }, comments))
	if issue.memory and issue.memory ~= "" then
		table.insert(children, ui.node("section", { key = "memory", head = { ui.span("Memory note") }, collapsible = true, collapsed = true }, {
			ui.md(issue.memory),
			ui.button("Open the note", { key = "note", size = "sm", icon = "brain", actions = { click = "note" } }),
		}))
	end
	return ui.node("overlay", {
		key = "issue", side = "right", size = if state.cx.cols >= 160 then 0.44 else 0.7, modal = true,
		icon = icon, head = { ui.span(issue.key, "mono") },
		meta = issue.type .. (if issue.project_name ~= "" then " · " .. issue.project_name else ""),
		["end"] = "layer.issue.end", actions = { outside = "close" },
	}, children)
end

-- ------------------------------------------------------------------------------------------------ handlers

tern.on("message", function(ev: HostMessage, _cx: EffectCx): any
	local data = ev.data
	if type(data) ~= "table" then
		return nil
	end
	for _, state in panes do
		if state.closed then
			continue
		end
		if data.op == "show" then
			-- The window half's pane commands, with a pane already open: only the pane they focused switches.
			if state.cx.pane == data.pane then
				show(state, state.cx, if data.view == "history" then "history" else "board")
				render(state)
			end
		elseif data.op == "changed" then
			-- The window half wrote to Jira (Send to Jira, Fill).
			refresh(state)
			load_history(state)
		end
	end
	return data.op == "show" or data.op == "changed" or nil
end)

tern.block.define("board", {
	font = "sans",

	init = function(cx: BlockCx, args: { string }, saved: any): State
		local kept = if type(saved) == "table" then saved else {}
		local state: State = {
			cx = cx,
			view = if args[1] == "history" or (args[1] == nil and kept.view == "history") then "history" else "board",
			data = nil,
			by = {},
			loading = false,
			again = false,
			err = nil,
			fetched = nil,
			project = if type(kept.project) == "string" then kept.project else nil,
			selected = if type(kept.selected) == "string" then kept.selected else nil,
			open = nil,
			filter = Field.new(""),
			focus = nil,
			moved = {},
			offered = {},
			asked = {},
			draft = Field.new("", true),
			sending = false,
			backlog = kept.backlog == true,
			entries = {},
			entriesErr = nil,
			picked = nil,
			confirm = nil,
			refusal = nil,
			undoing = false,
			closed = false,
		}
		local cached = tern.kv.get(CACHE)
		if type(cached) == "table" and type(cached.board) == "table" and type(cached.issues) == "table"
			and (state.project == nil or cached.board.project == state.project) then
			adopt(state, cached)
		end
		for i = #panes, 1, -1 do
			if panes[i].closed then
				table.remove(panes, i)
			end
		end
		table.insert(panes, state)
		refresh(state)
		load_history(state)
		schedule(state)
		return state
	end,

	unmount = function(state: State, _cx: BlockCx)
		state.closed = true
	end,

	title = function(state: State): string?
		local waiting = 0
		for _, issue in state.by do
			if issue.category ~= "done" then
				waiting += 1
			end
		end
		return if waiting > 0 then `Jira · {waiting}` else "Jira"
	end,

	view = function(state: State, _cx: BlockCx): BlockView
		local columns = placed(state)
		local shown = 0
		for _, into in columns do
			shown += #into.issues
		end
		local children: { Node } = { head(state), nav(state, shown) }
		if state.err and state.data then
			-- Jira could not be read just now; what was read before stays on screen.
			table.insert(children, ui.card("Jira was not read", { ui.node("text", { spans = { ui.span(state.err) } }) }, { key = "stale", icon = "warn", tone = "warning" }))
		end
		local layer: Node? = nil
		if state.view == "history" then
			table.insert(children, history_view(state))
			layer = confirm_sheet(state)
		else
			table.insert(children, board_state(state, columns))
			layer = issue_sheet(state)
		end
		local keys: { { any } }
		if state.view == "history" then
			keys = { { { "tab" }, "board" }, { { "up", "down" }, "select" }, { { "u" }, "undo" }, { { "enter" }, "open in Jira" }, { { "r" }, "refresh" } }
		elseif state.focus == "draft" then
			keys = { { { "ctrl+enter" }, "save" }, { { "enter" }, "new line" }, { { "escape" }, "leave the field" } }
		elseif state.open then
			keys = { { { "c" }, "comment" }, { { "<", ">" }, "move" }, { { "o" }, "open in Jira" }, { { "h" }, "hand to agent" }, { { "escape" }, "close" } }
		else
			keys = { { { "left", "right", "up", "down" }, "select" }, { { "enter" }, "open" }, { { "<", ">" }, "move" }, { { "/" }, "filter" },
				{ { "o" }, "open in Jira" }, { { "h" }, "hand to agent" }, { { "b" }, "backlog" }, { { "tab" }, "history" }, { { "r" }, "refresh" } }
		end
		return {
			main = ui.node("col", { gap = "lg" }, children),
			dock = ui.col({ legend(keys) }),
			layer = if layer then ui.col({ layer }) else nil,
		}
	end,

	save = function(state: State): any
		return { selected = state.selected, view = state.view, project = state.project, backlog = state.backlog }
	end,

	event = function(state: State, ev: UiEvent, cx: BlockCx)
		local id = ev.id or ""
		local item = if type(ev.item) == "string" then ev.item else nil
		local value = if type(ev.value) == "string" then ev.value else nil
		if ev.ev == "focus" then
			if id == FILTER then
				focus(state, cx, "filter")
			elseif id == DRAFT and not state.sending then
				focus(state, cx, "draft")
			end
		elseif state.confirm then
			-- Only the question's own buttons count while it is up.
			if ev.ev == "action" and ev.act == "confirm" then
				undo(state)
			elseif ev.ev == "action" and ev.act == "cancel" and not state.undoing then
				state.confirm = nil
				state.refusal = nil
			end
		elseif ev.ev == "select" and id == NAV then
			show(state, cx, if item == "history" then "history" else "board")
		elseif ev.ev == "change" and id == PROJECT and value then
			state.project = value
			state.open = nil
			refresh(state)
		elseif ev.ev == "change" and id == STATUS and value then
			move(state, state.open, nil, value)
		elseif ev.ev == "toggle" and id == BACKLOG then
			state.backlog = ev.collapsed == false
		elseif state.view == "history" then
			if ev.ev == "select" and item then
				state.picked = item
			elseif ev.ev == "activate" and item then
				act_entry(state, cx, ACT_OPEN, item)
			elseif ev.ev == "action" and ev.act == "undo" then
				ask_undo(state, state.picked)
			elseif ev.ev == "action" and ev.act == "refresh" then
				refresh(state)
				load_history(state)
			elseif ev.ev == "action" and type(ev.act) == "string" then
				act_entry(state, cx, ev.act, item or state.picked)
			end
		elseif (ev.ev == "select" or ev.ev == "activate") and item then
			-- A row of the backlog: the issue's key ends its node id.
			open(state, cx, string.match(item, "([^%.]+)$"))
		elseif ev.ev == "action" then
			local name = ev.act
			if name == "refresh" then
				refresh(state)
			elseif name == "clear" then
				Field.clear(state.filter)
			elseif name == "blur" then
				if state.focus then
					focus(state, cx, nil)
				end
			elseif name == "open" then
				open(state, cx, value)
			elseif name == "close" then
				close(state, cx)
			elseif name == "comment" then
				send_comment(state)
			elseif name == "column" and value then
				-- The card menu's Move to: "<KEY>|<column index>".
				local key, index = string.match(value, "^(.-)|(%d+)$")
				local into = placed(state)[tonumber(index) or 0]
				if key and into then
					move(state, key, into.column, nil)
				end
			elseif name == "move" then
				-- A card dropped on a column, or on a card in it.
				local index, key = Board.dropped(id, item or "")
				local into = placed(state)[index or 0]
				if key and into then
					move(state, key, into.column, nil)
				end
			elseif name == "hand" or name == "jira" or name == "link" or name == "note" then
				act(state, cx, name, value or state.open or state.selected)
			end
		end
	end,

	key = function(state: State, key: Key, cx: BlockCx): boolean?
		local name = key.name
		-- A text field with the caret takes the keys first.
		if state.focus == "draft" then
			if name == "escape" then
				focus(state, cx, nil)
			elseif name == "enter" and (key.ctrl or key.meta) then
				send_comment(state)
			elseif key.ctrl or key.alt or key.meta or state.sending then
				return false
			elseif name == "enter" then
				Field.insert(state.draft, "\n")
			else
				return Field.key(state.draft, name, key.text)
			end
			return true
		elseif state.focus == "filter" then
			if name == "escape" then
				Field.clear(state.filter)
				focus(state, cx, nil)
			elseif name == "enter" or name == "down" then
				focus(state, cx, nil)
			elseif key.ctrl or key.alt or key.meta then
				return false
			elseif not Field.key(state.filter, name, key.text) then
				return false
			end
			-- The selection follows what the filter leaves.
			if not Board.find(placed(state), state.selected) then
				state.selected = Board.step(placed(state), nil, 0, 0)
			end
			return true
		end
		if key.ctrl or key.alt or key.meta then
			return false
		end
		local k = key.text or name
		if state.confirm then
			if state.undoing then
				return false
			elseif name == "escape" or (name == "enter" and state.refusal) then
				state.confirm = nil
				state.refusal = nil
			elseif name == "enter" then
				undo(state)
			else
				return false
			end
		elseif name == "tab" or k == "[" or k == "]" then
			show(state, cx, if state.view == "board" then "history" else "board")
		elseif state.view == "history" then
			if name == "up" or name == "down" or k == "k" or k == "j" then
				local ids: { string } = {}
				for _, entry in state.entries do
					table.insert(ids, entry.id)
				end
				state.picked = activity.step(ids, state.picked, if name == "up" or k == "k" then -1 else 1)
			elseif k == "r" then
				refresh(state)
				load_history(state)
			elseif k == "u" then
				ask_undo(state, state.picked)
			elseif name == "enter" then
				act_entry(state, cx, ACT_OPEN, state.picked)
			else
				return false
			end
		else
			local target = state.open or state.selected
			if k == "<" or k == "," or k == ">" or k == "." then
				local into = if target then Board.beside(placed(state), target, if k == "<" or k == "," then -1 else 1) else nil
				if not into then
					return false
				end
				move(state, target, into, nil)
			elseif k == "o" then
				act(state, cx, "jira", target)
			elseif k == "h" then
				act(state, cx, "hand", target)
			elseif k == "r" then
				refresh(state)
			elseif state.open then
				if name == "escape" then
					close(state, cx)
				elseif k == "c" then
					focus(state, cx, "draft")
				else
					return false
				end
			elseif name == "left" or name == "right" or name == "up" or name == "down" or k == "j" or k == "k" then
				local dx = if name == "left" then -1 elseif name == "right" then 1 else 0
				local dy = if name == "up" or k == "k" then -1 elseif name == "down" or k == "j" then 1 else 0
				state.selected = Board.step(placed(state), state.selected, dx, dy)
			elseif name == "enter" then
				open(state, cx, state.selected)
			elseif k == "/" then
				focus(state, cx, "filter")
			elseif k == "b" then
				state.backlog = not state.backlog
			else
				return false
			end
		end
		return true
	end,
})
