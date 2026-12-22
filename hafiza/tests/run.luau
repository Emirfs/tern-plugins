--!strict
-- From the repository root: `lune run hafiza/tests/run.luau` (lib/ modules and the block end to end).
local check = require("./check")
require("./test_vault")
require("./test_search")
require("./test_inbox")
require("./test_host")
print(`all {check.count} checks passed`)
