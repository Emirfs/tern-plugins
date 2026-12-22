--!strict
-- One line of text a block edits from its `key` handler: Tern draws an `input` node, the block owns
-- the text and the caret. The caret is a byte offset that always sits between two characters.

local Line = {}

export type Line = { text: string, cursor: number }

function Line.new(text: string?): Line
	local t = Line.clean(text or "")
	return { text = t, cursor = #t }
end

--- One line: line breaks and tabs become spaces, other control characters go.
function Line.clean(text: string): string
	local flat = string.gsub(text, "[\r\n\t]+", " ")
	return (string.gsub(flat, "%c", ""))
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

function Line.insert(line: Line, text: string)
	local t = Line.clean(text)
	line.text = string.sub(line.text, 1, line.cursor) .. t .. string.sub(line.text, line.cursor + 1)
	line.cursor += #t
end

--- Applies an editing key. True when the key was an editing key (whether or not it changed anything).
function Line.key(line: Line, name: string, text: string?): boolean
	if name == "paste" then
		Line.insert(line, text or "")
	elseif name == "backspace" then
		local from = step(line.text, line.cursor, -1)
		line.text = string.sub(line.text, 1, from) .. string.sub(line.text, line.cursor + 1)
		line.cursor = from
	elseif name == "delete" then
		local to = step(line.text, line.cursor, 1)
		line.text = string.sub(line.text, 1, line.cursor) .. string.sub(line.text, to + 1)
	elseif name == "left" then
		line.cursor = step(line.text, line.cursor, -1)
	elseif name == "right" then
		line.cursor = step(line.text, line.cursor, 1)
	elseif name == "home" then
		line.cursor = 0
	elseif name == "end" then
		line.cursor = #line.text
	elseif text ~= nil and text ~= "" then
		Line.insert(line, text)
	else
		return false
	end
	return true
end

--- The caret as an `input` node wants it: in UTF-16 code units.
function Line.caret(line: Line): number
	local units = 0
	local head = string.sub(line.text, 1, line.cursor)
	if not utf8.len(head) then
		return line.cursor
	end
	for _, code in utf8.codes(head) do
		units += if code > 0xFFFF then 2 else 1
	end
	return units
end

return Line
