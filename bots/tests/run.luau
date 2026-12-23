--!strict
-- From the repository root: `lune run bots/tests/run.luau` (the timing grammar, the definition and the words,
-- then both halves and the pane end to end over a stand-in Tern).
local check = require("./check")
require("./test_cron")
require("./test_text")
require("./test_def")
require("./test_words")
require("./test_host")
require("./test_pane")
require("./test_contract")
require("./test_window")
print(`all {check.count} checks passed`)
