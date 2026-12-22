--!strict
-- `board` block: one pane, two views.
-- Cards: the Jira cards assigned to this account and every comment on each (author, date, text).
-- Activity: what this plugin wrote to Jira, newest first (the board's Send to Jira and Fill, and the agents' MCP
-- tools), each with Undo after a question that says what will change.
-- The pane writes to Jira only through Undo. "Hand to agent" is asked of the window half with a link
-- (`tern-todo-jira:hand/<KEY>`) opened in the window the click or key came from: the folder picker and
-- `cx.agents:start` exist only there.
-- Keys: a cards/activity, r refresh, up/down move; cards: d finished, h hand to agent, enter open in Jira;
-- activity: u undo, enter open in Jira.

local activity = require("./lib/activity")
local hand = require("./lib/hand")
local runner = require("./lib/runner")

local ui = tern.ui

local REFRESH_MS = 5 * 60 * 1000
local LANE_ORDER: { [string]: number } = { Doing = 1, Todo = 2, Done = 3 }
local LANE_TONE: { [string]: string } = { Doing = "accent", Todo = "muted", Done = "success" }
local ACT_HAND = "Hand to agent"
local ACT_OPEN = "Open in Jira"
local ACT_COPY = "Copy link"
local ACT_NOTE = "Open memory note"
local ACT_UNDO = "Undo"

type Entry = activity.Entry
type Comment = { id: string, author: string, mine: boolean, created: string, edited: boolean, text: string, url: string }
type Issue = {
	key: string, title: string, lane: string, status_name: string, updated: string,
	url: string, description: string, comments: { Comment },
	-- The card note in the vault (`jira/<KEY>.md`): its body and its path.
	memory: string?, note: string?,
}
type State = {
	cx: BlockCx,
	view: "cards" | "activity",
	issues: { Issue },
	loading: boolean,
	err: string?,
	fetched: number?,
	selected: string?,
	showDone: boolean,
	-- The activity log, newest first; `picked` is the selected row, `confirm` the write Undo is asking about,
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

local function visible(state: State): { Issue }
	local out: { Issue } = {}
	for _, issue in state.issues do
		if state.showDone or issue.lane ~= "Done" then
			table.insert(out, issue)
		end
	end
	table.sort(out, function(a, b)
		local la, lb = LANE_ORDER[a.lane] or 9, LANE_ORDER[b.lane] or 9
		if la ~= lb then
			return la < lb
		end
		return a.updated > b.updated
	end)
	return out
end

local function find(state: State, key: string?): Issue?
	for _, issue in state.issues do
		if issue.key == key then
			return issue
		end
	end
	return nil
end

local function refresh(state: State)
	if state.loading or state.closed then
		return
	end
	-- The first call happens in `init`: nothing is drawn here, the view already shows `loading`.
	state.loading = true
	run({ op = "overview" }, function(data, why)
		state.loading = false
		if why or type(data) ~= "table" then
			state.err = why or "Could not read the Jira reply."
		else
			state.issues = data
			state.err = nil
			state.fetched = os.time()
			local shown = visible(state)
			local current = find(state, state.selected)
			if current == nil or (current.lane == "Done" and not state.showDone) then
				state.selected = if shown[1] then shown[1].key else nil
			end
		end
		render(state)
	end)
end

-- Reads the log file through the backend: no Jira call, so it also works offline.
local function load_activity(state: State)
	if state.closed then
		return
	end
	run({ op = "activity" }, function(data, why)
		if why or type(data) ~= "table" then
			state.entriesErr = why or "Could not read the activity log."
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
		load_activity(state)
		schedule(state)
	end)
end

local function show(state: State, view: "cards" | "activity")
	state.view = view
	state.confirm = nil
	state.refusal = nil
	if view == "activity" then
		load_activity(state)
	end
end

local function last_comment(issue: Issue): string
	local c = issue.comments[#issue.comments]
	return if c then string.sub(c.created, 1, 10) else "—"
end

local function issue_table(state: State, issues: { Issue }): Node
	local rows: { TableRow } = {}
	for _, issue in issues do
		local mine = 0
		for _, c in issue.comments do
			if c.mine then
				mine += 1
			end
		end
		table.insert(rows, {
			id = issue.key,
			menu = { ACT_HAND, ACT_OPEN, ACT_NOTE, ACT_COPY },
			cells = {
				ui.span(issue.key, "mono"),
				issue.title,
				{ text = issue.status_name, dot = LANE_TONE[issue.lane] or "muted" },
				if #issue.comments == 0 then ui.span("0", "muted") else `{#issue.comments}` .. (if mine > 0 and mine < #issue.comments then ` ({mine} yours)` else ""),
				ui.span(last_comment(issue), "muted"),
			},
		})
	end
	return with(ui.table({
		{ id = "key", head = "Card", mono = true },
		{ id = "title", head = "Title", grow = 1 },
		{ id = "status", head = "Status", priority = -1 },
		{ id = "comments", head = "Comments", align = "end" },
		{ id = "last", head = "Last comment", priority = -2 },
	}, rows, {
		selectable = true,
		selected = state.selected,
		empty = if state.loading then "Reading Jira…" else "No open cards assigned to this account.",
	}), { key = "issues" })
end

local function detail(issue: Issue): Node
	local children: { Node } = {}
	if issue.memory and issue.memory ~= "" then
		table.insert(children, with(ui.section("Memory · jira/" .. issue.key .. ".md", { ui.md(issue.memory) }), { key = "memory" }))
	end
	if issue.description ~= "" then
		table.insert(children, with(ui.section("Description", { ui.md(issue.description) }), { key = "desc", collapsed = true }))
	end
	if #issue.comments == 0 then
		table.insert(children, ui.text({ ui.span("This card has no comments.", "muted") }))
	end
	-- Newest comment on top: a card's latest state is visible at a glance.
	for i = #issue.comments, 1, -1 do
		local c = issue.comments[i]
		local head: { Span | string } = { ui.span(c.author, "strong") }
		if c.mine then
			table.insert(head, ui.span(" · you", "accent"))
		end
		local meta = c.created .. (if c.edited then " · edited" else "")
		table.insert(children, with(ui.card(head, { ui.md(c.text) }, { meta = meta }), { key = "c" .. c.id }))
	end
	local title: { Span | string } = { ui.span(issue.key, "mono"), " " .. issue.title }
	return with(ui.card(title, children, {
		meta = `{issue.status_name} · {#issue.comments} comments`,
	}), { key = "detail:" .. issue.key })
end

local function activity_table(state: State): Node
	local rows: { TableRow } = {}
	for _, entry in state.entries do
		local menu: { string } = {}
		if activity.undoable(entry) then
			table.insert(menu, ACT_UNDO)
		end
		if find(state, entry.key) then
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
	return with(ui.table({
		{ id = "when", head = "When" },
		{ id = "key", head = "Card", mono = true },
		{ id = "what", head = "What", grow = 1 },
		{ id = "by", head = "By" },
		{ id = "state", head = "", priority = -1 },
	}, rows, {
		selectable = true,
		selected = state.picked,
		empty = "Nothing was written to Jira from Tern yet.",
	}), { key = "activity" })
end

-- The question Undo asks first: the write, and what taking it back will change. When the backend then refuses
-- (the card changed in Jira since, no transition leads back), the same sheet says so in the backend's words.
local function confirm_layer(state: State): Node?
	local entry = state.confirm
	if entry == nil then
		return nil
	end
	local refusal = state.refusal
	local buttons: { Node } = { ui.button(if refusal then "Close" else "Keep", { variant = "quiet", keys = { "esc" }, actions = { click = "cancel" } }) }
	if not refusal then
		table.insert(buttons, ui.button("Undo in Jira", { variant = "danger", keys = { "enter" }, busy = state.undoing, actions = { click = "confirm" } }))
	end
	return ui.col({
		ui.node("overlay", {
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
		}),
	})
end

local function status_line(state: State, issues: { Issue }): Node
	local spans: { Span | string } = {}
	if state.view == "activity" then
		table.insert(spans, ui.span(`{#state.entries} writes to Jira`, "muted"))
		table.insert(spans, ui.span("   a cards · r refresh · u undo", "dim"))
		return with(ui.text(spans), { key = "status" })
	end
	local done = 0
	for _, issue in state.issues do
		if issue.lane == "Done" then
			done += 1
		end
	end
	table.insert(spans, ui.span(`{#issues} cards`, "muted"))
	if not state.showDone and done > 0 then
		table.insert(spans, ui.span(` · {done} finished hidden`, "muted"))
	end
	if state.loading then
		table.insert(spans, ui.span(" · refreshing", "muted"))
	elseif state.fetched then
		table.insert(spans, ui.span(" · " .. os.date("%H:%M", state.fetched), "muted"))
	end
	table.insert(spans, ui.span("   a activity · r refresh · d finished · h hand to agent", "dim"))
	return with(ui.text(spans), { key = "status" })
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
			-- The card changed in Jira.
			refresh(state)
		end
		load_activity(state)
	end)
end

-- `cx` is the one the event or key came with: what it opens or copies acts in the window that sent it, and
-- only there.
local function act(state: State, cx: BlockCx, name: string, key: string?)
	local issue = find(state, key)
	if issue == nil then
		return
	end
	if name == ACT_HAND then
		-- Claimed by the window half's link route, which asks for the folder and starts the agent.
		cx:open(hand.link(issue.key))
	elseif name == ACT_OPEN then
		cx:open(issue.url)
	elseif name == ACT_COPY then
		cx:copy(issue.url)
	elseif name == ACT_NOTE and issue.note then
		cx:open(issue.note)
	end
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
		act(state, cx, ACT_OPEN, entry.key)
	end
end

-- Moves the selection of the view shown by `delta` rows.
local function step(state: State, delta: number)
	local ids: { string } = {}
	if state.view == "activity" then
		for _, entry in state.entries do
			table.insert(ids, entry.id)
		end
		state.picked = activity.step(ids, state.picked, delta)
	else
		for _, issue in visible(state) do
			table.insert(ids, issue.key)
		end
		state.selected = activity.step(ids, state.selected, delta)
	end
end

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
				show(state, if data.view == "activity" then "activity" else "cards")
				render(state)
			end
		elseif data.op == "changed" then
			-- The window half wrote to Jira (Send to Jira, Fill).
			refresh(state)
			load_activity(state)
		end
	end
	return data.op == "show" or data.op == "changed" or nil
end)

tern.block.define("board", {
	init = function(cx: BlockCx, args: { string }, saved: any): State
		local kept = if type(saved) == "table" then saved else {}
		local state: State = {
			cx = cx,
			view = if args[1] == "activity" or (args[1] == nil and kept.view == "activity") then "activity" else "cards",
			issues = {},
			loading = false,
			err = nil,
			fetched = nil,
			selected = if type(kept.selected) == "string" then kept.selected else nil,
			showDone = kept.showDone == true,
			entries = {},
			entriesErr = nil,
			picked = nil,
			confirm = nil,
			refusal = nil,
			undoing = false,
			closed = false,
		}
		for i = #panes, 1, -1 do
			if panes[i].closed then
				table.remove(panes, i)
			end
		end
		table.insert(panes, state)
		refresh(state)
		load_activity(state)
		schedule(state)
		return state
	end,

	unmount = function(state: State, _cx: BlockCx)
		state.closed = true
	end,

	title = function(state: State): string?
		local open = 0
		for _, issue in state.issues do
			if issue.lane ~= "Done" then
				open += 1
			end
		end
		return if open > 0 then `Jira · {open}` else "Jira"
	end,

	view = function(state: State, _cx: BlockCx): BlockView
		local issues = visible(state)
		local children: { Node } = { status_line(state, issues) }
		if state.view == "activity" then
			if state.entriesErr then
				table.insert(children, with(ui.text({ ui.span("⚠ " .. state.entriesErr, "warning") }), { key = "err" }))
			end
			table.insert(children, activity_table(state))
			return { main = ui.col(children), layer = confirm_layer(state) }
		end
		if state.err then
			table.insert(children, with(ui.text({ ui.span("⚠ " .. state.err, "warning") }), { key = "err" }))
		end
		if state.loading and #state.issues == 0 then
			table.insert(children, ui.progress(nil, "Reading Jira cards and comments"))
		else
			table.insert(children, issue_table(state, issues))
			local selected = find(state, state.selected)
			if selected then
				table.insert(children, detail(selected))
			end
		end
		return { main = ui.col(children) }
	end,

	save = function(state: State): any
		return { selected = state.selected, showDone = state.showDone, view = state.view }
	end,

	event = function(state: State, ev: UiEvent, cx: BlockCx)
		local item = if type(ev.item) == "string" then ev.item else nil
		if state.confirm then
			-- Only the question's own buttons count while it is up.
			if ev.ev == "action" and ev.act == "confirm" then
				undo(state)
			elseif ev.ev == "action" and ev.act == "cancel" and not state.undoing then
				state.confirm = nil
				state.refusal = nil
			end
		elseif state.view == "activity" then
			if ev.ev == "select" and item then
				state.picked = item
			elseif ev.ev == "activate" and item then
				act_entry(state, cx, ACT_OPEN, item)
			elseif ev.ev == "action" and type(ev.act) == "string" then
				act_entry(state, cx, ev.act, item or state.picked)
			end
		elseif ev.ev == "select" and item then
			state.selected = item
		elseif ev.ev == "activate" and item then
			act(state, cx, ACT_OPEN, item)
		elseif ev.ev == "action" and type(ev.act) == "string" then
			act(state, cx, ev.act, item or state.selected)
		end
	end,

	key = function(state: State, key: Key, cx: BlockCx): boolean?
		if key.ctrl or key.alt or key.meta then
			return false
		end
		local k = key.text or key.name
		if state.confirm then
			if state.undoing then
				return false
			elseif key.name == "escape" or (key.name == "enter" and state.refusal) then
				state.confirm = nil
				state.refusal = nil
			elseif key.name == "enter" then
				undo(state)
			else
				return false
			end
		elseif k == "a" then
			show(state, if state.view == "activity" then "cards" else "activity")
		elseif key.name == "up" or key.name == "down" then
			step(state, if key.name == "up" then -1 else 1)
		elseif state.view == "activity" then
			if k == "r" then
				load_activity(state)
			elseif k == "u" then
				ask_undo(state, state.picked)
			elseif key.name == "enter" then
				act_entry(state, cx, ACT_OPEN, state.picked)
			else
				return false
			end
		elseif k == "r" then
			refresh(state)
		elseif k == "d" then
			state.showDone = not state.showDone
		elseif k == "h" then
			act(state, cx, ACT_HAND, state.selected)
		elseif key.name == "enter" then
			act(state, cx, ACT_OPEN, state.selected)
		else
			return false
		end
		return true
	end,
})
