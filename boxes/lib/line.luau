--!strict
-- Text a block edits from its `key` handler: Tern draws an `input` (one line) or an `editor` (several) and
-- the block owns the text and the caret. The caret is a byte offset that always sits between two characters.

local Line = {}

export type Line = { text: string, cursor: number, multi: boolean? }

--- One line unless `multi`: line breaks and tabs become spaces, other control characters go. A text of
--- several lines keeps its line breaks.
local function clean(text: string, multi: boolean?): string
	if multi then
		local unix = string.gsub(text, "\r\n?", "\n")
		local spaced = string.gsub(unix, "\t", "  ")
		return (string.gsub(spaced, "[%z\1-\9\11-\31\127]", ""))
	end
	local flat = string.gsub(text, "[\r\n\t]+", " ")
	return (string.gsub(flat, "%c", ""))
end

function Line.clean(text: string): string
	return clean(text, false)
end

function Line.new(text: string?, multi: boolean?): Line
	local t = clean(text or "", multi)
	return { text = t, cursor = #t, multi = multi }
end

--- Replaces the whole text; the caret goes to its end.
function Line.set(line: Line, text: string)
	line.text = clean(text, line.multi)
	line.cursor = #line.text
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
	local t = clean(text, line.multi)
	line.text = string.sub(line.text, 1, line.cursor) .. t .. string.sub(line.text, line.cursor + 1)
	line.cursor += #t
end

-- Where the caret's line starts and ends (byte offsets, the end before its line break).
local function bounds(line: Line): (number, number)
	local from = line.cursor
	while from > 0 and string.byte(line.text, from) ~= 10 do
		from -= 1
	end
	local to = string.find(line.text, "\n", line.cursor + 1, true)
	return from, if to then to - 1 else #line.text
end

-- Moves the caret a line up or down, keeping its column; false on the first or last line.
local function vertical(line: Line, dir: number): boolean
	local from, to = bounds(line)
	local column = utf8.len(string.sub(line.text, from + 1, line.cursor)) or (line.cursor - from)
	local start: number, stop: number
	if dir < 0 then
		if from == 0 then
			return false
		end
		stop = from - 1
		start = stop
		while start > 0 and string.byte(line.text, start) ~= 10 do
			start -= 1
		end
	else
		if to >= #line.text then
			return false
		end
		start = to + 1
		local nl = string.find(line.text, "\n", start + 1, true)
		stop = if nl then nl - 1 else #line.text
	end
	local at = start
	for _ = 1, column do
		if at >= stop then
			break
		end
		at = step(line.text, at, 1)
	end
	line.cursor = math.min(at, stop)
	return true
end

--- Applies an editing key. True when the key was an editing key (whether or not it changed anything).
--- In a text of several lines, up and down move between its lines and are no editing key on its first
--- and last line.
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
		line.cursor = if line.multi then (bounds(line)) else 0
	elseif name == "end" then
		line.cursor = if line.multi then select(2, bounds(line)) else #line.text
	elseif line.multi and (name == "up" or name == "down") then
		return vertical(line, if name == "up" then -1 else 1)
	elseif text ~= nil and text ~= "" and not string.find(text, "^%c") then
		Line.insert(line, text)
	else
		return false
	end
	return true
end

--- The caret as an `input` or `editor` node wants it: in UTF-16 code units.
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
