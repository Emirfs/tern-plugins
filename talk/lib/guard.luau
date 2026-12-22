--!strict
-- The loop guard and the words agents read: when a pair of agents is held, how a message looks to its
-- receiver, and the thread two sides share. Pure: no `tern`.

local Guard = {}

--- The handle the owner writes as.
Guard.OWNER = "owner"
--- At most this many messages between two agents in a minute.
Guard.PAIR_PER_MINUTE = 6
--- At most this many messages in a thread since the owner last stepped in.
Guard.WITHOUT_OWNER = 12
--- The longest message, in characters.
Guard.MAX_TEXT = 8000
--- How every message Talk delivers starts; a user message that starts otherwise was typed by the owner.
Guard.MARK = "[talk]"

Guard.RATE_NOTE = `More than {Guard.PAIR_PER_MINUTE} messages in a minute between these two agents.`
Guard.QUIET_NOTE = `{Guard.WITHOUT_OWNER} messages back and forth without the owner.`

export type Verdict = { ok: boolean, reason: ("rate" | "quiet")?, note: string? }

--- What the guard says of one more message in a thread. `times` are the times (ms) of the messages between its
--- two agents so far, `since` when the owner last stepped in: only later messages count.
function Guard.check(times: { number }, now: number, since: number): Verdict
	local counted, recent = 0, 0
	for _, at in times do
		if at > since then
			counted += 1
			if at > now - 60000 then
				recent += 1
			end
		end
	end
	if recent >= Guard.PAIR_PER_MINUTE then
		return { ok = false, reason = "rate", note = Guard.RATE_NOTE }
	end
	if counted >= Guard.WITHOUT_OWNER then
		return { ok = false, reason = "quiet", note = Guard.QUIET_NOTE }
	end
	return { ok = true }
end

--- What a sender hears when its message is held.
function Guard.held_text(note: string): string
	return `Held: {note} The owner has to let this conversation go on. Do not retry.`
end

--- The thread of two sides (agent ids, or `owner`): the same whoever writes first.
function Guard.thread(a: string, b: string): string
	return if a < b then `{a}|{b}` else `{b}|{a}`
end

--- The two sides of a thread key.
function Guard.sides(thread: string): (string, string)
	local a, b = string.match(thread, "^(.-)|(.*)$")
	return a or thread, b or ""
end

--- `text` cut to the longest message, never inside a UTF-8 character.
function Guard.clip(text: string, max_chars: number?): string
	local stop = utf8.offset(text, (max_chars or Guard.MAX_TEXT) + 1)
	return if stop then string.sub(text, 1, stop - 1) else text
end

--- `text` cut to `max_bytes` bytes, never inside a UTF-8 character.
function Guard.clip_bytes(text: string, max_bytes: number): string
	if #text <= max_bytes then
		return text
	end
	local stop = max_bytes
	-- While the first byte cut off continues a character, that character goes too.
	while stop > 0 and bit32.band(string.byte(text, stop + 1), 0xC0) == 0x80 do
		stop -= 1
	end
	return string.sub(text, 1, stop)
end

--- The text a receiver reads. The first line marks it as a talk message and names the handle to answer to; an
--- agent's message then says who wrote and on which engine, the owner's what it is about.
function Guard.format(message: { from: string, engine: string?, text: string, about: string? }): string
	if message.engine == nil then
		local about = if message.about then ` (about your conversation with @{message.about})` else ""
		return `{Guard.MARK} Message from the owner, written in the Talk pane; answer in your reply.\nThe owner says{about}: {message.text}`
	end
	return `{Guard.MARK} Message from @{message.from}; to answer: agent_send to="{message.from}".\n@{message.from} ({message.engine}) says: {message.text}`
end

--- Whether a user message was delivered by Talk (and not typed by the owner).
function Guard.is_talk(text: string): boolean
	return string.sub(text, 1, #Guard.MARK) == Guard.MARK
end

return Guard
