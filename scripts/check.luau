--!strict
-- Every check of the repository in one run: the Luau plugins are type-checked against the API of the Tern on
-- this machine, the helper programs are type-checked, the shared files are compared with their copies, then
-- every test suite runs. From the repository root:
--
--   lune run scripts/check.luau            everything
--   lune run scripts/check.luau boxes      one plugin (or several), plus what is shared
--
-- Needs tern and lune; luau-lsp, python and bun run their part when present and are reported as skipped when
-- not (rokit.toml pins lune and luau-lsp; `bun install` at the root brings the TypeScript compiler).
local fs = require("@lune/fs")
local process = require("@lune/process")
local serde = require("@lune/serde")

local Repo = require("./lib/repo")

local report = Repo.report()
local plugins = Repo.plugins(process.args)

-- 1. Definitions of the installed Tern. Tern declares `PaneEvent` twice (a pane program's bound event and the
--    window's pane_created/pane_closed payload); luau-lsp then rejects the whole file, so the second one is
--    renamed. The file is generated and git-ignored.
local types = Repo.tern({ "plugin", "types", "." })
if not types or not types.ok then
	error("could not write tern.d.luau; is Tern installed?" .. (if types then "\n" .. types.stdout .. types.stderr else ""), 0)
end
report:ok("tern plugin types")
local defs = fs.readFile("tern.d.luau")
local first = string.find(defs, "export type PaneEvent =", 1, true)
local second = first and string.find(defs, "export type PaneEvent =", first + 1, true)
if second then
	defs = string.sub(defs, 1, second - 1) .. "export type WindowPaneEvent =" .. string.sub(defs, second + #"export type PaneEvent =")
	fs.writeFile("tern.d.luau", defs)
end

-- 2. Type checks: a plugin's Luau against Tern's definitions, its TypeScript helper against Bun's.
local analyze = Repo.tool("luau-lsp")
for _, plugin in plugins do
	local files = Repo.sources(plugin)
	if #files == 0 then
		continue
	elseif not analyze then
		report:skip(`types  {plugin} (luau-lsp not found)`)
	else
		local args = { "analyze", "--platform=standard", "--definitions=@tern=tern.d.luau" }
		table.move(files, 1, #files, #args + 1, args)
		report:run(`types  {plugin}`, analyze, args)
	end
end
if fs.isFile("tsconfig.json") then
	if fs.isDir("node_modules/typescript") then
		report:run("types  helpers (tsc)", Repo.tool("bun") or "bun", { "x", "tsc", "--noEmit", "-p", "tsconfig.json" })
	else
		report:skip("types  helpers (run `bun install` once for the TypeScript compiler)")
	end
end

-- 3. What plugins share by copy stays identical, and what they offer agents is well formed.
for _, name in fs.readDir("shared") do
	local source = `shared/{name}`
	if fs.isFile(source) then
		local different: { string } = {}
		for _, plugin in Repo.plugins() do
			local copy = `{plugin}/{name}`
			if fs.isFile(copy) and fs.readFile(copy) ~= fs.readFile(source) then
				table.insert(different, copy)
			end
		end
		if #different > 0 then
			report:fail(`shared {name}`, `differs from {source}: {table.concat(different, ", ")}; copy {source} over them`)
		else
			report:ok(`shared {name}`)
		end
	end
end
for _, plugin in plugins do
	local path = `{plugin}/agents.json`
	if fs.isFile(path) then
		local ok, doc = pcall(serde.decode, "json" :: "json", fs.readFile(path))
		local problem: string? = nil
		if not ok or type(doc) ~= "table" or type(doc.mcp) ~= "table" then
			problem = 'must be {"mcp": {"<server>": {"command", "args", "env"?}}}'
		else
			for server, entry in doc.mcp do
				if type(entry) ~= "table" or type(entry.command) ~= "string" or type(entry.args) ~= "table" then
					problem = `{server}: needs "command" and "args"`
					break
				end
				for _, arg in entry.args do
					local file = type(arg) == "string" and string.match(arg, "^{dir}/(.+)$")
					if file and not fs.isFile(`{plugin}/{file}`) then
						problem = `{server}: {plugin}/{file} does not exist`
					end
				end
			end
		end
		if problem then
			report:fail(`agents {plugin}`, problem)
		else
			report:ok(`agents {plugin}`)
		end
	end
end

-- 4. Tests.
local python = Repo.tool("python") or Repo.tool("python3")
local lune = Repo.tool("lune") or "lune"
local bun = Repo.tool("bun") or "bun"
local function unittests(what: string, dir: string)
	if not Repo.holds(dir, "^test_.*%.py$") then
		return
	elseif not python then
		report:skip(`tests  {what} (python not found)`)
	else
		report:run(`tests  {what} (python)`, python, { "-B", "-m", "unittest", "discover", "-s", dir })
	end
end
unittests("shared", "shared/tests")
unittests("scripts", "scripts/tests")
if fs.isFile("scripts/tests/run.luau") then
	report:run("tests  scripts", lune, { "run", "scripts/tests/run.luau" })
end
for _, plugin in plugins do
	if fs.isFile(`{plugin}/tests/run.luau`) then
		report:run(`tests  {plugin}`, lune, { "run", `{plugin}/tests/run.luau` })
	end
	unittests(plugin, `{plugin}/tests`)
	if Repo.holds(plugin, "%.test%.ts$") then
		report:run(`tests  {plugin} (bun)`, bun, { "test" }, plugin)
	end
end

report:finish("all checks passed")
