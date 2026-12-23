--!strict
-- Text a block edits from its `key` handler: Tern draws an `input` or `editor` node, the block owns the text and
-- the caret. One line (a filter) or several (a comment). The caret is a byte offset that always sits between
-- two characters.

local Field = {}

export type Field = { text: string, cursor: number, lines: boolean }

--- What may be in the text: line breaks only in a field of several lines, no other control characters.
function Field.clean(text: string, lines: boolean): string
	local flat = string.gsub(text, "\r\n?", "\n")
	flat = string.gsub(flat, "\t", "    ")
	if not lines then
		flat = string.gsub(flat, "\n+", " ")
	end
	return (string.gsub(flat, "[%z\1-\9\11-\31\127]", ""))
end

function Field.new(text: string?, lines: boolean?): Field
	local several = lines == true
	local t = Field.clean(text or "", several)
	return { text = t, cursor = #t, lines = several }
end

function Field.clear(field: Field)
	field.text = ""
	field.cursor = 0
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

-- Where the line holding byte offset `at` starts and ends (the offset before its line break).
local function line(text: string, at: number): (number, number)
	local from = at
	while from > 0 and string.byte(text, from) ~= 10 do
		from -= 1
	end
	local to = string.find(text, "\n", at + 1, true)
	return from, if to then to - 1 else #text
end

-- Characters between two offsets of one line.
local function width(text: string, from: number, to: number): number
	return utf8.len(string.sub(text, from + 1, to)) or (to - from)
end

-- The offset `chars` characters into the line from `from` to `to`, or its end when it is shorter.
local function column(text: string, from: number, to: number, chars: number): number
	local at = from
	for _ = 1, chars do
		if at >= to then
			break
		end
		at = step(text, at, 1)
	end
	return math.min(at, to)
end

function Field.insert(field: Field, text: string)
	local t = Field.clean(text, field.lines)
	field.text = string.sub(field.text, 1, field.cursor) .. t .. string.sub(field.text, field.cursor + 1)
	field.cursor += #t
end

--- Applies an editing key. True when the key was an editing key (whether or not it changed anything). Enter is
--- the caller's: it sends, or it calls `Field.insert(field, "\n")`.
function Field.key(field: Field, name: string, text: string?): boolean
	if name == "paste" then
		Field.insert(field, text or "")
	elseif name == "backspace" then
		local from = step(field.text, field.cursor, -1)
		field.text = string.sub(field.text, 1, from) .. string.sub(field.text, field.cursor + 1)
		field.cursor = from
	elseif name == "delete" then
		local to = step(field.text, field.cursor, 1)
		field.text = string.sub(field.text, 1, field.cursor) .. string.sub(field.text, to + 1)
	elseif name == "left" then
		field.cursor = step(field.text, field.cursor, -1)
	elseif name == "right" then
		field.cursor = step(field.text, field.cursor, 1)
	elseif name == "home" then
		field.cursor = (line(field.text, field.cursor))
	elseif name == "end" then
		local _, to = line(field.text, field.cursor)
		field.cursor = to
	elseif field.lines and (name == "up" or name == "down") then
		local from, to = line(field.text, field.cursor)
		local chars = width(field.text, from, field.cursor)
		if name == "up" and from > 0 then
			local above, last = line(field.text, from - 1)
			field.cursor = column(field.text, above, last, chars)
		elseif name == "down" and to < #field.text then
			local below, last = line(field.text, to + 1)
			field.cursor = column(field.text, below, last, chars)
		end
	elseif text ~= nil and text ~= "" and name ~= "enter" and name ~= "tab" and name ~= "escape" then
		Field.insert(field, text)
	else
		return false
	end
	return true
end

--- The caret as an `input` or `editor` node wants it: in UTF-16 code units.
function Field.caret(field: Field): number
	local units = 0
	local head = string.sub(field.text, 1, field.cursor)
	if not utf8.len(head) then
		return field.cursor
	end
	for _, code in utf8.codes(head) do
		units += if code > 0xFFFF then 2 else 1
	end
	return units
end

--- The text without spaces and line breaks around it.
function Field.value(field: Field): string
	return (string.match(field.text, "^%s*(.-)%s*$")) or ""
end

return Field
