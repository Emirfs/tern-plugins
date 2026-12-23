--!strict
-- lib/chat and lib/model: a box's agent without a window, and the pane's own bookkeeping.
local check = require("./check")
local Chat = require("../lib/chat")
local Model = require("../lib/model")

local function has(text: string, part: string): boolean
	return string.find(text, part, 1, true) ~= nil
end

local BENCH = { id = "fa-0000aaaa", label = "Bench", aliases = { "desk" }, board = "lg" }
local HOME = "C:\\Users\\sam\\Documents\\Boxes\\bench"

-- The briefing: who the agent looks after, where it works, what it reads first, the tools' rules
do
	local text = Chat.briefing(BENCH, HOME, "COM7")
	check.truthy(has(text, "the ESP box Bench (also called desk), id fa-0000aaaa"), "which box")
	check.truthy(has(text, "Board: Wired bus adapter (lg)."), "its board in words")
	check.truthy(has(text, "Its USB serial port on this computer: COM7."), "its serial port")
	check.truthy(has(text, "Your working folder is the box's home folder, " .. HOME), "where it works")
	check.truthy(has(text, "Read NOTES.md") and has(text, "MEMORY.md") and has(text, "protocol cards in protocols/"), "what it reads first")
	check.truthy(has(text, "journal/<YYYY-MM-DD>.md") and has(text, "## HH:MM · message"), "the journal the pane reads, in its format")
	check.truthy(has(text, 'tools of the "boxes" MCP server'), "its tools")
	check.truthy(has(text, "Read a device before changing it") and has(text, "never change a device the user did not ask about"), "the tools' rule")
	local plain = Chat.briefing({ id = "fa-1", label = "Spare", aliases = {} }, "/home/sam/Boxes/spare", nil)
	check.eq(has(plain, "Board:") or has(plain, "serial port") or has(plain, "also called"), false, "nothing is said about what is not known")
end

-- Starting an agent: a fresh one reads the briefing, omp's last conversation is taken up again
do
	local fresh = Chat.start(nil, "BRIEFING", "What is it doing?", false)
	check.eq(fresh.command, nil, "a first start uses the agent Tern's settings name")
	check.eq(fresh.prompt, "BRIEFING\n\n--- The owner writes ---\nWhat is it doing?", "the briefing, then the owner's words")

	local kept = { pane = 9, session = "C:\\Users\\sam\\.omp\\sessions\\a b.jsonl", command = "omp --model big --resume C:/old/session.jsonl" }
	local again = Chat.start(kept, "BRIEFING", "And now?", true)
	check.eq(again.prompt, "And now?", "a conversation that goes on already has the briefing")
	check.eq(again.command, 'omp --model big --resume "C:/Users/sam/.omp/sessions/a b.jsonl"', "omp resumes its session file, the old one left out, the path quoted")
	check.eq(Chat.start({ session = "/home/sam/s.jsonl" }, "B", "x", true).command, "omp --resume /home/sam/s.jsonl", "omp typed at a prompt has no command of its own")
	check.eq(Chat.start(kept, "BRIEFING", "And now?", false).command, nil, "a session file that is gone is not resumed")
	check.eq(Chat.start({ session = "s.jsonl", command = "claude" }, "B", "x", true).command, nil, "another agent has no session to resume")

	check.eq(Chat.is_omp("omp"), true, "omp")
	check.eq(Chat.is_omp('"C:\\Program Files\\omp\\omp.exe" --model big'), true, "omp by its path")
	check.eq(Chat.is_omp("claude --resume"), false, "another agent")
	check.eq(Chat.is_omp(nil), false, "no command")
end

-- Which of a window's agents is the box's
do
	local agents = {
		{ pane = 4, state = "idle", cwd = "C:\\Work\\app" },
		{ pane = 7, state = "exited", cwd = "c:/users/sam/Documents/Boxes/bench/" },
		{ pane = 8, state = "working", cwd = HOME },
	}
	check.eq((Chat.match(agents, HOME, nil) :: any).pane, 8, "the agent that works in the box's home, a running one before one that ended")
	check.eq((Chat.match(agents, HOME, { pane = 4 }) :: any).pane, 4, "the pane remembered for the box wins while its agent runs")
	check.eq((Chat.match(agents, HOME, { pane = 7 }) :: any).pane, 8, "a remembered agent that ended gives way to one that runs")
	check.eq((Chat.match({ agents[2] }, HOME, nil) :: any).pane, 7, "an ended agent is still the box's while no other is")
	check.eq(Chat.match({ agents[1] }, HOME, nil), nil, "an agent elsewhere is not")
	check.eq(Chat.match(agents, nil, nil), nil, "a box without a home has no agent to find")
end

-- Words: an agent's state, what became of a message, a tool call in a line
do
	check.same({ Chat.state_words(nil) }, { "Not started", "muted" }, "no agent")
	check.same({ Chat.state_words({ pane = 1, state = "working", cwd = "" }) }, { "Working", "accent" }, "working")
	check.same({ Chat.state_words({ pane = 1, state = "waiting_input", cwd = "" }) }, { "Waiting for your answer", "warning" }, "it asks")
	check.same({ Chat.state_words({ pane = 1, state = "exited", cwd = "" }) }, { "Ended", "muted" }, "ended")

	check.same({ Chat.outcome_words("accepted", "Bench", nil) }, { "Sent.", "success" }, "accepted")
	check.truthy(has((Chat.outcome_words("queued", "Bench", nil)), "Queued"), "queued behind its start")
	local busy, tone = Chat.outcome_words("busy", "Bench", nil)
	check.truthy(has(busy, "Not sent") and has(busy, "Your text is kept"), "busy: said honestly, and the text stays")
	check.eq(tone, "warning", "as a warning")
	check.truthy(has((Chat.outcome_words("started", "Bench", nil)), "Bench's agent started in the Boxes session"), "started")
	check.same({ Chat.outcome_words("failed", "Bench", "omp was not found") }, { "Not sent: omp was not found.", "error" }, "a failure with its reason")

	check.eq(Chat.tool_line({ name = "device_command", target = "STM  BUS\nSTATUS", status = "done" }), "device_command STM BUS STATUS", "name and target on one line")
	check.eq(Chat.tool_line({ name = "bash", target = "bun test", status = "error" }), "bash bun test · failed", "a failed call says so")
	check.eq(Chat.tool_line({ name = "read", status = "running" }), "read · running", "one still running")
	check.eq(#Chat.tool_line({ name = "write", target = string.rep("x", 500) }), #"write " + 139 + #"…", "a long target is cut")

	local shown, briefed = Chat.shown(Chat.start(nil, Chat.briefing(BENCH, HOME, nil), "Hello", false).prompt)
	check.same({ shown, briefed }, { "Hello", true }, "the message that started the agent shows without the briefing")
	check.same({ Chat.shown("--- The owner writes ---\nnot a briefing") }, { "--- The owner writes ---\nnot a briefing", false }, "other text is shown as it is")
	check.eq(Chat.cut("çatı", 3), "ça\n…", "a cut never splits a character")
end

-- The files of a home as the tree shows them
do
	local files: { Model.HomeFile } = {
		{ path = "events", name = "events", dir = true, children = {
			{ path = "events/2026-03-01.jsonl", name = "2026-03-01.jsonl", dir = false },
			{ path = "events/old", name = "old", dir = true, children = { { path = "events/old/a.jsonl", name = "a.jsonl", dir = false } } },
		} },
		{ path = "NOTES.md", name = "NOTES.md", dir = false },
	}
	local function paths(open: { [string]: boolean }): string
		local out = {}
		for _, file in Model.rows(files, open) do
			table.insert(out, file.path)
		end
		return table.concat(out, " ")
	end
	check.eq(paths({}), "events NOTES.md", "closed folders show themselves only")
	check.eq(paths({ events = true }), "events events/2026-03-01.jsonl events/old NOTES.md", "an open folder shows its children")
	check.eq(paths({ ["events/old"] = true }), "events NOTES.md", "a folder open inside a closed one stays out of sight")
	check.eq((Model.file(files, "events/old/a.jsonl") :: any).name, "a.jsonl", "a file is found by its path")
	check.eq(Model.file(files, "events/none"), nil, "or not at all")
end
