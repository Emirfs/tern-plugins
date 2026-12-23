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
-- argument…]}`. `env` is added to Tern's environment (and so to every program the plugin starts); `after` runs
-- once the scenarios ended, with the same environment, to stop what they left running.
--
-- A headless Tern keeps a loaded package's data (its TERN_PLUGIN_DATA) in one scratch folder per plugin id and
-- does not empty it between runs. This script does, so a scenario starts from no saved state every time.
local fs = require("@lune/fs")
local process = require("@lune/process")
local serde = require("@lune/serde")

local Repo = require("./lib/repo")

local report = Repo.report()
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
	local setup: { env: { [string]: string }?, after: { string }? } = {}
	if fs.isFile(`{plugin}/tests/smoke.json`) then
		setup = serde.decode("json", fs.readFile(`{plugin}/tests/smoke.json`))
	end
	local own = `{temp}/{plugin}`
	-- The second is where `plugins load` keeps the package's data.
	for _, stale in { own, `{scratch}/tern-plugins-load/data/{plugin}` } do
		if fs.isDir(stale) then
			fs.removeDir(stale)
		end
	end
	fs.writeDir(own)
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
	if passed == nil then
		report:skip(`scenes {plugin} (could not start tern)`)
	elseif passed then
		report:ok(`scenes {plugin}`)
	else
		report:fail(`scenes {plugin}`, if fs.isFile(log) then fs.readFile(log) else nil)
	end
end

report:finish("every scenario passed")
