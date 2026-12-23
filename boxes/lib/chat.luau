--!strict
-- A box's agent, without any I/O: what it is told when it starts, the command line that starts it, which of
-- the window's agents it is, and what a send led to in words. No `tern` here.

local Chat = {}

-- An agent as a window lists it.
export type Agent = {
	pane: number,
	state: string,
	cwd: string,
	command: string?,
	model: string?,
	last: string?,
	session: string?,
	error: string?,
}
-- One message of an agent's conversation, its tool calls folded to a line each.
export type Message = { role: string, text: string, tools: { string } }
-- What is remembered of a box's agent between windows and reloads.
export type Memory = { pane: number?, session: string?, command: string? }

export type Box = { id: string, label: string, aliases: { string }, board: string? }

-- The session the boxes' agents get their tabs in.
Chat.SESSION = "Boxes"
-- How many messages of a conversation the pane shows.
Chat.MESSAGES = 40
-- The most of one message that travels between the halves.
Chat.TEXT_CHARS = 8000

Chat.SUGGESTIONS = {
	"What is this box doing right now?",
	"Work out the bus protocol and keep a protocol card",
	"Why does it keep dropping off Wi-Fi?",
}

local BOARD_NAMES: { [string]: string } = {
	lg = "Wired bus adapter",
	mhi = "VRF bus adapter A",
	toshiba = "VRF bus adapter B",
	rf = "RF board",
	arm = "Arm and camera",
}

--- What a box's agent starts from: which box it looks after, where it works, what it reads first and
--- keeps up to date, and the rules of the tools.
function Chat.briefing(box: Box, home: string, port: string?): string
	local also = if #box.aliases > 0 then ` (also called {table.concat(box.aliases, ", ")})` else ""
	local lines = {
		"--- Who you look after ---",
		`You are the agent of the ESP box {box.label}{also}, id {box.id}.`,
	}
	if box.board then
		table.insert(lines, `Board: {BOARD_NAMES[box.board] or box.board} ({box.board}).`)
	end
	if port then
		table.insert(lines, `Its USB serial port on this computer: {port}.`)
	end
	table.insert(lines, "What you check, try and change fits this board and the system it drives.")
	table.insert(lines, "")
	table.insert(lines, "--- Where you work ---")
	table.insert(lines, `Your working folder is the box's home folder, {home}. It is your memory: a conversation ends, the folder stays.`)
	table.insert(lines, "- Read NOTES.md (the notebook: what was learned about this board), MEMORY.md (what you were doing, where you stopped, what comes next) and the protocol cards in protocols/ before you do anything else.")
	table.insert(lines, "- Keep them up to date: rewrite MEMORY.md before your turn ends, add what you learn to NOTES.md (the device_notes tool reads and writes it), and keep each protocol you work out on a protocol card (protocol_card).")
	table.insert(lines, "- Before your turn ends, add an entry to journal/<YYYY-MM-DD>.md (today's date; make the folder if it is missing): a heading `## HH:MM · message`, the request on the next lines, one line per thing you did as ``- HH:MM `tool` what``, then your answer with `> ` before each line.")
	table.insert(lines, "- events/<day>.jsonl holds every board event as it arrived; reports/ is for your write-ups, camera/, serial/ and firmware/ hold photos, what the board printed and images.")
	table.insert(lines, "")
	table.insert(lines, "--- Your tools ---")
	table.insert(lines, `The device_* and protocol_card tools of the "boxes" MCP server reach this box (name it "{box.label}") and the user's other boxes.`)
	table.insert(lines, "- Read a device before changing it, say what you changed and what it answered, and never change a device the user did not ask about. Start a firmware update only when the user asked for that update.")
	table.insert(lines, "- A box reports its own fault codes (F01 STM silent, F02 STM held in its bootloader, …) in device_status and as fault events; device_watch status explains each and says where to look.")
	table.insert(lines, "- Decoding a protocol: open a card for it (protocol_card save), then write every command and field you find into it at once as a guess, with what it does on the unit. Prove it before you mark it verified: send it and see the unit answer on the bus, take a camera photo of the unit, or ask the owner. A wrong verified entry costs more than a guess.")
	return table.concat(lines, "\n")
end

local OWNER_MARK = "--- The owner writes ---\n"

--- A message of the owner as the pane shows it: the one that started the agent without the briefing in
--- front of it. True when the briefing was left out.
function Chat.shown(text: string): (string, boolean)
	local at = string.find(text, OWNER_MARK, 1, true)
	if at and string.sub(text, 1, 26) == "--- Who you look after ---" then
		return string.sub(text, at + #OWNER_MARK), true
	end
	return text, false
end

--- Whether an agent command line runs omp (which resumes a conversation from its session file).
function Chat.is_omp(command: string?): boolean
	if not command then
		return false
	end
	local first = string.match(command, '^%s*"([^"]+)"') or string.match(command, "^%s*(%S+)") or ""
	local name = string.lower(string.match(first, "([^/\\]+)$") or first)
	return name == "omp" or name == "omp.exe" or name == "omp.cmd"
end

-- A file path as a command-line word: a Windows path goes with forward slashes, which every shell and omp read
-- the same way; quoted when it holds anything a shell could read as more than one word.
local function path_word(path: string): string
	if string.match(path, "^%a:[/\\]") then
		path = string.gsub(path, "\\", "/")
	end
	if string.match(path, "^[%w%._%-/\\:~+=@]+$") then
		return path
	end
	return '"' .. string.gsub(path, '"', '\\"') .. '"'
end

-- An omp command line without the conversation it resumed before.
local function without_resume(command: string): string
	local out = string.gsub(command, '%s+%-%-resume%s+"[^"]*"', "")
	out = string.gsub(out, "%s+%-%-resume%s+%S+", "")
	return out
end

--- How a box's agent is started with the owner's `text`. Its last conversation is taken up again when
--- that was omp's and its session file is still there (`session_there`); then the briefing is in it
--- already. Otherwise the agent is the one Tern's settings name and reads the briefing first.
function Chat.start(memory: Memory?, briefing: string, text: string, session_there: boolean): { prompt: string, command: string? }
	local session = memory and memory.session
	if memory and session and session_there and (memory.command == nil or Chat.is_omp(memory.command)) then
		local command = if memory.command then without_resume(memory.command) else "omp"
		return { prompt = text, command = command .. " --resume " .. path_word(session) }
	end
	return { prompt = briefing .. "\n\n" .. OWNER_MARK .. text }
end

-- A folder path as it compares: forward slashes, no trailing one, case ignored (Windows spells it either way).
local function folder_key(path: string): string
	local key = string.lower((string.gsub(path, "\\", "/")))
	return (string.gsub(key, "/+$", ""))
end

--- The agent of a box among the agents a window lists: the pane remembered for it while that still runs an
--- agent, else an agent that works in the box's home folder (one that still runs before one that ended).
function Chat.match(agents: { Agent }, home: string?, memory: Memory?): Agent?
	local remembered: Agent? = nil
	local at_home: Agent? = nil
	local want = if home then folder_key(home) else nil
	for _, agent in agents do
		if memory and memory.pane == agent.pane then
			remembered = agent
		end
		if want and folder_key(agent.cwd) == want and (not at_home or (at_home.state == "exited" and agent.state ~= "exited")) then
			at_home = agent
		end
	end
	if remembered and remembered.state ~= "exited" then
		return remembered
	end
	return at_home or remembered
end

--- An agent's state for a person, and the tone to show it in.
function Chat.state_words(agent: Agent?): (string, string)
	if not agent then
		return "Not started", "muted"
	elseif agent.state == "working" then
		return "Working", "accent"
	elseif agent.state == "waiting_input" then
		return "Waiting for your answer", "warning"
	elseif agent.state == "exited" then
		return "Ended", "muted"
	end
	return "Idle", "neutral"
end

--- What became of a message, in a sentence, and its tone: `started`, `accepted`, `queued`, `busy`, `exited`,
--- or a failure with its reason.
function Chat.outcome_words(result: string, label: string, error: string?): (string, string)
	if result == "started" then
		return `{label}'s agent started in the Boxes session with your message.`, "success"
	elseif result == "accepted" then
		return "Sent.", "success"
	elseif result == "queued" then
		return "Queued: it gets your message when its pane is ready.", "info"
	elseif result == "busy" then
		return "Not sent: its pane still holds a message it has not taken. Your text is kept; send again in a moment.", "warning"
	elseif result == "exited" then
		return "Its agent has ended; send again to start a new one.", "warning"
	end
	return "Not sent: " .. (error or "the window gave no reason") .. ".", "error"
end

--- One tool call of a conversation in a line: its name, what it worked on, and how it ended when not well.
function Chat.tool_line(tool: { [string]: any }): string
	local name = if type(tool.name) == "string" and tool.name ~= "" then tool.name else "tool"
	local target = if type(tool.target) == "string" then tool.target elseif type(tool.title) == "string" then tool.title else ""
	target = string.gsub(target, "%s+", " ")
	if #target > 140 then
		target = string.sub(target, 1, 139) .. "…"
	end
	local line = if target ~= "" then name .. " " .. target else name
	local status = tool.status
	if status == "error" or status == "failed" then
		line ..= " · failed"
	elseif status == "running" or status == "pending" then
		line ..= " · running"
	end
	return line
end

--- At most the first `max` bytes of `text`, never ending inside a character, with a mark where it was cut.
function Chat.cut(text: string, max: number): string
	if #text <= max then
		return text
	end
	local at = max
	while at > 0 and bit32.band(string.byte(text, at + 1), 0xC0) == 0x80 do
		at -= 1
	end
	return string.sub(text, 1, at) .. "\n…"
end

return Chat
