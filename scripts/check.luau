--!strict
-- Every check of the repository in one run: the Luau plugins are type-checked against the API of the Tern
-- on this machine, then every test suite runs. Run from the repository root:
--
--   lune run scripts/check.luau
--
-- Needs tern, luau-lsp and lune on PATH (rokit.toml pins the last two); python and bun run their suites
-- when present, else those are reported as skipped.
local fs = require("@lune/fs")
local process = require("@lune/process")
local stdio = require("@lune/stdio")

local failures: { string } = {}
local skipped: { string } = {}

local function run(what: string, program: string, args: { string }, cwd: string?, shell: boolean?): boolean
	-- lune takes `shell = true` or a shell name; `false` is rejected.
	local ok, result = pcall(process.exec, program, args, { cwd = cwd, shell = if shell then true else nil })
	if not ok then
		table.insert(skipped, `{what} (could not start {program})`)
		return false
	end
	if result.ok then
		print(stdio.color("green") .. "ok   " .. stdio.color("reset") .. what)
		return true
	end
	print(stdio.color("red") .. "FAIL " .. stdio.color("reset") .. what)
	print(result.stdout .. result.stderr)
	table.insert(failures, what)
	return false
end

-- 1. Definitions of the installed Tern. Tern 0.9.60 declares `PaneEvent` twice (a pane program's bound
--    event and the window's pane_created/pane_closed payload); luau-lsp then rejects the whole file, so the
--    second one is renamed. The file is generated and git-ignored. On Windows the CLI is `tern.com`, which
--    only a shell finds on PATH; inside Tern, TERN_EXE names it.
local tern = process.env.TERN_EXE
if not run("tern plugin types", tern or "tern", { "plugin", "types", "." }, nil, tern == nil and process.os == "windows") then
	error("could not write tern.d.luau; is Tern installed?")
end
local defs = fs.readFile("tern.d.luau")
local first = string.find(defs, "export type PaneEvent =", 1, true)
local second = first and string.find(defs, "export type PaneEvent =", first + 1, true)
if second then
	defs = string.sub(defs, 1, second - 1) .. "export type WindowPaneEvent =" .. string.sub(defs, second + #"export type PaneEvent =")
	fs.writeFile("tern.d.luau", defs)
end

-- 2. Type check: a plugin's own sources, without its tests (they run under lune, not Tern).
local function sources(dir: string, into: { string })
	for _, name in fs.readDir(dir) do
		local path = `{dir}/{name}`
		if fs.isDir(path) then
			if name ~= "tests" and name ~= "docs" and name ~= "cli" then
				sources(path, into)
			end
		elseif string.sub(name, -5) == ".luau" then
			table.insert(into, path)
		end
	end
end

local plugins: { string } = {}
for _, dir in { ".", "examples" } do
	for _, name in fs.readDir(dir) do
		local path = if dir == "." then name else `{dir}/{name}`
		if fs.isFile(`{path}/plugin.toml`) then
			table.insert(plugins, path)
		end
	end
end
table.sort(plugins)

for _, plugin in plugins do
	local files: { string } = {}
	sources(plugin, files)
	if #files > 0 then
		local args = { "analyze", "--platform=standard", "--definitions=@tern=tern.d.luau" }
		table.move(files, 1, #files, #args + 1, args)
		run(`types  {plugin}`, "luau-lsp", args)
	end
end

-- 3. Tests.
for _, plugin in plugins do
	if fs.isFile(`{plugin}/tests/run.luau`) then
		run(`tests  {plugin}`, "lune", { "run", `{plugin}/tests/run.luau` })
	end
	if fs.isDir(`{plugin}/tests`) then
		for _, name in fs.readDir(`{plugin}/tests`) do
			if string.match(name, "^test_.*%.py$") then
				run(`tests  {plugin} (python)`, "python", { "-B", "-m", "unittest", "discover", "-s", `{plugin}/tests` })
				break
			end
		end
	end
end
if fs.isDir("omp-artifacts/tests") then
	run("tests  omp-artifacts (bun)", "bun", { "test" }, "omp-artifacts")
end

for _, what in skipped do
	print(stdio.color("yellow") .. "skip " .. stdio.color("reset") .. what)
end
if #failures > 0 then
	print(`\n{#failures} failed: {table.concat(failures, ", ")}`)
	process.exit(1)
end
print("\nall checks passed")
