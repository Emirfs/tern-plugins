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

-- A text of several lines: the chat's composer
do
	local draft = Line.new("", true)
	Line.key(draft, "paste", "first\r\nsecond line\n\tthird")
	check.eq(draft.text, "first\nsecond line\n  third", "pasted lines stay lines; a tab becomes spaces")
	check.eq(Line.key(draft, "up", nil), true, "up moves to the line above")
	check.eq(draft.cursor, #"first\nsecond ", "keeping its column")
	Line.key(draft, "home", nil)
	check.eq(draft.cursor, #"first\n", "home is the start of this line")
	Line.key(draft, "end", nil)
	check.eq(draft.cursor, #"first\nsecond line", "end is the end of this line")
	Line.key(draft, "up", nil)
	check.eq(draft.cursor, #"first", "a shorter line above: its end")
	check.eq(Line.key(draft, "up", nil), false, "up on the first line is no editing key: the pane moves on")
	Line.key(draft, "down", nil)
	Line.key(draft, "down", nil)
	check.eq(Line.key(draft, "down", nil), false, "nor is down on the last")
	Line.insert(draft, "\n")
	check.eq(draft.text, "first\nsecond line\n  thi\nrd", "a line break goes in at the caret")

	local wide = Line.new("ışık\nab", true)
	Line.key(wide, "up", nil)
	check.eq(string.sub(wide.text, 1, wide.cursor), "ış", "a column counts characters, not bytes")

	Line.set(wide, "new")
	check.same({ wide.text, wide.cursor }, { "new", 3 }, "set replaces the text and puts the caret at its end")
	local one = Line.new("a")
	Line.insert(one, "b\nc")
	check.eq(one.text, "ab c", "one line stays one line")
	check.eq(Line.key(one, "enter", "\r"), false, "a control character is never typed in")
	check.eq(Line.key(one, "up", nil), false, "one line has no line above")
end
