--!strict
-- The server's answer as rows, the query line's editing, the selection.
local serde = require("@lune/serde")
local check = require("./check")
local Search = require("../lib/search")

local function decode(text: string): any
	return serde.decode("json", text)
end

local function reply(text: string, is_error: boolean?): string
	return serde.encode("json", {
		jsonrpc = "2.0", id = 1, result = { content = { { type = "text", text = text } }, isError = is_error == true },
	}) .. "\n"
end

-- Result lines: `- path · title — summary`; titles keep their own " · ", the summary is optional
do
	local rows = Search.parse(
		"- jira/TASK-1.md · TASK-1 · Recovery — Power loss is handled. Field test remains.\n"
			.. "- cards/fact/çay-ocağı-a1.md · Çay ocağı\n"
			.. "- projects/clock.md · clock — Quartz — the second dash stays in the summary\n"
	)
	check.same(rows, {
		{ path = "jira/TASK-1.md", title = "TASK-1 · Recovery", summary = "Power loss is handled. Field test remains." },
		{ path = "cards/fact/çay-ocağı-a1.md", title = "Çay ocağı", summary = "" },
		{ path = "projects/clock.md", title = "clock", summary = "Quartz — the second dash stays in the summary" },
	}, "paths, titles and summaries")
	check.same(Search.parse("No notes match."), {}, "the empty answer has no rows")
end

-- What the process said
do
	local ok = Search.answer(0, reply("- daily/2026-01-02.md · 2026-01-02"), "", decode)
	check.eq(ok.err, nil, "an answer is no error")
	check.same(ok.rows, { { path = "daily/2026-01-02.md", title = "2026-01-02", summary = "" } }, "rows of the answer")

	local none = Search.answer(0, reply("No notes match."), "", decode)
	check.eq(none.err, nil, "no match is no error")
	check.same(none.rows, {}, "no match has no rows")

	local refused = Search.answer(0, reply("Error: query needs at least one word of two letters or more", true), "", decode)
	check.eq(refused.rows, nil, "a refused call has no rows")
	check.eq(refused.err, "query needs at least one word of two letters or more", "the tool's own sentence is the error")

	local crashed = Search.answer(1, "", "Traceback (most recent call last):\n  File x\nModuleNotFoundError: No module named 'device_notes'\n", decode)
	check.eq(crashed.err, "Vault search did not answer: ModuleNotFoundError: No module named 'device_notes'", "a crash shows the last stderr line")
	check.eq(Search.answer(9009, "", "", decode).err, "Vault search did not answer: exit 9009", "a silent failure shows the exit code")

	local rpc = Search.answer(0, '{"jsonrpc":"2.0","id":1,"error":{"code":-32601,"message":"unknown method tools/call"}}\n', "", decode)
	check.eq(rpc.err, "Vault search failed: unknown method tools/call", "a protocol error is shown")
end

-- The request is one memory_search call
do
	local request = Search.request("pump schedule", 20)
	check.eq(request.method, "tools/call", "method")
	check.same(request.params, { name = "memory_search", arguments = { query = "pump schedule", limit = 20 } }, "tool and arguments")
end

-- Editing the query line
do
	local function key(name: string, text: string?, ctrl: boolean?): Search.KeyLike
		return { name = name, text = text, ctrl = ctrl == true, alt = false, meta = false }
	end
	check.eq(Search.edit("ça", key("y", "y")), "çay", "typing appends")
	check.eq(Search.edit("çay", key("space", " ")), "çay ", "space is text")
	check.eq(Search.edit("ığ", key("backspace")), "ı", "backspace removes one character, not one byte")
	check.eq(Search.edit("", key("backspace")), "", "backspace on an empty line")
	check.eq(Search.edit("pump  schedule ", key("backspace", nil, true)), "pump  ", "ctrl+backspace removes the last word")
	check.eq(Search.edit("a", key("paste", "  relay\nboard \n")), "arelay board", "a paste becomes one line")
	check.eq(Search.edit("a", key("up")), nil, "a key without text does not edit")
	check.eq(Search.edit("a", key("c", "c", true)), nil, "a chord does not type")
	check.eq(Search.edit("a", key("enter", "\r")), nil, "control characters do not type")
end

-- Moving the selection
do
	local rows = Search.parse("- a.md · A\n- b.md · B\n- c.md · C")
	check.eq(Search.move(rows, "a.md", 1), "b.md", "down")
	check.eq(Search.move(rows, "c.md", 1), "c.md", "down stops at the last row")
	check.eq(Search.move(rows, "a.md", -1), "a.md", "up stops at the first row")
	check.eq(Search.move(rows, nil, 1), "a.md", "nothing selected: the first row")
	check.eq(Search.move({}, "a.md", 1), nil, "no rows, no selection")
	check.eq(Search.keep(rows, "b.md"), "b.md", "a selection still listed is kept")
	check.eq(Search.keep(rows, "gone.md"), "a.md", "a selection no longer listed falls to the first row")
end
