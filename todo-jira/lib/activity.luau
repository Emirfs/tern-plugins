--!strict
-- The activity view's words, without `tern`: one logged write to Jira as the backend's `activity` operation gives it.
local Activity = {}

export type Entry = {
	id: string,
	-- Local time, "YYYY-MM-DD HH:MM".
	when: string,
	key: string,
	-- comment | move | assign | edit
	kind: string,
	-- The comment, the status moved to, the new assignee, or the edited fields.
	text: string,
	-- "agent" (an MCP tool) or "you" (the board's Send to Jira and Fill).
	by: string,
	-- When it was taken back; "" while it stands.
	undone: string,
	-- What Undo would do; "" when it is undone or cannot be undone.
	back: string,
	-- Jira never answered the write: it may or may not be there. `sending`: it was logged a moment ago and may
	-- simply be on its way still.
	unconfirmed: boolean,
	sending: boolean?,
}

local WHAT_MAX = 120

-- The first line of `text`, cut at a character boundary.
local function first_line(text: string): string
	local line = string.match(text, "^%s*([^\r\n]*)") or ""
	local stop = utf8.offset(line, WHAT_MAX + 1)
	return if stop and stop <= #line then string.sub(line, 1, stop - 1) .. "…" else line
end

function Activity.what(entry: Entry): string
	if entry.kind == "comment" then
		return "Comment: " .. first_line(entry.text)
	elseif entry.kind == "move" then
		return "Moved to " .. entry.text
	elseif entry.kind == "assign" then
		return if entry.text == "nobody" then "Left unassigned" else "Assigned to " .. entry.text
	elseif entry.kind == "edit" then
		return "Edited " .. first_line(entry.text)
	end
	return first_line(entry.kind .. " " .. entry.text)
end

function Activity.who(entry: Entry): string
	return if entry.by == "agent" then "an agent" else "you"
end

function Activity.undoable(entry: Entry): boolean
	return entry.undone == "" and entry.back ~= "" and not entry.sending
end

-- The row's last column: empty while the write stands and can be taken back.
function Activity.state(entry: Entry): string
	if entry.undone ~= "" then
		return "undone " .. entry.undone
	elseif entry.sending then
		return "being sent"
	elseif entry.unconfirmed then
		return "unconfirmed: no reply from Jira"
	end
	return if entry.back == "" then "cannot be undone here" else ""
end

function Activity.find(entries: { Entry }, id: string?): Entry?
	for _, entry in entries do
		if entry.id == id then
			return entry
		end
	end
	return nil
end

-- The id `delta` rows from `current` in `ids`, staying inside the list; the first when `current` is not in it.
function Activity.step(ids: { string }, current: string?, delta: number): string?
	local at = table.find(ids, current :: any)
	if not at then
		return ids[1]
	end
	return ids[math.clamp(at + delta, 1, #ids)]
end

return Activity
