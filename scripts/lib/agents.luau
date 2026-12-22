--!strict
-- The pure part of `scripts/agents.luau`: what the plugins' `agents.json` files ask for, and what has to change
-- in a client's MCP configuration to get there.
local Agents = {}

export type Server = { type: "stdio", command: string, args: { string }, env: { [string]: string }? }
export type Plan = {
	--- Servers to write, by name.
	set: { [string]: Server },
	--- Names to take out: servers of this repository that no plugin offers any more.
	drop: { string },
}

local function fill(text: string, dir: string, data: string): string
	local out = string.gsub(text, "{dir}", function()
		return dir
	end)
	out = string.gsub(out, "{data}", function()
		return data
	end)
	return out
end

--- One plugin's servers with `{dir}` and `{data}` filled in. `doc` is its decoded `agents.json`.
function Agents.expand(doc: any, dir: string, data: string, commands: { [string]: string }): { [string]: Server }
	local servers: { [string]: Server } = {}
	for name, entry in doc.mcp do
		local args: { string } = {}
		for _, arg in entry.args do
			table.insert(args, fill(arg, dir, data))
		end
		local env: { [string]: string }? = nil
		if entry.env and next(entry.env) ~= nil then
			local filled: { [string]: string } = {}
			for key, value in entry.env do
				filled[key] = fill(value, dir, data)
			end
			env = filled
		end
		servers[name] = { type = "stdio", command = commands[entry.command] or entry.command, args = args, env = env }
	end
	return servers
end

local function same(a: any, b: any): boolean
	if type(a) ~= type(b) then
		return false
	elseif type(a) ~= "table" then
		return a == b
	end
	for key, value in a do
		if not same(value, b[key]) then
			return false
		end
	end
	for key in b do
		if a[key] == nil then
			return false
		end
	end
	return true
end

--- Whether a configured entry already runs what `server` asks for. Only what decides the process counts: a
--- client may keep fields of its own beside them, or leave an empty `env` out.
local function matches(entry: any, server: Server): boolean
	return type(entry) == "table"
		and entry.command == server.command
		and same(entry.args, server.args)
		and same(entry.env or {}, server.env or {})
end

--- Whether a configured server runs a file of this repository (`root`, forward slashes, no trailing slash).
local function ours(entry: any, root: string): boolean
	if type(entry) ~= "table" or type(entry.args) ~= "table" then
		return false
	end
	local prefix = string.lower(root) .. "/"
	for _, arg in entry.args do
		if type(arg) == "string" and string.sub(string.lower((string.gsub(arg, "\\", "/"))), 1, #prefix) == prefix then
			return true
		end
	end
	return false
end

--- What to change in `current` (a client's `mcpServers` map) so it offers exactly `wanted` of this repository,
--- leaving every other server alone. With `remove`, nothing is wanted.
function Agents.plan(current: { [string]: any }, wanted: { [string]: Server }, root: string, remove: boolean?): Plan
	local plan: Plan = { set = {}, drop = {} }
	for name, server in wanted do
		if remove then
			if current[name] ~= nil then
				table.insert(plan.drop, name)
			end
		elseif not matches(current[name], server) then
			plan.set[name] = server
		end
	end
	for name, entry in current do
		if wanted[name] == nil and ours(entry, root) then
			table.insert(plan.drop, name)
		end
	end
	table.sort(plan.drop)
	return plan
end

--- JSON text of a configuration document. A Luau table that is empty has no way to say it is an object, and
--- the encoder writes it as `[]`; the keys that hold objects in an MCP configuration get `{}` back.
function Agents.objects(json: string): string
	for _, key in { "mcpServers", "env", "headers", "auth", "oauth" } do
		json = string.gsub(json, `("{key}"%s*:%s*)%[%s*%]`, "%1{}")
	end
	return json
end

function Agents.empty(plan: Plan): boolean
	return next(plan.set) == nil and #plan.drop == 0
end

--- One line per change, for a person.
function Agents.describe(plan: Plan): { string }
	local lines: { string } = {}
	local names: { string } = {}
	for name in plan.set do
		table.insert(names, name)
	end
	table.sort(names)
	for _, name in names do
		local server = plan.set[name]
		table.insert(lines, `set  {name}: {server.command} {table.concat(server.args, " ")}`)
	end
	for _, name in plan.drop do
		table.insert(lines, `drop {name}`)
	end
	return lines
end

return Agents
