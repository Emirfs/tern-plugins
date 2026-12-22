--!strict
local Api = require("../lib/api")
local check = require("./check")

-- The shapes Tern's generated file uses: a table type, an extern type with a signature over several lines, the
-- `tern` table with nested tables, overloads joined by `&`, and a member that only names its type.
local OLD = [[
--- Prompt admission.
export type AgentAskResult = {
	status: "accepted" | "queued" | "busy" | "exited",
}

export type Tone =
	| "info"
	| "error"

export type Ui = {
	col: (children: { Node }) -> Node,
	row: (children: { Node }) -> Node,
}

declare extern type AgentsCx with
	--- Lists agents.
	function list(self): { AgentBlock }
	function start(self, opts: {
		prompt: string, cwd: string, command: string?,
		how: ("split" | "tab")?,
	}): number
	function try_ask(self, agent: number | string, text: string): AgentAskResult
end

declare extern type WindowCx with
	agents: AgentsCx
	function toast(self, tone: string, title: string, body: string?): ()
end

declare tern: {
	context: string,
	ui: Ui,
	process: {
		run: ((argv: { string }, opts: RunOptions?, cb: (result: ProcessResult) -> ()) -> ())
			& ((argv: { string }, opts: RunOptions?) -> Awaitable<ProcessResult>),
		spawn: (argv: { string }, opts: SpawnOptions?) -> Child,
	},
	timer: (ms: number, fn: (cx: WindowCx?) -> ()) -> TimerHandle,
}
]]

local old = Api.index(OLD)
check.eq(old.entries["AgentAskResult.status"], 'status: "accepted" | "queued" | "busy" | "exited"', "a table type's member")
check.eq(old.entries["Tone"], 'export type Tone = | "info" | "error"', "a union over several lines is one entry")
check.eq(old.entries["AgentsCx.list"], "function list(self): { AgentBlock }", "a method, without its comment")
check.eq(
	old.entries["AgentsCx.start"],
	'function start(self, opts: { prompt: string, cwd: string, command: string?, how: ("split" | "tab")?, }): number',
	"a signature over several lines is one entry"
)
check.eq(old.entries["AgentsCx.start.prompt"], nil, "an option of a signature is no entry of its own")
check.eq(old.entries["tern.process.spawn"], "spawn: (argv: { string }, opts: SpawnOptions?) -> Child", "a nested table's member")
check.truthy(string.find(old.entries["tern.process.run"], "& ((argv", 1, true), "overloads stay with their member")
check.eq(old.entries["tern.timer"], "timer: (ms: number, fn: (cx: WindowCx?) -> ()) -> TimerHandle", "a member after a nested table closes")
check.truthy(old.externs.AgentsCx and old.externs.WindowCx and not old.externs.Ui, "which declarations are extern types")

-- What a plugin uses: tern chains by path, cx members by name, a comment's mention not at all.
local PLUGIN = [[
local tern = require("tern")
-- tern.process.spawn is not used here
tern.timer(1000, function(cx)
	if cx then
		local pane = cx.agents:start({ prompt = "hi", cwd = "." })
		cx:toast("info", tostring(pane))
	end
end)
tern.process.run({ "git" }, {}, function() end)
local view = tern.ui.col({})
local pattern = { tern_like = true }
local process = tern.process
process.spawn({ "tail" })
]]
local surface = Api.surface(old, { PLUGIN })
local used: { string } = {}
for path in surface do
	table.insert(used, path)
end
table.sort(used)
check.same(
	used,
	{ "AgentsCx.start", "Ui.col", "WindowCx.agents", "WindowCx.toast", "tern.process", "tern.process.run", "tern.process.spawn", "tern.timer", "tern.ui" },
	"the surface: called methods, read cx fields, named tern paths (also through a local alias), and tern.ui.col through its type"
)

-- A Tern update: start gains a required option, toast is gone, list is untouched, try_ask (unused) changes too.
local NEW = string.gsub(OLD, 'how: %("split" | "tab"%)%?,', 'how: ("split" | "tab")?, title: string,')
NEW = string.gsub(NEW, "\tfunction toast[^\n]*\n", "")
NEW = string.gsub(NEW, "text: string%): AgentAskResult", "text: string, opts: AskOptions?): AgentAskResult")
local changes = Api.changes(surface, Api.index(NEW).entries)
check.eq(#changes, 2, "only entries the plugin uses are compared")
check.eq(changes[1].path, "AgentsCx.start", "a changed signature is reported")
check.truthy(changes[1].now and string.find(changes[1].now, "title: string", 1, true), "with how it reads now")
check.eq(changes[2].path, "WindowCx.toast", "a removed method is reported")
check.eq(changes[2].now, nil, "as gone")

-- The form kept in git reads back as it was written.
check.same(Api.read(Api.write(surface)), surface, "write and read")
check.eq(#Api.changes(surface, old.entries), 0, "nothing changed against the same file")
