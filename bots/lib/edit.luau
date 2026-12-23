--!strict
-- A text field a block edits from its `key` handler: Tern draws an `input` or an `editor` node, the block owns
-- the text and the caret. One line, or several (`multi`). The caret is a byte offset that always sits between
-- two characters. No `tern` here.

local Edit = {}

export type Edit = { text: string, cursor: number, multi: boolean }

--- What a field keeps of `text`: one line (line breaks and tabs become spaces) or several (line ends as "\n"),
--- without other control characters.
function Edit.clean(text: string, multi: boolean?): string
	if multi then
		local unix = string.gsub(text, "\r\n?", "\n")
		return (string.gsub(unix, "[%z\1-\8\11-\31\127]", ""))
	end
	local flat = string.gsub(text, "[\r\n\t]+", " ")
	return (string.gsub(flat, "%c", ""))
end

function Edit.new(text: string?, multi: boolean?): Edit
	local t = Edit.clean(text or "", multi)
	return { text = t, cursor = #t, multi = multi == true }
end

--- Replaces the whole text; the caret goes to its end.
function Edit.set(edit: Edit, text: string)
	edit.text = Edit.clean(text, edit.multi)
	edit.cursor = #edit.text
end

function Edit.blank(edit: Edit): boolean
	return string.match(edit.text, "^%s*$") ~= nil
end

-- The offset of the character before (`-1`) or after (`1`) byte offset `at`.
local function step(text: string, at: number, dir: number): number
	local i = at + dir
	-- Continuation bytes (10xxxxxx) are inside a character.
	while i > 0 and i < #text and bit32.band(string.byte(text, i + 1), 0xC0) == 0x80 do
		i += dir
	end
	return math.clamp(i, 0, #text)
end

-- Where the line holding byte offset `at` starts and ends (offsets around it, without its line break).
local function line_of(text: string, at: number): (number, number)
	local from = at
	while from > 0 and string.byte(text, from) ~= 10 do
		from -= 1
	end
	local to = string.find(text, "\n", at + 1, true)
	return from, if to then to - 1 else #text
end

-- Characters between two byte offsets.
local function chars(text: string, from: number, to: number): number
	return utf8.len(string.sub(text, from + 1, to)) or (to - from)
end

-- The offset `count` characters into the line that starts at `from` and ends at `to`.
local function column(text: string, from: number, to: number, count: number): number
	local at = from
	while count > 0 and at < to do
		at = step(text, at, 1)
		count -= 1
	end
	return math.min(at, to)
end

function Edit.insert(edit: Edit, text: string)
	local t = Edit.clean(text, edit.multi)
	edit.text = string.sub(edit.text, 1, edit.cursor) .. t .. string.sub(edit.text, edit.cursor + 1)
	edit.cursor += #t
end

-- The start of the word before the caret: what Ctrl+Backspace takes.
local function word_start(text: string, at: number): number
	local i = at
	while i > 0 and string.match(string.sub(text, i, i), "%s") do
		i -= 1
	end
	while i > 0 and not string.match(string.sub(text, i, i), "%s") do
		i -= 1
	end
	return i
end

--- Applies an editing key. True when the key was an editing key (whether or not it changed anything). A
--- field of several lines takes `enter` with `newline` set (the caller decides which Enter breaks the line),
--- and moves between its lines with up and down; `word` makes backspace take a word.
function Edit.key(edit: Edit, name: string, text: string?, newline: boolean?, word: boolean?): boolean
	local t = edit.text
	if name == "paste" then
		Edit.insert(edit, text or "")
	elseif name == "enter" then
		if not (edit.multi and newline) then
			return false
		end
		Edit.insert(edit, "\n")
	elseif name == "backspace" then
		local from = if word then word_start(t, edit.cursor) else step(t, edit.cursor, -1)
		edit.text = string.sub(t, 1, from) .. string.sub(t, edit.cursor + 1)
		edit.cursor = from
	elseif name == "delete" then
		local to = step(t, edit.cursor, 1)
		edit.text = string.sub(t, 1, edit.cursor) .. string.sub(t, to + 1)
	elseif name == "left" then
		edit.cursor = step(t, edit.cursor, -1)
	elseif name == "right" then
		edit.cursor = step(t, edit.cursor, 1)
	elseif name == "home" then
		edit.cursor = if edit.multi then (line_of(t, edit.cursor)) else 0
	elseif name == "end" then
		edit.cursor = if edit.multi then select(2, line_of(t, edit.cursor)) else #t
	elseif edit.multi and (name == "up" or name == "down") then
		local from, to = line_of(t, edit.cursor)
		local col = chars(t, from, edit.cursor)
		if name == "up" then
			if from == 0 then
				edit.cursor = 0
			else
				local above_from, above_to = line_of(t, from - 1)
				edit.cursor = column(t, above_from, above_to, col)
			end
		elseif to >= #t then
			edit.cursor = #t
		else
			local below_from, below_to = line_of(t, to + 1)
			edit.cursor = column(t, below_from, below_to, col)
		end
	elseif text ~= nil and text ~= "" and name ~= "tab" and name ~= "escape" then
		Edit.insert(edit, text)
	else
		return false
	end
	return true
end

--- The caret as an `input` or `editor` node wants it: in UTF-16 code units.
function Edit.caret(edit: Edit): number
	local units = 0
	local head = string.sub(edit.text, 1, edit.cursor)
	if not utf8.len(head) then
		return edit.cursor
	end
	for _, code in utf8.codes(head) do
		units += if code > 0xFFFF then 2 else 1
	end
	return units
end

return Edit
