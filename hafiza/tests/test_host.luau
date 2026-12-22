--!strict
-- Block end to end: host.luau under a stub runtime; the test supplies the process results.
local serde = require("@lune/serde")
local check = require("./check")
local stub = require("./host_stub")

local ROOT = "hafiza"
local VAULT = "D:/vault"

local function key(name: string, text: string?): any
	return { name = name, text = text, ctrl = false, alt = false, meta = false, shift = false }
end

local function has(text: string, part: string): boolean
	return string.find(text, part, 1, true) ~= nil
end

local function reply(text: string, is_error: boolean?): string
	return serde.encode("json", {
		jsonrpc = "2.0", id = 1, result = { content = { { type = "text", text = text } }, isError = is_error == true },
	}) .. "\n"
end

-- A host with a vault at VAULT and a started block whose first inbox refresh answered `items`.
local function started(items: any, args: { string }?): (stub.Harness, any)
	local h = stub.host(ROOT)
	h.env.HAFIZA_DIR = VAULT
	local state = h.start(args)
	h.finish(h.procs[1], { data = { data = items } })
	h.finish(h.procs[2], { data = { data = { text = "" } } })
	return h, state
end

local function type_text(h: stub.Harness, state: any, text: string)
	for ch in string.gmatch(text, utf8.charpattern) do
		h.blocks.panel.key(state, key(if ch == " " then "space" else ch, ch), h.cx)
	end
end

local ITEMS = {
	{ file = "inbox/20260102-101500-jira-task-1-summary.md", target = "jira/TASK-1", kind = "summary", source = "commit:abc123",
		why = "tests passed", text = "Recovery done.", when = "2026-01-02 10:15" },
}

-- The inbox still lists, selects and opens the target note
do
	local h, state = started(ITEMS)
	check.same(h.procs[1].argv, { "python", "-B", "inbox.py", "list" }, "the inbox is read through the vault's tool")
	check.eq(h.procs[1].opts.cwd, VAULT .. "/.tools", "in the vault's .tools")
	local text = h.text(state)
	check.truthy(has(text, "1 suggestions pending") and has(text, "Recovery done."), "the proposal is listed")
	check.eq(h.blocks.panel.title(state), "Memory · 1", "the title counts proposals")
	h.blocks.panel.event(state, { ev = "action", act = "Open target note", item = ITEMS[1].file }, h.cx)
	check.same(h.opened, { VAULT .. "/jira/TASK-1.md" }, "Open target note opens the note in the vault")
end

-- Search: / opens the query line, Enter asks the server once, the answer becomes rows, Enter opens the selection
do
	local h, state = started(ITEMS)
	local panel = h.blocks.panel
	check.eq(panel.key(state, key("/", "/"), h.cx), true, "/ is taken")
	local text = h.text(state)
	check.truthy(has(text, "Type a query and press Enter."), "the query line opens with its hint")
	check.eq(has(text, "Recovery done."), false, "the inbox is not drawn under the search")
	check.same(h.ops, { { "focus", "main.query" } }, "the query line gets the caret")

	type_text(h, state, "ışık a")
	check.eq(panel.key(state, key("a", "a"), h.cx), true, "letters that are inbox keys type into the query")
	panel.key(state, key("backspace"), h.cx)
	panel.key(state, key("backspace"), h.cx)
	check.truthy(has(h.text(state), "[ışık ]"), "the line shows what was typed")
	check.eq(#h.procs, 2, "typing starts no search and no inbox action")

	panel.key(state, key("enter"), h.cx)
	check.eq(#h.procs, 3, "Enter asks the server once")
	local proc = h.procs[3]
	check.same(proc.argv, { "python", "-B", "hafiza_mcp.py" }, "the vault's own server")
	check.eq(proc.opts.cwd, VAULT .. "/.tools", "run in the vault's .tools")
	check.eq(proc.opts.env.HAFIZA_DIR, VAULT, "told which vault to search")
	check.eq(string.sub(proc.opts.stdin, -1), "\n", "the request is one line")
	check.same(serde.decode("json", proc.opts.stdin).params, { name = "memory_search", arguments = { query = "ışık", limit = 20 } },
		"one memory_search call with the trimmed query")
	check.truthy(has(h.text(state), "Searching…"), "waiting is shown")

	h.finish(proc, { stdout = reply("- cards/fact/isik-olcumu-a1.md · IŞIK ÖLÇÜMÜ — Every morning.\n- projects/lamp.md · lamp") })
	text = h.text(state)
	check.truthy(has(text, "2 notes for \"ışık\""), "the count names the query")
	check.truthy(has(text, "cards/fact/isik-olcumu-a1.md") and has(text, "IŞIK ÖLÇÜMÜ") and has(text, "Every morning."), "path, title and summary are listed")
	check.truthy(has(text, "projects/lamp.md"), "every row is listed")
	check.same(h.ops[#h.ops], { "focus", stub.NULL }, "the caret left the query line")

	panel.key(state, key("down"), h.cx)
	panel.key(state, key("enter"), h.cx)
	check.same(h.opened, { VAULT .. "/projects/lamp.md" }, "Enter opens the selected result's note")
	panel.event(state, { ev = "activate", id = "main.results", item = "cards/fact/isik-olcumu-a1.md" }, h.cx)
	check.eq(h.opened[2], VAULT .. "/cards/fact/isik-olcumu-a1.md", "a double click opens that row")
	check.eq(#h.procs, 3, "opening searches nothing")

	-- Escape returns to the inbox; the query and its results are kept while the pane lives
	panel.key(state, key("escape"), h.cx)
	check.truthy(has(h.text(state), "Recovery done."), "Escape shows the inbox again")
	check.eq(panel.key(state, key("a", "a"), h.cx), true, "inbox keys work again")
	check.same(h.procs[4].argv, { "python", "-B", "inbox.py", "accept", ITEMS[1].file }, "a accepts the selected proposal")
	panel.key(state, key("/", "/"), h.cx)
	text = h.text(state)
	check.truthy(has(text, "[ışık ]") and has(text, "projects/lamp.md"), "the last query and its results are still there")
	check.same(panel.save(state), { query = "ışık " }, "the query is what a reload restores")
end

-- No match is an empty state, not an error; a refused or broken call is an error line
do
	local h, state = started({})
	local panel = h.blocks.panel
	panel.key(state, key("/", "/"), h.cx)
	panel.key(state, key("enter"), h.cx)
	check.eq(#h.procs, 2, "an empty query asks nothing")

	type_text(h, state, "zz")
	panel.key(state, key("enter"), h.cx)
	h.finish(h.procs[3], { stdout = reply("No notes match.") })
	local text = h.text(state)
	check.truthy(has(text, "No notes match."), "no match is the table's empty state")
	check.eq(has(text, "⚠"), false, "and no error line")
	panel.key(state, key("enter"), h.cx)
	check.same(h.opened, {}, "Enter with no result opens nothing")

	panel.key(state, key("r", "r"), h.cx)
	h.finish(h.procs[4], { stdout = reply("Error: query needs at least one word of two letters or more", true) })
	text = h.text(state)
	check.truthy(has(text, "⚠ query needs at least one word of two letters or more"), "a failed call is an error line")
	check.eq(has(text, "No notes match."), false, "a failure is not reported as no match")

	panel.key(state, key("r", "r"), h.cx)
	h.finish(h.procs[5], { status = 1, stderr = "python: can't open file 'hafiza_mcp.py'\n" })
	check.truthy(has(h.text(state), "⚠ Vault search did not answer: python: can't open file 'hafiza_mcp.py'"), "a server that did not start is an error line")

	panel.key(state, key("r", "r"), h.cx)
	h.finish(h.procs[6], { timed_out = true, status = 1 })
	check.truthy(has(h.text(state), "⚠ Vault search timed out."), "a timeout is an error line")
end

-- A newer search makes an older answer void
do
	local h, state = started({})
	local panel = h.blocks.panel
	panel.key(state, key("/", "/"), h.cx)
	type_text(h, state, "pump")
	panel.key(state, key("enter"), h.cx)
	panel.key(state, key("/", "/"), h.cx)
	type_text(h, state, " valve")
	panel.key(state, key("enter"), h.cx)
	h.finish(h.procs[4], { stdout = reply("- cards/fact/valve-b2.md · Pump valve") })
	h.finish(h.procs[3], { stdout = reply("- cards/fact/pump-b1.md · Pump\n- cards/fact/valve-b2.md · Pump valve") })
	local text = h.text(state)
	check.truthy(has(text, "1 note for \"pump valve\""), "the rows are the last query's")
	check.eq(has(text, "cards/fact/pump-b1.md"), false, "the late answer of the older query is dropped")
end

-- While a query is being answered, asking it again starts nothing; another query, or the same one later, does
do
	local h, state = started({})
	local panel = h.blocks.panel
	panel.key(state, key("/", "/"), h.cx)
	type_text(h, state, "pump")
	panel.key(state, key("enter"), h.cx)
	check.eq(#h.procs, 3, "the search started")
	check.eq(panel.key(state, key("r", "r"), h.cx), false, "r changes nothing while that query runs")
	panel.key(state, key("/", "/"), h.cx)
	type_text(h, state, " ")
	panel.key(state, key("enter"), h.cx)
	check.eq(#h.procs, 3, "neither r nor Enter started a second process for the same query")
	check.truthy(has(h.text(state), "Searching…"), "the running search is still awaited")

	h.finish(h.procs[3], { stdout = reply("- cards/fact/pump-b1.md · Pump") })
	check.truthy(has(h.text(state), "cards/fact/pump-b1.md"), "its answer is shown")
	check.eq(panel.key(state, key("r", "r"), h.cx), true, "r searches again once the answer is in")
	check.eq(#h.procs, 4, "with one new process")

	panel.key(state, key("/", "/"), h.cx)
	type_text(h, state, "valve")
	panel.key(state, key("enter"), h.cx)
	check.eq(#h.procs, 5, "a different query does not wait for the running one")
end

-- "Memory: search": a new pane starts in the query line; an open pane is switched by the window's message
do
	local h, state = started({}, { "search" })
	check.truthy(has(h.text(state), "Type a query and press Enter."), "launched with `search`, the pane opens its query line")
	check.same(h.ops, { { "focus", "main.query" } }, "with the caret in it")

	local h2, state2 = started(ITEMS)
	check.eq(h2.hooks.message({ data = { op = "search", pane = 99 } }, nil), false, "a message for another pane changes nothing")
	check.truthy(has(h2.text(state2), "Recovery done."), "the inbox stays")
	local renders = h2.renders
	check.eq(h2.hooks.message({ data = { op = "search", pane = 7 } }, nil), true, "the message for this pane is answered")
	check.eq(h2.renders, renders + 1, "and the pane redraws")
	check.truthy(has(h2.text(state2), "Type a query and press Enter."), "showing the query line")
	type_text(h2, state2, "x")
	check.truthy(has(h2.text(state2), "[x]"), "keys go to the query")

	h2.blocks.panel.unmount(state2, h2.cx)
	check.eq(h2.hooks.message({ data = { op = "search", pane = 7 } }, nil), false, "a closed pane no longer answers")
end

-- The vault comes from config.json when HAFIZA_DIR is unset (a byte-order mark before it is fine); a default
-- place needs the vault's server in it; without any vault the pane says where it looked
do
	local h = stub.host(ROOT)
	h.env.USERPROFILE = "C:\\Users\\sam"
	h.env.SystemDrive = "C:"
	h.dirs["C:\\Users\\sam/GitHub/araclar/hafiza"] = true
	h.files["C:/GitHub/araclar/hafiza/.tools/hafiza_mcp.py"] = "# the server"
	h.files[stub.DATA .. "/config.json"] = '\239\187\191{"vault": "E:/notes"}'
	local state = h.start()
	check.eq(h.procs[1].opts.cwd, "E:/notes/.tools", "config.json names the vault")

	-- config.json exists but is broken: that is the problem shown, not a search in a default vault
	h.files[stub.DATA .. "/config.json"] = '{"vault": "E:/notes"'
	h.blocks.panel.key(state, key("/", "/"), h.cx)
	type_text(h, state, "pump")
	h.blocks.panel.key(state, key("enter"), h.cx)
	check.eq(#h.procs, 1, "a broken config.json starts nothing")
	check.truthy(has(h.text(state), "⚠ Cannot find the memory vault: " .. stub.DATA .. "/config.json is not a JSON object"), "the error line names the file")

	h.files[stub.DATA .. "/config.json"] = nil
	h.blocks.panel.key(state, key("r", "r"), h.cx)
	check.eq(h.procs[2].opts.cwd, "C:/GitHub/araclar/hafiza/.tools", "the home folder without the server is passed over for the drive's vault")
	h.files["C:/GitHub/araclar/hafiza/.tools/hafiza_mcp.py"] = nil
end

do
	local h = stub.host(ROOT)
	h.env.USERPROFILE = "C:\\Users\\sam"
	h.env.SystemDrive = "C:"
	local state = h.start()
	check.eq(#h.procs, 0, "without a vault the inbox tool is not started")
	h.blocks.panel.key(state, key("/", "/"), h.cx)
	type_text(h, state, "pump")
	h.blocks.panel.key(state, key("enter"), h.cx)
	check.eq(#h.procs, 0, "without a vault nothing is started")
	local text = h.text(state)
	check.truthy(has(text, "⚠ No memory vault found") and has(text, "C:\\Users\\sam/GitHub/araclar/hafiza") and has(text, "C:/GitHub/araclar/hafiza"),
		"the error line says where the pane looked")
end
