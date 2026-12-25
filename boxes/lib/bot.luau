--!strict
-- A box's bot, without any I/O. The Bots plugin owns every agent; a box's bot is the bot the person picked
-- for it in the pane, else the bot whose folder is the box's home folder. This module reads what Bots writes (its directory `bots.json`, a bot's `chat.jsonl` and
-- `activity.jsonl`) and makes the text of the three files Boxes writes for it: a wake with the owner's words,
-- the answer to a question of the bot's, and the request to make a bot. No `tern` here: a file's text comes
-- in as a string, with the function that decodes JSON.

local Bot = {}

type Decode = (text: string) -> any

-- A question of the bot's that waits for the owner.
export type Ask = { id: string, text: string, choices: { string }, at: string? }

-- A bot as the directory lists it.
export type Entry = {
	handle: string,
	name: string,
	role: string?,
	-- `off`, `paused`, `outside hours`, `idle`, `checking`, `waiting its turn`, `waiting for a window`,
	-- `working`, `needs you`. A bot whose question waits for the owner is `idle` with an `ask`.
	state: string,
	-- Why it cannot work as it is (a definition that does not validate, a start that keeps failing).
	problem: string?,
	folder: string?,
	-- The pane its agent runs in, while it has one.
	pane: number?,
	ask: Ask?,
	working_since: string?,
}

-- One entry of a bot's conversation with the owner.
export type Row = {
	at: number,
	-- `owner`, `bot`, `ask`, `answer`, `wake`, `routine`.
	kind: string,
	text: string,
	-- ask: the question's id and its choices; answer: the id of the question it answers.
	id: string?,
	choices: { string }?,
	ask: string?,
	-- wake: `check`, `schedule` or `message`, and who wrote the message.
	trigger: string?,
	from: string?,
	-- routine: what was done to it and by whom.
	op: string?,
	by: string?,
}

-- One thing a bot did: `what` names the kind in words, `tone` is its color.
export type Act = { at: number, kind: string, what: string, tone: string, text: string, detail: string? }

export type Box = { id: string, label: string, aliases: { string }, board: string? }

-- A message that is still there this long after it was written was not taken.
Bot.NOT_TAKEN_MS = 10000
-- How long a request to make a bot waits for its answer.
Bot.ANSWER_MS = 20000

-- How the Bots plugin is installed.
Bot.INSTALL = "tern plugin install github.com/Emirfs/tern-plugins/bots"

Bot.SUGGESTIONS = {
	"What is this box doing right now?",
	"Work out the bus protocol and keep a protocol card",
	"Why does it keep dropping off Wi-Fi?",
}

local BOARD_NAMES: { [string]: string } = {
	lg = "Wired bus adapter",
	mhi = "VRF bus adapter A",
	toshiba = "VRF bus adapter B",
	rf = "RF board",
	vmi = "VRF gateway (XYE)",
	arm = "Arm and camera",
}

---------------------------------------------------------------------------
-- Folders

--- A folder in the form two folders are compared in: one kind of slash, no separator at the end and, on
--- Windows, no letter case.
function Bot.fold(path: string, windows: boolean): string
	local folded = string.gsub(path, "\\", "/")
	folded = string.gsub(folded, "/+", "/")
	if #folded > 1 then
		folded = string.gsub(folded, "/$", "")
	end
	return if windows then string.lower(folded) else folded
end

function Bot.same_folder(a: string?, b: string?, windows: boolean): boolean
	return a ~= nil and b ~= nil and a ~= "" and b ~= "" and Bot.fold(a, windows) == Bot.fold(b, windows)
end

--- A folder in a few characters, for a list: its last two parts.
function Bot.brief(path: string): string
	local parts: { string } = {}
	for part in string.gmatch(path, "[^/\\]+") do
		table.insert(parts, part)
	end
	if #parts <= 2 then
		return path
	end
	return "…/" .. parts[#parts - 1] .. "/" .. parts[#parts]
end

--- The Bots plugin's data folder: the folder `bots` beside this plugin's own.
function Bot.data(own: string): string
	local sep = if string.find(own, "\\", 1, true) then "\\" else "/"
	local trimmed = string.gsub(own, "[/\\]+$", "")
	local parent = string.match(trimmed, "^(.*)[/\\][^/\\]+$") or trimmed
	return parent .. sep .. "bots"
end

--- The files of `<bots data>` Boxes reads and writes, joined with the folder's own separator.
function Bot.files(data: string): {
	directory: string,
	wake_dir: string,
	requests_dir: string,
	chat: (handle: string) -> string,
	activity: (handle: string) -> string,
	wake: (id: string) -> string,
	request: (id: string) -> string,
	answer: (id: string) -> string,
}
	local sep = if string.find(data, "\\", 1, true) then "\\" else "/"
	local function join(...: string): string
		return table.concat({ data, ... }, sep)
	end
	return {
		directory = join("bots.json"),
		wake_dir = join("wake"),
		requests_dir = join("requests"),
		chat = function(handle)
			return join("bots", handle, "chat.jsonl")
		end,
		activity = function(handle)
			return join("bots", handle, "activity.jsonl")
		end,
		wake = function(id)
			return join("wake", id .. ".json")
		end,
		request = function(id)
			return join("requests", id .. ".json")
		end,
		answer = function(id)
			return join("answers", id .. ".json")
		end,
	}
end

---------------------------------------------------------------------------
-- Reading what Bots writes

local function text_of(value: any): string?
	return if type(value) == "string" and value ~= "" then value else nil
end

local function strings(value: any): { string }
	local out: { string } = {}
	if type(value) == "table" then
		for _, each in value do
			if type(each) == "string" and each ~= "" then
				table.insert(out, each)
			end
		end
	end
	return out
end

--- The bots of a `bots.json`; nil when the text is not a directory this plugin knows (written in place, a
--- reader may catch it half written: read it again).
function Bot.directory(text: string, decode: Decode): { Entry }?
	local ok, doc = pcall(decode, text)
	if not ok or type(doc) ~= "table" or doc.v ~= 1 or type(doc.bots) ~= "table" then
		return nil
	end
	local bots: { Entry } = {}
	for _, raw in doc.bots do
		if type(raw) == "table" and type(raw.handle) == "string" and raw.handle ~= "" then
			local ask: Ask? = nil
			if type(raw.ask) == "table" and type(raw.ask.id) == "string" and type(raw.ask.text) == "string" then
				ask = { id = raw.ask.id, text = raw.ask.text, choices = strings(raw.ask.choices), at = text_of(raw.ask.at) }
			end
			table.insert(bots, {
				handle = raw.handle,
				name = text_of(raw.name) or raw.handle,
				role = text_of(raw.role),
				state = text_of(raw.state) or "off",
				problem = text_of(raw.problem),
				folder = text_of(raw.folder),
				pane = if type(raw.pane) == "number" then raw.pane else nil,
				ask = ask,
				working_since = text_of(raw.working_since),
			})
		end
	end
	return bots
end

--- The bot whose folder is `home`: one that can work before one that needs fixing.
function Bot.find(bots: { Entry }?, home: string?, windows: boolean): Entry?
	local found: Entry? = nil
	local listed: { Entry } = bots or {}
	for _, bot in listed do
		if Bot.same_folder(bot.folder, home, windows) then
			if not bot.problem then
				return bot
			end
			found = found or bot
		end
	end
	return found
end

--- A box's bot: the bot the person picked for the box while the directory lists it, else the bot whose
--- folder is the box's home. The second value says that it is the picked one.
function Bot.of(bots: { Entry }?, pick: string?, home: string?, windows: boolean): (Entry?, boolean)
	if pick then
		local listed: { Entry } = bots or {}
		for _, bot in listed do
			if bot.handle == pick then
				return bot, true
			end
		end
	end
	return Bot.find(bots, home, windows), false
end

local STATES: { [string]: { string } } = {
	off = { "Off", "muted" },
	paused = { "Paused", "warning" },
	["outside hours"] = { "Outside its hours", "muted" },
	idle = { "Idle", "muted" },
	checking = { "Checking", "accent" },
	["waiting its turn"] = { "Waiting its turn", "accent" },
	["waiting for a window"] = { "Waiting for a Tern window", "warning" },
	working = { "Working", "accent" },
	["needs you"] = { "Waiting on you", "warning" },
}

--- A bot's state in words, and the tone to show them in. `since` is when it started working, already in
--- words (`09:12`).
function Bot.state_words(bot: Entry, since: string?): (string, string)
	if bot.problem then
		return "Needs fixing", "error"
	end
	-- A question that waits is carried by `ask` alone: the bot itself may be idle.
	if bot.ask and bot.state ~= "working" then
		return "Waiting on you", "warning"
	end
	local known = STATES[bot.state]
	if not known then
		return (string.gsub(bot.state, "^%l", string.upper)), "muted"
	elseif bot.state == "working" and since then
		return "Working since " .. since, known[2]
	end
	return known[1], known[2]
end

--- What a message written now will meet: nil when the bot takes it as it comes.
function Bot.waits(bot: Entry): string?
	if bot.problem then
		return "It cannot take a message until it is fixed in Bots."
	elseif bot.state == "paused" then
		return "It is paused: a message waits until it is resumed in Bots."
	elseif bot.state == "off" then
		return "It is off: a message waits until it is switched on in Bots."
	end
	return nil
end

--- The word a tab or a list row carries for the bot: nil when there is nothing to say.
function Bot.badge(bot: Entry?): string?
	if not bot then
		return nil
	elseif bot.problem then
		return "needs fixing"
	elseif bot.ask or bot.state == "needs you" then
		return "asks you"
	elseif bot.state == "working" then
		return "working"
	end
	return nil
end

local CHAT_KINDS: { [string]: boolean } = { owner = true, bot = true, ask = true, answer = true, wake = true, routine = true }

local function lines(text: string, decode: Decode): { any }
	local out: { any } = {}
	for line in string.gmatch(text, "[^\r\n]+") do
		local ok, raw = pcall(decode, line)
		if ok and type(raw) == "table" and type(raw.kind) == "string" then
			table.insert(out, raw)
		end
	end
	return out
end

--- The entries of a `chat.jsonl`, oldest first. A line that is no entry (half written, a kind from a later
--- version) is left out.
function Bot.chat(text: string, decode: Decode): { Row }
	local rows: { Row } = {}
	for _, raw in lines(text, decode) do
		if CHAT_KINDS[raw.kind] then
			table.insert(rows, {
				at = if type(raw.at) == "number" then raw.at else 0,
				kind = raw.kind,
				text = if type(raw.text) == "string" then raw.text else "",
				id = text_of(raw.id),
				choices = if raw.kind == "ask" then strings(raw.choices) else nil,
				ask = if raw.kind == "answer" then text_of(raw.ask) else nil,
				trigger = text_of(raw.trigger),
				from = text_of(raw.from),
				op = text_of(raw.op),
				by = text_of(raw.by),
			})
		end
	end
	return rows
end

local ACTS: { [string]: { string } } = {
	wake = { "Woken", "accent" },
	turn = { "Finished", "success" },
	told = { "Told you", "muted" },
	ask = { "Asked you", "warning" },
	answer = { "You answered", "muted" },
	lesson = { "Lesson", "info" },
	recipe = { "Recipe", "info" },
	routine = { "Routine", "info" },
	failure = { "Failed", "error" },
	stopped = { "Stopped", "warning" },
	setup = { "Setup", "muted" },
}

--- The entries of an `activity.jsonl`, newest first.
function Bot.activity(text: string, decode: Decode): { Act }
	local acts: { Act } = {}
	local all = lines(text, decode)
	for i = #all, 1, -1 do
		local raw = all[i]
		local known = ACTS[raw.kind]
		table.insert(acts, {
			at = if type(raw.at) == "number" then raw.at else 0,
			kind = raw.kind,
			what = if known then known[1] else (string.gsub(raw.kind, "^%l", string.upper)),
			tone = if known then known[2] else "muted",
			text = if type(raw.text) == "string" then raw.text else "",
			detail = text_of(raw.detail),
		})
	end
	return acts
end

-- A routine's sentence as Bots keeps it, without the command line of a check: how often it looks says enough.
local function plain(sentence: string): string
	return (string.gsub(sentence, "^When `.-` reports something %(looked at (every [^%)]+)%)", function(every: string): string
		return string.upper(string.sub(every, 1, 1)) .. string.sub(every, 2) .. ", when its check finds something"
	end))
end

--- A marker of the conversation in words, what woke the bot or what became of a routine, and the whole of it
--- for a tooltip.
function Bot.marker(row: Row): (string, string)
	if row.kind == "routine" then
		local by = if row.by == "owner" then "you" elseif row.by == "bot" then "the bot" else (row.by or "someone")
		return `Routine {row.op or "changed"} by {by}: {plain(row.text)}`, row.text
	end
	return if row.trigger == "check" then "Its check found something" else "A routine woke it: " .. row.text, plain(row.text)
end

--- What a bot's mark says: a name that ends in a number keeps it ("pump 2" is P2), as the Bots pane has it.
function Bot.mark(name: string): string
	local letter, number = string.match(name, "^%s*(%a).-(%d%d?)%s*$")
	return if letter and number then string.upper(letter) .. number else name
end

--- The link that opens box `id` alone in a pane beside the others.
function Bot.link_beside(id: string): string
	return "tern-boxes:beside/" .. id
end

--- What Bots answered a request with; nil while the text is no answer yet.
function Bot.answer(text: string, decode: Decode): { ok: boolean, handle: string?, error: string? }?
	local ok, doc = pcall(decode, text)
	if not ok or type(doc) ~= "table" or type(doc.ok) ~= "boolean" then
		return nil
	end
	return { ok = doc.ok, handle = text_of(doc.handle), error = text_of(doc.error) }
end

---------------------------------------------------------------------------
-- What Boxes writes. The text is built here, key by key, so that the same input gives the same bytes.

local ESCAPES: { [string]: string } = { ['"'] = '\\"', ["\\"] = "\\\\", ["\n"] = "\\n", ["\r"] = "\\r", ["\t"] = "\\t" }

local function quote(text: string): string
	local escaped = string.gsub(text, '[%c"\\]', function(char: string): string
		return ESCAPES[char] or string.format("\\u%04x", string.byte(char))
	end)
	return '"' .. escaped .. '"'
end

--- A name for a wake or a request that no other has: `boxes-` and hexadecimal digits from the clock and a
--- count.
function Bot.id(clock_ms: number, count: number): string
	return string.format("boxes-%x-%x", math.floor(clock_ms) % 0x100000000, count % 0x10000)
end

--- The wake file that says `text` to the bot as the owner; with `ask`, as the answer to that question.
function Bot.wake_text(id: string, handle: string, text: string, ask: string?): string
	local parts = { '"v":1', '"id":' .. quote(id), '"handle":' .. quote(handle), '"text":' .. quote(text), '"owner":true' }
	if ask then
		table.insert(parts, '"ask":' .. quote(ask))
	end
	return "{" .. table.concat(parts, ",") .. "}\n"
end

--- What the box's bot is for, as its definition's `job`.
function Bot.job(box: Box): string
	local also = if #box.aliases > 0 then ` (also called {table.concat(box.aliases, ", ")})` else ""
	local board = if box.board then ` Its board is the {BOARD_NAMES[box.board] or box.board} ({box.board}).` else ""
	return `You look after the ESP box {box.label}{also}, id {box.id}.{board} Answer what the owner asks about it, find out why it misbehaves, work out the protocols of what it drives, and keep what you learn where the next conversation finds it.`
end

--- How the box's bot works, as its definition's `instructions`.
function Bot.instructions(box: Box, home: string, port: string?): string
	local lines = {
		`Your folder is the box's home folder, {home}.`,
		"- Read NOTES.md (the notebook: what was learned about this board) and the protocol cards in protocols/ before you do anything else.",
		"- Add what you learn to NOTES.md (the device_notes tool reads and writes it), and keep each protocol you work out on a protocol card (protocol_card).",
		"- events/<day>.jsonl holds every board event as it arrived; reports/ is for your write-ups; camera/, serial/ and firmware/ hold photos, what the board printed and images.",
		`The device_* and protocol_card tools of the "boxes" MCP server reach this box (name it "{box.label}") and the owner's other boxes.`,
		"- Read a device before changing it, say what you changed and what it answered, and never change a device the owner did not ask about. Ask the owner before you change anything on the board. Start a firmware update only when the owner asked for that update.",
		"- A box reports its own fault codes (F01 STM silent, F02 STM held in its bootloader, …) in device_status and as fault events; device_watch status explains each and says where to look.",
		"- Decoding a protocol: open a card for it (protocol_card save), then write every command and field you find into it at once as a guess, with what it does on the unit. Prove it before you mark it verified: send it and see the unit answer on the bus, take a camera photo of the unit, or ask the owner.",
	}
	if port then
		table.insert(lines, 2, `Its USB serial port on this computer: {port}.`)
	end
	return table.concat(lines, "\n")
end

--- The request that has Bots make the box's bot: named after the box, working in its home.
function Bot.create_text(box: Box, home: string, port: string?): string
	local parts = {
		'"v":1',
		'"op":"create"',
		'"by":"Boxes"',
		'"name":' .. quote(box.label),
		'"role":' .. quote("Looks after the box " .. box.label),
		'"job":' .. quote(Bot.job(box)),
		'"instructions":' .. quote(Bot.instructions(box, home, port)),
		'"cwd":' .. quote(home),
	}
	return "{" .. table.concat(parts, ",") .. "}\n"
end

---------------------------------------------------------------------------
-- Links the Bots plugin's window half claims

local function escape(text: string): string
	return (string.gsub(text, "[^%w%-_%.~]", function(char: string): string
		return string.format("%%%02X", string.byte(char))
	end))
end
Bot.escape = escape

--- Shows the Bots pane with this bot picked, on one of its views when named.
function Bot.link(handle: string, view: string?): string
	return "tern-bots:bot/" .. escape(handle) .. (if view then "/" .. view else "")
end

--- Ends the turn of the agent in that pane.
function Bot.link_stop(pane: number): string
	return string.format("tern-bots:stop/%d", pane)
end

--- Focuses that pane.
function Bot.link_pane(pane: number): string
	return string.format("tern-bots:pane/%d", pane)
end

return Bot
