--!strict
-- `panel` block: the vault's suggestion inbox (inbox/), today's note, and search over the vault's notes.
-- Accept / Reject run the vault's `.tools/inbox.py`, which edits the note and commits; search asks the vault's own
-- MCP server (`.tools/hafiza_mcp.py`, one `memory_search` call). This block never writes to the vault itself.
-- Inbox keys: r refresh, a accept the selected suggestion, x reject it, / search.
-- Search keys: Enter searches (in the query line) or opens the selected note, ↑/↓ select, / edits the query,
-- Escape returns to the inbox.

local Inbox = require("./lib/inbox")
local Search = require("./lib/search")
local Vault = require("./lib/vault")

local ui = tern.ui

local REFRESH_MS = 60 * 1000
local SEARCH_LIMIT = 20
local SEARCH_TIMEOUT_MS = 30000
local CONFIG_BYTES = 4096
local QUERY_KEY = "query"
local QUERY_ID = "main." .. QUERY_KEY
local ACT_ACCEPT = "Accept"
local ACT_REJECT = "Reject"
local ACT_OPEN = "Open target note"
local ACT_OPEN_NOTE = "Open note"

type Proposal = Inbox.Proposal
type State = {
	cx: BlockCx,
	items: { Proposal },
	today: string,
	loading: boolean,
	busy: boolean,
	err: string?,
	selected: string?,
	closed: boolean,
	-- search
	mode: "inbox" | "search",
	query: string,
	-- Whether keys edit the query line (else they act on the results).
	typing: boolean,
	results: { Search.Row },
	result: string?,
	-- The query the results answer, nil before the first search.
	searched: string?,
	searching: boolean,
	-- The query of the search that is running, so the same one is not started twice.
	asking: string?,
	search_err: string?,
	seq: number,
	-- A focus op owed to the next view: the query line, or no field.
	focus: ("query" | "none")?,
}

-- The live blocks by pane id, for the window half's "Memory: search" command.
local panes: { [number]: State } = {}

-- The vault's folder, or nil and the sentence to show. A config.json that exists but cannot be read is the
-- problem shown, never a reason to open a default vault.
local function vault(): (string?, string?)
	local file = tern.plugin.data .. "/config.json"
	local setting: string?, problem: string? = nil, nil
	if tern.fs.exists(file) then
		local ok, text = pcall(tern.fs.read, file, CONFIG_BYTES)
		if ok then
			setting, problem = Vault.setting(text, tern.json.decode)
		else
			problem = "could not be read (" .. tostring(text) .. ")"
		end
		if problem then
			problem = file .. " " .. problem
		end
	end
	return Vault.find({
		env = tern.getenv("HAFIZA_DIR"),
		config = setting,
		problem = problem,
		home = tern.getenv("USERPROFILE") or tern.getenv("HOME"),
		drive = tern.getenv("SystemDrive"),
	}, tern.fs.exists)
end

local function with(node: Node, props: { [string]: any }): Node
	local p: { [string]: any } = node.p or {}
	for k, v in props do
		p[k] = v
	end
	node.p = p
	return node
end

local function render(state: State)
	if not state.closed and not pcall(state.cx.render, state.cx) then
		state.closed = true
	end
end

-- Runs `python -B <script> <args>` in the vault's `.tools`; `done(result, err)` gets the process result, or why
-- nothing ran.
local function python(script: string, args: { string }, stdin: string?, timeout_ms: number, done: (ProcessResult?, string?) -> ())
	local root, why = vault()
	if root == nil then
		done(nil, why)
		return
	end
	local argv = { tern.getenv("HAFIZA_PYTHON") or "python", "-B", script }
	for _, a in args do
		table.insert(argv, a)
	end
	local ok, err = pcall(function()
		tern.process.run(argv, {
			cwd = root .. "/.tools", timeout_ms = timeout_ms, stdin = stdin,
			env = { PYTHONIOENCODING = "utf-8", HAFIZA_DIR = root },
		}, function(result: ProcessResult, _)
			done(result, nil)
		end)
	end)
	if not ok then
		done(nil, `Could not start Python: {err}`)
	end
end

-- `inbox.py <args>` → (data, error).
local function run(args: { string }, done: (any, string?) -> ())
	python("inbox.py", args, nil, 60000, function(result, err)
		if result == nil then
			done(nil, err)
			return
		end
		local decoded, reply = pcall(tern.json.decode, result.stdout)
		if result.status ~= 0 or not decoded or type(reply) ~= "table" then
			done(nil, "Vault tool did not respond: " .. string.sub(result.stderr, -200))
		else
			done(reply.data, reply.error)
		end
	end)
end

local function refresh(state: State)
	if state.loading or state.closed then
		return
	end
	state.loading = true
	run({ "list" }, function(items, err)
		run({ "today" }, function(today, err2)
			state.loading = false
			state.err = err or err2
			if type(items) == "table" then
				state.items = Inbox.items(items)
			end
			state.today = if type(today) == "table" and type(today.text) == "string" then today.text else ""
			state.selected = Inbox.keep(state.items, state.selected)
			render(state)
		end)
	end)
end

local function schedule(state: State)
	tern.timer(REFRESH_MS, function()
		if state.closed then
			return
		end
		refresh(state)
		schedule(state)
	end)
end

local function open_file(state: State, file: (vault: string) -> string)
	local root, why = vault()
	if root == nil then
		state.cx:toast("error", "Memory: no vault", why)
		return
	end
	state.cx:open(file(root))
end

local function act(state: State, name: string, file: string?)
	local item = Inbox.find(state.items, file)
	if item == nil or state.busy then
		return
	end
	if name == ACT_OPEN then
		open_file(state, function(root)
			return Inbox.target_file(root, item)
		end)
		return
	end
	local verb = if name == ACT_ACCEPT then "accept" elseif name == ACT_REJECT then "reject" else nil
	if verb == nil then
		return
	end
	state.busy = true
	run({ verb, item.file }, function(result, err)
		state.busy = false
		if err then
			state.cx:toast("error", "Memory: action failed", err)
		else
			local what = if verb == "accept" then `applied to {item.target}` else "suggestion deleted"
			state.cx:toast("success", "Memory: " .. what, if type(result) == "table" and result.warning then result.warning else nil)
		end
		refresh(state)
	end)
end

-- ---------------------------------------------------------------- search

local function edit_query(state: State)
	state.mode = "search"
	state.typing = true
	state.focus = "query"
end

local function leave_query(state: State)
	state.typing = false
	state.focus = "none"
end

-- One `memory_search` call to the vault's server; a newer search makes an older answer void. Returns false when
-- nothing was started: an empty query, or the same query is still being answered.
local function search(state: State): boolean
	local query = Search.trim(state.query)
	if query == "" or (state.searching and state.asking == query) then
		return false
	end
	state.seq += 1
	local seq = state.seq
	state.searching = true
	state.asking = query
	state.search_err = nil
	local request = tern.json.encode(Search.request(query, SEARCH_LIMIT)) .. "\n"
	python("hafiza_mcp.py", {}, request, SEARCH_TIMEOUT_MS, function(result, err)
		if seq ~= state.seq or state.closed then
			return
		end
		state.searching = false
		state.asking = nil
		state.searched = query
		local answer: Search.Answer = if result == nil then { err = err }
			elseif result.timed_out then { err = "Vault search timed out." }
			else Search.answer(result.status, result.stdout, result.stderr, tern.json.decode)
		state.search_err = answer.err
		state.results = answer.rows or {}
		state.result = Search.keep(state.results, state.result)
		render(state)
	end)
	return true
end

local function open_result(state: State, path: string?)
	if path == nil then
		return
	end
	open_file(state, function(root)
		return Search.file(root, path)
	end)
end

-- ---------------------------------------------------------------- views

local function inbox_table(state: State): Node
	local rows: { TableRow } = {}
	for _, row in Inbox.rows(state.items) do
		table.insert(rows, {
			id = row.id,
			menu = { ACT_ACCEPT, ACT_REJECT, ACT_OPEN },
			cells = {
				ui.span(row.when, "muted"),
				ui.span(row.target, "mono"),
				{ badge = { text = row.kind, tone = row.tone } },
				row.text,
			},
		})
	end
	return with(ui.table({
		{ id = "when", head = "When", priority = -1 },
		{ id = "target", head = "Target", mono = true },
		{ id = "kind", head = "Kind" },
		{ id = "text", head = "Suggestion", grow = 1 },
	}, rows, {
		selectable = true,
		selected = state.selected,
		empty = if state.loading then "Loading…" else "No pending suggestions.",
	}), { key = "inbox" })
end

local function detail(item: Proposal): Node
	local children: { Node } = {
		ui.md(item.text),
		ui.kv({ { "Why", item.why }, { "Source", ui.span(item.source, "mono") }, { "File", ui.span(item.file, "mono") } }),
	}
	if item.kind == "rule" then
		table.insert(children, ui.text({ ui.span("Rule ideas do not go to the rule files automatically; if accepted they are written to rules-accepted.md and you move them to agent-rules yourself.", "muted") }))
	end
	local buttons = ui.row({
		ui.button(ACT_ACCEPT, { variant = "primary", size = "sm", keys = { "a" }, actions = { click = "accept" } }),
		ui.button(ACT_REJECT, { variant = "danger", size = "sm", keys = { "x" }, actions = { click = "reject" } }),
	})
	table.insert(children, buttons)
	local head: { Span | string } = { ui.span(Inbox.label(item.kind), "strong"), " · " .. item.target }
	return with(ui.card(head, children, {
		meta = item.when,
	}), { key = "detail:" .. item.file })
end

local function inbox_view(state: State): { Node }
	local children: { Node } = {
		with(ui.text({
			ui.span(`{#state.items} suggestions pending`, "muted"),
			ui.span("   r refresh · a accept · x reject · / search · right-click: open target note", "dim"),
		}), { key = "status" }),
	}
	if state.err then
		table.insert(children, with(ui.text({ ui.span("⚠ " .. state.err, "warning") }), { key = "err" }))
	end
	table.insert(children, inbox_table(state))
	local item = Inbox.find(state.items, state.selected)
	if item then
		table.insert(children, detail(item))
	end
	local today = if state.today ~= "" then state.today else "_No entry for today yet._"
	table.insert(children, with(ui.section("Today", { ui.md(today) }), { key = "today" }))
	return children
end

local function search_view(state: State): { Node }
	local count = if state.searched == nil then "Search the vault"
		elseif #state.results == 1 then `1 note for "{state.searched}"`
		else `{#state.results} notes for "{state.searched}"`
	local hint = if state.typing then "   enter search · esc inbox" else "   enter open · ↑↓ select · / edit query · r search again · esc inbox"
	local children: { Node } = {
		with(ui.text({ ui.span(count, "muted"), ui.span(hint, "dim") }), { key = "status" }),
		ui.node("input", {
			key = QUERY_KEY,
			text = state.query,
			placeholder = "Words to find in paths, titles and text",
			prompt = { ui.span("/ ", "muted") },
		}),
	}
	if state.search_err then
		table.insert(children, with(ui.text({ ui.span("⚠ " .. state.search_err, "warning") }), { key = "err" }))
	end
	local rows: { TableRow } = {}
	for _, row in state.results do
		table.insert(rows, {
			id = row.path,
			menu = { ACT_OPEN_NOTE },
			cells = { ui.span(row.path, "mono"), row.title, ui.span(row.summary, "muted") },
		})
	end
	table.insert(children, with(ui.table({
		{ id = "path", head = "Path", mono = true },
		{ id = "title", head = "Title" },
		{ id = "summary", head = "Summary", grow = 1, priority = -1 },
	}, rows, {
		selectable = true,
		selected = state.result,
		empty = if state.searching then "Searching…"
			elseif state.search_err then "Search failed."
			elseif state.searched == nil then "Type a query and press Enter."
			else "No notes match.",
	}), { key = "results" }))
	return children
end

-- ---------------------------------------------------------------- keys

local function search_key(state: State, key: Key): boolean
	local plain = not (key.ctrl or key.alt or key.meta)
	if plain and key.name == "escape" then
		state.mode = "inbox"
		leave_query(state)
		return true
	end
	if state.typing then
		if plain and key.name == "enter" then
			if Search.trim(state.query) == "" then
				return false
			end
			leave_query(state)
			search(state)
			return true
		elseif plain and (key.name == "down" or key.name == "tab") then
			if #state.results == 0 then
				return false
			end
			leave_query(state)
			return true
		end
		local edited = Search.edit(state.query, key)
		if edited == nil or edited == state.query then
			return false
		end
		state.query = edited
		return true
	end
	if not plain then
		return false
	end
	local k = key.text or key.name
	if key.name == "enter" then
		open_result(state, state.result)
	elseif k == "/" then
		edit_query(state)
	elseif key.name == "down" or k == "j" then
		state.result = Search.move(state.results, state.result, 1)
	elseif key.name == "up" or k == "k" then
		state.result = Search.move(state.results, state.result, -1)
	elseif k == "r" then
		return search(state)
	else
		return false
	end
	return true
end

local function inbox_key(state: State, key: Key): boolean
	if key.ctrl or key.alt or key.meta then
		return false
	end
	local k = key.text or key.name
	if k == "r" then
		refresh(state)
	elseif k == "a" then
		act(state, ACT_ACCEPT, state.selected)
	elseif k == "x" then
		act(state, ACT_REJECT, state.selected)
	elseif k == "/" then
		edit_query(state)
	else
		return false
	end
	return true
end

tern.block.define("panel", {
	-- `args[1] == "search"` (the "Memory: search" command) starts in the query line.
	init = function(cx: BlockCx, args: { string }, saved: any): State
		local state: State = {
			cx = cx, items = {}, today = "", loading = false, busy = false, err = nil, selected = nil, closed = false,
			mode = "inbox", query = if type(saved) == "table" and type(saved.query) == "string" then saved.query else "",
			typing = false, results = {}, result = nil, searched = nil, searching = false, asking = nil, search_err = nil,
			seq = 0,
			focus = nil,
		}
		if saved == nil and args[1] == "search" then
			edit_query(state)
		end
		panes[cx.pane] = state
		refresh(state)
		schedule(state)
		return state
	end,

	unmount = function(state: State, cx: BlockCx)
		state.closed = true
		if panes[cx.pane] == state then
			panes[cx.pane] = nil
		end
	end,

	-- The last query outlives a reload; results are searched again on demand.
	save = function(state: State): any
		return { query = state.query }
	end,

	title = function(state: State): string?
		return if #state.items > 0 then `Memory · {#state.items}` else "Memory"
	end,

	view = function(state: State, cx: BlockCx): BlockView
		-- A `cx:frame` sent from `view` follows the frame of this view's changes, so the op can name the query line
		-- this render adds.
		if state.focus then
			cx:frame({ { "focus", if state.focus == "query" then QUERY_ID else tern.json.null } :: { any } })
			state.focus = nil
		end
		return { main = ui.col(if state.mode == "search" then search_view(state) else inbox_view(state)) }
	end,

	event = function(state: State, ev: UiEvent, _cx: BlockCx)
		if state.mode == "search" then
			if ev.ev == "focus" and ev.id == QUERY_ID then
				edit_query(state)
			elseif ev.ev == "select" and type(ev.item) == "string" then
				state.result = ev.item
				if state.typing then
					leave_query(state)
				end
			elseif (ev.ev == "activate" or (ev.ev == "action" and ev.act == ACT_OPEN_NOTE)) and type(ev.item) == "string" then
				state.result = ev.item
				open_result(state, ev.item)
			end
			return
		end
		if ev.ev == "select" and type(ev.item) == "string" then
			state.selected = ev.item
		elseif ev.ev == "action" and ev.act == "accept" then
			act(state, ACT_ACCEPT, state.selected)
		elseif ev.ev == "action" and ev.act == "reject" then
			act(state, ACT_REJECT, state.selected)
		elseif ev.ev == "action" and type(ev.act) == "string" then
			act(state, ev.act, if type(ev.item) == "string" then ev.item else state.selected)
		end
	end,

	key = function(state: State, key: Key, _cx: BlockCx): boolean?
		if state.mode == "search" then
			return search_key(state, key)
		end
		return inbox_key(state, key)
	end,
})

-- `{ op = "search", pane = <pane id> }` from the window half: that pane shows its query line.
tern.on("message", function(ev: HostMessage, _cx: EffectCx): any
	local data = ev.data
	if type(data) ~= "table" or data.op ~= "search" then
		return nil
	end
	local state = panes[data.pane]
	if state == nil or state.closed then
		return false
	end
	edit_query(state)
	render(state)
	return true
end)
