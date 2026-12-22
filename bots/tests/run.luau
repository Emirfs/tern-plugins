--!strict
-- From the repository root: `lune run bots/tests/run.luau` (the timing grammar, then both halves end to end
-- over a stand-in Tern).
local check = require("./check")
require("./test_cron")
require("./test_text")
require("./test_host")
require("./test_window")
print(`all {check.count} checks passed`)
