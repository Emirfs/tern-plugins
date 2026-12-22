--!strict
-- Gives the agents that run in Tern the tools of this repository's plugins: every `<plugin>/agents.json` names
-- MCP servers, and this script writes them into omp's and Claude Code's own configuration. Run it again after
-- moving the repository, adding a plugin or removing one. From the repository root:
--
--   lune run scripts/agents.luau            write what is missing or different, take out what no plugin offers
--   lune run scripts/agents.luau --check    only say what would change; exit 1 when something would
--   lune run scripts/agents.luau --remove   take this repository's servers out again
--
-- Other servers in those files are left alone. omp: `~/.omp/agent/mcp.json` and every named profile's. Claude
-- Code: its user scope, through `claude mcp`. Other ACP agents: Tern's Settings › Agents › MCP servers.
local fs = require("@lune/fs")
local process = require("@lune/process")
local serde = require("@lune/serde")

local Agents = require("./lib/agents")
local Repo = require("./lib/repo")

local SCHEMA = "https://raw.githubusercontent.com/can1357/oh-my-pi/main/packages/coding-agent/src/config/mcp-schema.json"

local check = table.find(process.args, "--check") ~= nil
local remove = table.find(process.args, "--remove") ~= nil
for _, arg in process.args do
	if arg ~= "--check" and arg ~= "--remove" then
		error(`unknown argument {arg} (--check, --remove)`, 0)
	end
end

local root = (string.gsub(process.cwd, "\\", "/"))
root = (string.gsub(root, "/+$", ""))
local home = (string.gsub(Repo.home(), "\\", "/"))
local state = (string.gsub(Repo.ternState(), "\\", "/"))

-- A server's `command` is a program's name; on a machine where Python is only `python3`, that is what runs.
local commands: { [string]: string } = {}
if not Repo.tool("python") then
	local python3 = Repo.tool("python3")
	if python3 then
		commands.python = python3
	end
end

local wanted: { [string]: Agents.Server } = {}
local offeredBy: { [string]: string } = {}
for _, plugin in Repo.plugins() do
	local path = `{plugin}/agents.json`
	if fs.isFile(path) then
		local id = string.match(fs.readFile(`{plugin}/plugin.toml`), '\nid%s*=%s*"([^"]*)"') or plugin
		local doc = serde.decode("json", fs.readFile(path))
		for name, server in Agents.expand(doc, `{root}/{plugin}`, `{state}/plugin-data/{id}`, commands) do
			if wanted[name] then
				error(`{plugin} and {offeredBy[name]} both offer a server named {name}`, 0)
			end
			wanted[name], offeredBy[name] = server, plugin
		end
	end
end

local pending = 0
local function say(where: string, plan: Agents.Plan)
	if Agents.empty(plan) then
		print(`ok   {where}`)
		return
	end
	pending += 1
	print(`{if check then "diff" else "write"} {where}`)
	for _, line in Agents.describe(plan) do
		print("     " .. line)
	end
end

-- omp: one mcp.json per profile.
local ompFiles = { `{home}/.omp/agent/mcp.json` }
if fs.isDir(`{home}/.omp/profiles`) then
	for _, profile in fs.readDir(`{home}/.omp/profiles`) do
		if fs.isDir(`{home}/.omp/profiles/{profile}/agent`) then
			table.insert(ompFiles, `{home}/.omp/profiles/{profile}/agent/mcp.json`)
		end
	end
end
if not fs.isDir(`{home}/.omp/agent`) then
	print("skip omp (no ~/.omp/agent)")
else
	for _, file in ompFiles do
		local doc: any = { ["$schema"] = SCHEMA, mcpServers = {} }
		if fs.isFile(file) then
			doc = serde.decode("json", fs.readFile(file))
			if type(doc) ~= "table" then
				error(`{file} is not a JSON object`, 0)
			end
			doc.mcpServers = doc.mcpServers or {}
		end
		local plan = Agents.plan(doc.mcpServers, wanted, root, remove)
		say(file, plan)
		if not check and not Agents.empty(plan) then
			for name, server in plan.set do
				doc.mcpServers[name] = server
			end
			for _, name in plan.drop do
				doc.mcpServers[name] = nil
			end
			fs.writeFile(file .. ".tmp", Agents.objects(serde.encode("json", doc, true)) .. "\n")
			fs.move(file .. ".tmp", file, true)
		end
	end
end

-- Claude Code: its user scope lives in ~/.claude.json, which Claude rewrites as it runs, so it is only read
-- here; changes go through `claude mcp`.
local claude = Repo.tool("claude")
if not claude then
	print("skip Claude Code (claude not found)")
else
	local current: { [string]: any } = {}
	if fs.isFile(`{home}/.claude.json`) then
		local doc = serde.decode("json", fs.readFile(`{home}/.claude.json`))
		current = (type(doc) == "table" and doc.mcpServers) or {}
	end
	local plan = Agents.plan(current, wanted, root, remove)
	say("Claude Code (user scope)", plan)
	if not check then
		local function claudeMcp(args: { string }, must: boolean)
			local result = Repo.exec(claude, args)
			if must and (not result or not result.ok) then
				error(`claude {table.concat(args, " ")} failed: {if result then result.stdout .. result.stderr else "could not start"}`, 0)
			end
		end
		for _, name in plan.drop do
			claudeMcp({ "mcp", "remove", "--scope", "user", name }, true)
		end
		for name, server in plan.set do
			if current[name] ~= nil then
				claudeMcp({ "mcp", "remove", "--scope", "user", name }, false)
			end
			claudeMcp({ "mcp", "add-json", "--scope", "user", name, serde.encode("json", server) }, true)
		end
	end
end

if check and pending > 0 then
	print(`\n{pending} place(s) differ; run: lune run scripts/agents.luau`)
	process.exit(1)
end
