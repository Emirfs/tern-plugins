--!strict
-- Loads each plugin in a headless Tern of its own and plays the scenarios in its `tests/` folder (`*.txt`, in
-- the form `tern plugin test` takes: steps only, the package already loaded). This is the one check that runs
-- the plugins in Tern itself: an entry that raises while loading, a pane that does not draw, a helper that does
-- not start. No window, no daemon, and none of your installed plugins or their data are involved. From the
-- repository root:
--
--   lune run scripts/scenes.luau            every plugin that has scenarios, one after the other
--   lune run scripts/scenes.luau boxes      one plugin (or several)
--
-- A headless Tern draws on the CPU: expect a minute or two for each plugin. A failed run prints Tern's own
-- lines (the failed step with its line number). In a scenario, `plugins expect` finds text the pane draws as
-- text: a heading, a column's head, a hint line; not a table's `empty` line.
--
-- A plugin whose scenarios need it can ship `tests/smoke.json`: `{"env": {NAME: value}, "after": [program,
-- argument…], "with": [plugin…]}`. `env` is added to Tern's environment (and so to every program the plugin
-- starts), `{repo}` in a value being this repository's folder; `after` runs once the scenarios ended, with the
-- same environment, to stop what they left running;
-- `with` names the other plugins of this repository a scenario needs beside its own. `plugins load` replaces
-- what was loaded before, so for the length of the run `.scenes/<plugin>/` holds a copy of them all as one
-- plugins folder, and such a scenario loads that (`plugins load .scenes/boxes`). Their saved state is emptied
-- too, so do not run those plugins' own scenarios at the same time.
--
-- A headless Tern keeps a loaded package's data (its TERN_PLUGIN_DATA) in one scratch folder per plugin id and
-- does not empty it between runs. This script does, so a scenario starts from no saved state every time.
local fs = require("@lune/fs")
local process = require("@lune/process")
local serde = require("@lune/serde")

local Repo = require("./lib/repo")

local report = Repo.report()
-- The current folder with forward slashes and no slash at its end; `%` doubled, as it goes into a `gsub`.
local REPO = string.gsub(string.gsub(string.gsub(process.cwd, "\\", "/"), "/$", ""), "%%", "%%%%")
-- Each plugin gets a folder of its own under this one, emptied when its run starts: two runs for two plugins
-- at once do not touch each other's files.
local scratch = process.env.TEMP or process.env.TMPDIR or "/tmp"
local temp = scratch .. "/tern-plugins-scenes"
if not fs.isDir(temp) then
	fs.writeDir(temp)
end

for _, plugin in Repo.plugins(process.args) do
	local scenarios: { string } = {}
	if fs.isDir(`{plugin}/tests`) then
		for _, name in fs.readDir(`{plugin}/tests`) do
			if string.sub(name, -4) == ".txt" then
				table.insert(scenarios, `{plugin}/tests/{name}`)
			end
		end
	end
	if #scenarios == 0 then
		continue
	end
	table.sort(scenarios)
	local setup: { env: { [string]: string }?, after: { string }?, with: { string }? } = {}
	if fs.isFile(`{plugin}/tests/smoke.json`) then
		setup = serde.decode("json", fs.readFile(`{plugin}/tests/smoke.json`))
	end
	for name, value in setup.env or {} do
		(setup.env :: { [string]: string })[name] = string.gsub(value, "{repo}", REPO)
	end
	local own = `{temp}/{plugin}`
	-- The others are where `plugins load` keeps a package's data: this plugin's, and that of each plugin a
	-- scenario loads beside it.
	local stale = { own, `{scratch}/tern-plugins-load/data/{plugin}` }
	for _, other in setup.with or {} do
		table.insert(stale, `{scratch}/tern-plugins-load/data/{other}`)
	end
	for _, folder in stale do
		if fs.isDir(folder) then
			fs.removeDir(folder)
		end
	end
	fs.writeDir(own)
	local together = `.scenes/{plugin}`
	if fs.isDir(together) then
		fs.removeDir(together)
	end
	if setup.with and #setup.with > 0 then
		fs.writeDir(together)
		for _, name in { plugin, table.unpack(setup.with) } do
			fs.copy(name, `{together}/{name}`)
		end
	end
	-- `tern shot` plays the prelude before each scenario: that is where the package is loaded.
	local prelude = `{own}/prelude.txt`
	fs.writeFile(prelude, `plugins load {plugin}\n`)
	local args = { "shot" }
	table.move(scenarios, 1, #scenarios, 2, args)
	for _, arg in { "--theme", "dark", "--prelude", prelude, "--out", `{own}/shots` } do
		table.insert(args, arg)
	end
	local log = `{own}/tern.log`
	local passed = Repo.ternToFile(args, setup.env, log)
	local after = setup.after
	if after and #after > 0 then
		local argv = table.clone(after)
		Repo.exec(table.remove(argv, 1) :: string, argv, nil, nil, setup.env)
	end
	if fs.isDir(together) then
		fs.removeDir(together)
		if #fs.readDir(".scenes") == 0 then
			fs.removeDir(".scenes")
		end
	end
	if passed == nil then
		report:skip(`scenes {plugin} (could not start tern)`)
	elseif passed then
		report:ok(`scenes {plugin}`)
	else
		report:fail(`scenes {plugin}`, if fs.isFile(log) then fs.readFile(log) else nil)
	end
end

report:finish("every scenario passed")
