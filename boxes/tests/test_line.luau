--!strict
-- lib/line: the one line of text a pane edits itself.
local check = require("./check")
local Line = require("../lib/line")

-- Typing, moving and deleting
do
	local line = Line.new()
	for _, char in { "G", "P", "I", "O" } do
		Line.key(line, string.lower(char), char)
	end
	Line.key(line, "space", " ")
	Line.key(line, "paste", "LIST")
	check.eq(line.text, "GPIO LIST", "typed and pasted text")
	check.eq(line.cursor, 9, "the caret follows")

	Line.key(line, "home", nil)
	Line.key(line, "delete", nil)
	check.eq(line.text, "PIO LIST", "delete removes the character after the caret")
	Line.key(line, "end", nil)
	Line.key(line, "left", nil)
	Line.key(line, "backspace", nil)
	check.eq(line.text, "PIO LIT", "backspace removes the character before the caret")
	Line.key(line, "x", "x")
	check.eq(line.text, "PIO LIxT", "typing inserts at the caret")
	check.eq(Line.key(line, "f5", nil), false, "a key that types nothing is not an editing key")
end

-- A pasted block stays one line
do
	local line = Line.new()
	Line.key(line, "paste", "STM RF STATUS\r\nSTM BUS STATUS\n")
	check.eq(line.text, "STM RF STATUS STM BUS STATUS ", "line breaks become spaces: one command line")
end

-- Characters longer than a byte are one step, and the caret is counted as the input node wants it
do
	local line = Line.new("Işık")
	check.eq(line.cursor, #"Işık", "the caret starts at the end")
	check.eq(Line.caret(line), 4, "four characters, four UTF-16 units")
	Line.key(line, "backspace", nil)
	Line.key(line, "backspace", nil)
	check.eq(line.text, "Iş", "backspace removes whole characters")
	Line.key(line, "left", nil)
	check.eq(Line.caret(line), 1, "left steps over a two-byte character")
	Line.key(line, "delete", nil)
	check.eq(line.text, "I", "delete removes a whole character")

	local wide = Line.new("a😀")
	check.eq(Line.caret(wide), 3, "a character outside the basic plane counts two units")
end
