--!strict
-- A bot's two records, each a file of one JSON object per line in its folder: `chat.jsonl` is its
-- conversation with the owner, `activity.jsonl` is what it did. Only the host half writes them. This module
-- reads and writes their text and answers questions about the entries; JSON coding comes in as functions.
-- No `tern` here.
--
-- A conversation entry is `{at, kind, text, …}` (`at` in epoch seconds):
--   owner    the owner wrote                              text
--   bot      the bot said (`via`: tell, or turn for the   text, via
--            last words of a turn in which it told nothing)
--   ask      the bot asked                                 text, id, choices?
--   answer   the owner answered                            text, ask (the question's id)
--   wake     a routine or another agent woke it: the       text, trigger (check, schedule, message), from?
--            routine's sentence, or what the agent wrote
--   routine  a routine was made, changed, paused or        text (its sentence), op, by (bot or owner)
--            stopped
--
-- An activity entry is `{at, kind, text, detail?}`; kinds: wake, turn, told, ask, answer, lesson, recipe,
-- routine, failure, stopped, setup.

local Log = {}

export type Entry = {
	at: number,
	kind: string,
	text: string,
	-- Conversation.
	via: string?,
	id: string?,
	choices: { string }?,
	ask: string?,
	trigger: string?,
	from: string?,
	op: string?,
	by: string?,
	-- Activity.
	detail: string?,
	took: number?,
}

-- The newest entries a file keeps.
Log.CHAT_KEPT = 400
Log.ACTIVITY_KEPT = 300

--- The entries in a file's text. A line that is no entry (half written, edited by hand into nonsense) is
--- left out; the rest still reads.
function Log.parse(text: string, decode: (string) -> any): { Entry }
	local out: { Entry } = {}
	for line in string.gmatch(text, "[^\r\n]+") do
		local ok, raw = pcall(decode, line)
		if ok and type(raw) == "table" and type(raw.at) == "number" and type(raw.kind) == "string" then
			if type(raw.text) ~= "string" then
				raw.text = ""
			end
			if raw.choices ~= nil then
				local choices: { string } = {}
				for _, choice in if type(raw.choices) == "table" then raw.choices else {} do
					if type(choice) == "string" and choice ~= "" then
						table.insert(choices, choice)
					end
				end
				raw.choices = if #choices > 0 then choices else nil
			end
			table.insert(out, raw)
		end
	end
	return out
end

--- The file's text for `entries`: one JSON object per line.
function Log.encode(entries: { Entry }, encode: (any) -> string): string
	local lines: { string } = {}
	for _, entry in entries do
		table.insert(lines, encode(entry))
	end
	return if #lines > 0 then table.concat(lines, "\n") .. "\n" else ""
end

--- Adds an entry, keeping the newest `kept`.
function Log.add(entries: { Entry }, entry: Entry, kept: number)
	table.insert(entries, entry)
	while #entries > kept do
		table.remove(entries, 1)
	end
end

--- The questions the owner has not answered, oldest first.
function Log.open_asks(entries: { Entry }): { Entry }
	local answered: { [string]: boolean } = {}
	for _, entry in entries do
		if entry.kind == "answer" and entry.ask then
			answered[entry.ask] = true
		end
	end
	local open: { Entry } = {}
	for _, entry in entries do
		if entry.kind == "ask" and entry.id and not answered[entry.id] then
			table.insert(open, entry)
		end
	end
	return open
end

--- The answer to question `id`, when the owner gave one.
function Log.answer_to(entries: { Entry }, id: string): Entry?
	for _, entry in entries do
		if entry.kind == "answer" and entry.ask == id then
			return entry
		end
	end
	return nil
end

--- The last thing either side said: what a roster line can show under a name.
function Log.last_words(entries: { Entry }): Entry?
	for i = #entries, 1, -1 do
		local kind = entries[i].kind
		if kind == "owner" or kind == "bot" or kind == "ask" or kind == "answer" then
			return entries[i]
		end
	end
	return nil
end

return Log
