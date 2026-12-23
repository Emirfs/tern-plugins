--!strict
-- From the repository root: `lune run boxes/tests/run.luau` (lib/ modules, then both halves end to end).
local check = require("./check")
require("./test_view")
require("./test_line")
require("./test_client")
require("./test_chat")
require("./test_host")
require("./test_window")
print(`all {check.count} checks passed`)
