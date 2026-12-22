--!strict
-- What to run after Tern, omp, bun or Python was updated, and before trusting the plugins again. It says what
-- changed since the plugins were last checked and what that broke:
--
--   1. the versions on this machine against the ones in scripts/tested.json;
--   2. the parts of Tern's plugin API the plugins use that are gone or read differently now (against
--      scripts/tern-api.txt), with the plugins that use each;
--   3. whether Tern loads each plugin (ready, failed with its error, turned off, not installed);
--   4. the full check: types and every test suite (scripts/check.luau);
--   5. each plugin loaded in a headless Tern, its pane opened and read (scripts/scenes.luau; a minute or two
--      for each plugin);
--   6. whether the agents' MCP configuration still names this repository's servers (scripts/agents.luau).
--
--   lune run scripts/upkeep.luau            the report; exit 1 when something needs a look
--   lune run scripts/upkeep.luau --accept   the same, and when the check passes: record today's versions and API
--                                           as the tested ones
local fs = require("@lune/fs")
local process = require("@lune/process")
local serde = require("@lune/serde")
local stdio = require("@lune/stdio")

local Api = require("./lib/api")
local Repo = require("./lib/repo")

local TESTED, SNAPSHOT = "scripts/tested.json", "scripts/tern-api.txt"
local accept = table.find(process.args, "--accept") ~= nil
for _, arg in process.args do
	if arg ~= "--accept" then
		error(`unknown argument {arg} (--accept)`, 0)
	end
end

local needsLook: { string } = {}
local function heading(text: string)
	print("\n" .. stdio.style("bold") .. text .. stdio.style("reset"))
end

-- 1. Versions.
heading("Versions")
local now: { [string]: string } = {
	tern = Repo.version("tern", nil, true) or "not found",
	omp = Repo.version("omp") or "not found",
	bun = Repo.version("bun") or "not found",
	python = Repo.version("python") or Repo.version("python3") or "not found",
}
local tested: { [string]: string } = if fs.isFile(TESTED) then serde.decode("json", fs.readFile(TESTED)) else {}
local moved = false
for _, name in { "tern", "omp", "bun", "python" } do
	local was = tested[name]
	if was == nil then
		print(`  {name}: {now[name]} (never recorded)`)
		moved = true
	elseif was ~= now[name] then
		print(`  {name}: {was} -> {now[name]}`)
		moved = true
	else
		print(`  {name}: {now[name]}`)
	end
end

-- 2. The API the plugins use.
heading("Tern API the plugins use")
local types = Repo.tern({ "plugin", "types", "." })
if not types or not types.ok then
	error("could not write tern.d.luau; is Tern installed?", 0)
end
local index = Api.index(fs.readFile("tern.d.luau"))
local plugins = Repo.plugins()
local surface: { [string]: string } = {}
local usedBy: { [string]: { string } } = {}
for _, plugin in plugins do
	local sources: { string } = {}
	for _, file in Repo.sources(plugin) do
		table.insert(sources, fs.readFile(file))
	end
	for path, text in Api.surface(index, sources) do
		surface[path] = text
		usedBy[path] = usedBy[path] or {}
		table.insert(usedBy[path], plugin)
	end
end
if not fs.isFile(SNAPSHOT) then
	print("  nothing recorded yet; --accept records it")
else
	local before = Api.read(fs.readFile(SNAPSHOT))
	-- What a plugin stopped using is no longer its concern: an entry counts when it is gone (who still calls it
	-- cannot be told from a file that no longer has it) or when a plugin uses it now.
	local changes: { Api.Change } = {}
	for _, change in Api.changes(before, index.entries) do
		if change.now == nil or usedBy[change.path] then
			table.insert(changes, change)
		end
	end
	if #changes == 0 then
		print("  unchanged")
	else
		table.insert(needsLook, `{#changes} API entries the plugins use changed`)
		for _, change in changes do
			local users = usedBy[change.path]
			print(`  {change.path}` .. (if users then `  (used by {table.concat(users, ", ")})` else ""))
			print(`    was: {change.was}`)
			print(`    now: {change.now or "gone"}`)
		end
	end
end

-- 3. What Tern says about each plugin.
heading("Plugins in Tern")
local listed = Repo.tern({ "plugin", "list", "--json" })
local known: { [string]: any } = {}
if listed and listed.ok then
	local doc = serde.decode("json", listed.stdout)
	for _, plugin in doc.plugins or {} do
		known[plugin.id] = plugin
	end
	for _, problem in doc.problems or {} do
		print(`  problem: {if type(problem) == "table" then serde.encode("json", problem) else tostring(problem)}`)
		table.insert(needsLook, "Tern reports a problem in the plugins folder")
	end
else
	print("  tern plugin list failed; is Tern running?")
	table.insert(needsLook, "tern plugin list failed")
end
for _, plugin in plugins do
	local id = string.match(fs.readFile(`{plugin}/plugin.toml`), '\nid%s*=%s*"([^"]*)"') or plugin
	local entry = known[id]
	if not entry then
		print(`  {id}: not installed (tern plugin link {plugin})`)
	elseif entry.status == "ready" then
		print(`  {id} {entry.version}: ready`)
	elseif entry.status == "disabled" then
		print(`  {id} {entry.version}: turned off in Preferences › Plugins`)
	else
		print(`  {id} {entry.version}: {entry.status}` .. (if entry.error then ` — {entry.error}` else ""))
		table.insert(needsLook, `{id} is {entry.status} in Tern`)
	end
end

-- 4, 5 and 6. The full check, the plugins in a headless Tern, then the agents' configuration.
local function step(title: string, script: string, args: { string }, what: string): boolean
	heading(title)
	local run = { "run", script }
	table.move(args, 1, #args, 3, run)
	local result = process.exec(Repo.tool("lune") or "lune", run, { stdio = "inherit" })
	if not result.ok then
		table.insert(needsLook, what)
	end
	return result.ok
end
local checked = step("Check", "scripts/check.luau", {}, "the check failed")
local drawn = step("Plugins in a headless Tern", "scripts/scenes.luau", {}, "a plugin did not load or draw in a headless Tern")
step("Agents' MCP configuration", "scripts/agents.luau", { "--check" }, "the agents' MCP configuration differs (lune run scripts/agents.luau)")

heading("Result")
if accept and checked and drawn then
	fs.writeFile(TESTED, serde.encode("json", now, true) .. "\n")
	fs.writeFile(SNAPSHOT, Api.write(surface))
	print(`  recorded {now.tern} as tested ({TESTED}, {SNAPSHOT})`)
elseif accept then
	print("  not recorded: the check and the headless run must pass first")
elseif moved then
	print("  versions moved since the last record; when the report is clean, run again with --accept")
end
if #needsLook > 0 then
	for _, what in needsLook do
		print("  needs a look: " .. what)
	end
	process.exit(1)
end
print("  nothing needs a look")
