--!strict
local Agents = require("../lib/agents")
local check = require("./check")

local ROOT = "C:/repos/tern-plugins"
local doc = {
	mcp = {
		talk = { command = "python", args = { "-B", "{dir}/talk_mcp.py" }, env = { TERN_PLUGIN_DATA = "{data}", TERN_PANE = "${TERN_PANE:-}" } },
		plain = { command = "bun", args = { "{dir}/cli.ts", "mcp" }, env = {} },
	},
}
local wanted = Agents.expand(doc, ROOT .. "/talk", "C:/state/plugin-data/talk", { python = "python3" })
check.same(wanted.talk, {
	type = "stdio",
	command = "python3",
	args = { "-B", "C:/repos/tern-plugins/talk/talk_mcp.py" },
	env = { TERN_PLUGIN_DATA = "C:/state/plugin-data/talk", TERN_PANE = "${TERN_PANE:-}" },
}, "placeholders are filled, the client's own ${…} is left for the client, the command is resolved")
check.eq(wanted.plain.env, nil, "an empty env is left out")

-- A fresh configuration gets every server; servers of other tools are never touched.
local current: { [string]: any } = { github = { command = "npx", args = { "-y", "github-mcp" } } }
local plan = Agents.plan(current, wanted, ROOT)
check.truthy(plan.set.talk and plan.set.plain, "missing servers are set")
check.eq(#plan.drop, 0, "another tool's server is not dropped")

-- Once written nothing is left to do, whatever the client keeps beside the fields that decide the process.
current.talk = { type = "stdio", command = "python3", args = wanted.talk.args, env = wanted.talk.env, enabled = true }
current.plain = { command = "bun", args = wanted.plain.args }
check.truthy(Agents.empty(Agents.plan(current, wanted, ROOT)), "an up-to-date configuration needs no change")

-- The repository moved: the old path's entries are replaced, and a server no plugin offers any more goes.
current.talk.args = { "-B", "D:/old/tern-plugins/talk/talk_mcp.py" }
current.gone = { command = "python", args = { "-B", "c:\\repos\\TERN-plugins\\old-plugin\\server.py" } }
plan = Agents.plan(current, wanted, ROOT)
check.truthy(plan.set.talk ~= nil and plan.set.plain == nil, "only the entry that differs is set")
check.same(plan.drop, { "gone" }, "a server of this repository that no plugin offers is dropped, whatever the path's case and slashes")
check.same(Agents.describe(plan), { "set  talk: python3 -B C:/repos/tern-plugins/talk/talk_mcp.py", "drop gone" }, "the change in words")

-- Removing takes out this repository's servers and nothing else.
plan = Agents.plan(current, wanted, ROOT, true)
check.eq(next(plan.set), nil, "remove sets nothing")
check.same(plan.drop, { "gone", "plain", "talk" }, "remove drops ours")

-- An emptied map must stay a JSON object.
check.eq(
	Agents.objects('{\n  "mcpServers": [],\n  "disabledServers": [],\n  "x": {"env": []}\n}'),
	'{\n  "mcpServers": {},\n  "disabledServers": [],\n  "x": {"env": {}}\n}',
	"object keys get {} back, list keys keep []"
)
