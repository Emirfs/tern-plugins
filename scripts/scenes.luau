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
local fs = require("@lune/fs")
local process = require("@lune/process")
local serde = require("@lune/serde")

local Repo = require("./lib/repo")

local report = Repo.report()
local temp = (process.env.TEMP or process.env.TMPDIR or "/tmp") .. "/tern-plugins-scenes"
if fs.isDir(temp) then
	fs.removeDir(temp)
end
fs.writeDir(temp)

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
	-- `tern shot` plays the prelude before each scenario: that is where the package is loaded.
	local prelude = `{temp}/{plugin}.prelude.txt`
	fs.writeFile(prelude, `plugins load {plugin}\n`)
	local args = { "shot" }
	table.move(scenarios, 1, #scenarios, 2, args)
	for _, arg in { "--theme", "dark", "--prelude", prelude, "--out", `{temp}/{plugin}` } do
		table.insert(args, arg)
	end
	local log = `{temp}/{plugin}.log`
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
