--!strict
-- The message store: every message and notice of every thread, oldest first, kept to the newest 2,000. It
-- lives in memory and is written as JSON lines (`messages.jsonl`), one row a line and a last line that counts
-- them, so a file cut short by a crash is told from a whole one. Pure: no `tern`; the caller supplies the
-- JSON functions.

local Guard = require("./guard")

local Store = {}
Store.__index = Store

--- How many rows are kept. Rows still on their way or held are never cut.
Store.KEEP = 2000

--- pending: waiting for the receiver · handed: given to a window to deliver, its report awaited ·
--- delivered: Tern took it for the receiver (or the bot's wake file was written) · held: the loop guard keeps
--- it until the owner decides · dropped: the owner dropped it · failed: it never reached the receiver.
export type State = "pending" | "handed" | "delivered" | "held" | "dropped" | "failed"

export type Row = {
	id: number,
	--- When it was written, ms since the epoch.
	at: number,
	--- The pair's thread (`Guard.thread` of the two agent ids).
	thread: string,
	--- `notice`: Talk's own line in a thread, its code in `note` (`held:rate`, `held:quiet`, `resumed`, `dropped`).
	kind: "message" | "notice",
	--- Handles at the time of writing; `owner` for the owner.
	from: string,
	--- `pane:<id>` or `bot:<handle>`; absent for the owner.
	from_agent: string?,
	from_engine: string?,
	to: string,
	to_agent: string?,
	to_engine: string?,
	text: string,
	state: State,
	delivered_at: number?,
	--- Why it was held, dropped or failed.
	note: string?,
	--- The sender's request id while it still waits for its answer (`results/<ref>.json`).
	ref: string?,
	--- When it last became pending: the ten minutes a busy receiver gets count from here.
	queued_at: number?,
	--- The window it was handed to, and when; `attempt` counts the hand-outs, and a window's report counts
	--- only for the attempt it was given.
	window: string?,
	handed_at: number?,
	attempt: number?,
	--- How often the receiver was busy, and when it is asked again.
	tries: number?,
	retry_at: number?,
}

export type Store = typeof(setmetatable({} :: { rows: { Row }, seq: number, dirty: boolean, lines: { [Row]: string } }, Store))

local OPEN: { [string]: boolean } = { pending = true, handed = true, held = true }

--- `last_id` is the highest id ever given (the host keeps it apart from the rows): ids never start over,
--- whatever became of the file.
function Store.new(rows: { Row }?, last_id: number?): Store
	local list: { Row } = rows or {}
	table.sort(list, function(a: Row, b: Row)
		return a.id < b.id
	end)
	local self = setmetatable({ rows = list, seq = last_id or 0, dirty = false, lines = {} }, Store)
	for _, row in self.rows do
		self.seq = math.max(self.seq, row.id)
	end
	return self
end

--- Rows from the text of `messages.jsonl`; lines that are not a row (a torn write) are left out. The second
--- result says the text is whole: its last line counts exactly the rows before it.
function Store.parse(text: string, decode: (string) -> any): ({ Row }, boolean)
	local rows: { Row } = {}
	local whole = false
	for line in string.gmatch(text, "[^\r\n]+") do
		local ok, row = pcall(decode, line)
		whole = false
		if ok and type(row) == "table" and row.id == nil and type(row.rows) == "number" then
			whole = row.rows == #rows
		elseif
			ok
			and type(row) == "table"
			and type(row.id) == "number"
			and type(row.at) == "number"
			and type(row.thread) == "string"
			and type(row.from) == "string"
			and type(row.to) == "string"
			and type(row.text) == "string"
			and type(row.state) == "string"
		then
			row.kind = if row.kind == "notice" then "notice" else "message"
			table.insert(rows, row)
		end
	end
	return rows, whole and string.sub(text, -1) == "\n"
end

--- The rows to start from. The store is written twice, `messages.jsonl.new` first and then `messages.jsonl`
--- (there is no rename to do it in one step), so a crash leaves at least one of them whole: the `.new` file
--- wins when it is whole and no older than the main one; else the main file's rows, a torn end left out.
function Store.load(main: string?, new: string?, decode: (string) -> any): { Row }
	local function last_id(rows: { Row }): number
		local last = 0
		for _, row in rows do
			last = math.max(last, row.id)
		end
		return last
	end
	local from_main = if main then Store.parse(main, decode) else {}
	if new then
		local from_new, whole = Store.parse(new, decode)
		if whole and last_id(from_new) >= last_id(from_main) then
			return from_new
		end
	end
	return from_main
end

--- The store as the text of `messages.jsonl`. Unchanged rows keep the line they had.
function Store.dump(self: Store, encode: (any) -> string): string
	local out = table.create(#self.rows + 2)
	for i, row in self.rows do
		local line = self.lines[row]
		if line == nil then
			line = encode(row)
			self.lines[row] = line
		end
		out[i] = line
	end
	table.insert(out, encode({ rows = #self.rows }))
	table.insert(out, "")
	return table.concat(out, "\n")
end

--- Stores a message or notice under the next id; the oldest settled rows go once there are too many.
function Store.add(self: Store, row: { [string]: any }): Row
	self.seq += 1
	row.id = self.seq
	local stored = row :: any
	table.insert(self.rows, stored)
	local over = #self.rows - Store.KEEP
	local i = 1
	while over > 0 and i <= #self.rows do
		local old = self.rows[i]
		if OPEN[old.state] then
			i += 1
		else
			self.lines[old] = nil
			table.remove(self.rows, i)
			over -= 1
		end
	end
	self.dirty = true
	return stored
end

function Store.get(self: Store, id: number): Row?
	-- Ids ascend: a binary search.
	local lo, hi = 1, #self.rows
	while lo <= hi do
		local mid = (lo + hi) // 2
		local row = self.rows[mid]
		if row.id == id then
			return row
		elseif row.id < id then
			lo = mid + 1
		else
			hi = mid - 1
		end
	end
	return nil
end

--- Changes fields of a row (`false` clears one).
function Store.set(self: Store, row: Row, change: { [string]: any })
	local target = row :: any
	for key, value in change do
		target[key] = if value == false then nil else value
	end
	self.lines[row] = nil
	self.dirty = true
end

--- Times of the messages between the thread's two agents (not the owner's, not notices), whatever became of them.
function Store.agent_times(self: Store, thread: string): { number }
	local times: { number } = {}
	for _, row in self.rows do
		if row.thread == thread and row.kind == "message" and row.from_agent and row.to_agent then
			table.insert(times, row.at)
		end
	end
	return times
end

--- When the owner last acted on the thread: wrote into it, let it go on or dropped what it held, or wrote to
--- either of its agents; 0 for never.
function Store.owner_since(self: Store, thread: string): number
	local a, b = Guard.sides(thread)
	for i = #self.rows, 1, -1 do
		local row = self.rows[i]
		if row.from == Guard.OWNER and row.from_agent == nil then
			if row.thread == thread or (row.to_agent ~= nil and (row.to_agent == a or row.to_agent == b)) then
				return row.at
			end
		end
	end
	return 0
end

--- The thread's held messages, oldest first.
function Store.held(self: Store, thread: string): { Row }
	local out: { Row } = {}
	for _, row in self.rows do
		if row.thread == thread and row.state == "held" then
			table.insert(out, row)
		end
	end
	return out
end

--- The thread's rows, oldest first; the newest `limit` of them.
function Store.latest(self: Store, thread: string, limit: number): { Row }
	local out: { Row } = {}
	for i = #self.rows, 1, -1 do
		local row = self.rows[i]
		if row.thread == thread then
			table.insert(out, 1, row)
			if #out >= limit then
				break
			end
		end
	end
	return out
end

--- Whether any message to or from `agent` is still on its way or held.
function Store.waits(self: Store, agent: string): boolean
	for _, row in self.rows do
		if OPEN[row.state] and (row.to_agent == agent or row.from_agent == agent) then
			return true
		end
	end
	return false
end

return Store
