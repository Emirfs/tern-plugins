--!strict
-- From the repository root: `lune run scripts/tests/run.luau` (the pure parts of the upkeep scripts).
local check = require("./check")
require("./test_api")
require("./test_agents")
require("./test_box_bot")
print(`all {check.count} checks passed`)
