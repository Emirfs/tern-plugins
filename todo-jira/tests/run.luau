--!strict
-- From the repository root: `lune run todo-jira/tests/run.luau` (the lib/ modules; the Python side has its own
-- suite, `python -B -m unittest discover -s todo-jira/tests`).
local check = require("./check")
require("./test_hand")
require("./test_activity")
require("./test_field")
require("./test_board")
require("./test_host")
print(`all {check.count} checks passed`)
