--!strict
-- From the repository root: `lune run talk/tests/run.luau` (the engine alone, then both halves under a stub Tern).
local check = require("./check")
require("./test_engine")
require("./test_host")
require("./test_window")
print(`all {check.count} checks passed`)
