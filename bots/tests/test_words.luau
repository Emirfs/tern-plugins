--!strict
-- The pieces without Tern: a routine as a sentence and as a form, the conversation and activity files, the
-- text field and the form a block edits from its key handler.
local serde = require("@lune/serde")

local check = require("./check")
local Def = require("../lib/def")
local Edit = require("../lib/edit")
local Form = require("../lib/form")
local Log = require("../lib/log")
local Routine = require("../lib/routine")
local Text = require("../lib/text")

local function no_problem(): string?
	return nil
end

local function routine(item: { [string]: any }): Def.Routine
	item.id = item.id or "r1"
	local valid, problem = Def.routine(item, "routine", no_problem)
	if not valid then
		error(problem)
	end
	return valid
end

---------------------------------------------------------------------------
-- Routines as sentences

check.eq(
	Routine.sentence(routine({ what = "Write the morning summary of open reviews", at = "weekdays 09:00" })),
	"Weekdays at 09:00: Write the morning summary of open reviews.",
	"a routine at a time reads as when and what"
)
check.eq(
	Routine.sentence(routine({ what = "Fix the build and push.", when = { command = "gh pr checks 128", every_minutes = 15 } })),
	"When `gh pr checks 128` reports something (looked at every 15 minutes): Fix the build and push.",
	"a routine on a check names the command and how often it looks"
)
check.eq(
	Routine.sentence(routine({ what = "Tell me the result", when = { command = "./ci.sh", every_minutes = 1 }, does = "tell", ["until"] = "the checks are green" })),
	"When `./ci.sh` reports something (looked at every minute): Tell me the result. Only tells you. Until: the checks are green.",
	"one that only tells, until an outcome, says both"
)
check.eq(
	Routine.sentence(routine({ when = { command = "./news.sh", every_minutes = 120 } })),
	"When `./news.sh` reports something (looked at every 2 hours): Acts on what it printed.",
	"a check without an instruction acts on what it printed"
)
check.eq(
	Routine.sentence(routine({ at = "every 15 minutes" })),
	"Every 15 minutes: Looks over its job and acts where something needs it.",
	"a time without an instruction looks over the job"
)
check.eq(
	Routine.sentence(routine({ what = "Is the\n  release out?", at = "daily 18:30" })),
	"Every day at 18:30: Is the release out?",
	"an instruction of several lines is one line of the sentence, and keeps its own ending"
)
check.eq(Routine.interval(1), "minute", "every minute")
check.eq(Routine.interval(90), "90 minutes", "ninety minutes are no hours")
check.eq(Routine.interval(1440), "day", "every day")
check.eq(Routine.interval(2880), "2 days", "every two days")

-- The form's four answers make the routine, and a routine fills the form it came from.
do
	local form = Routine.form(nil)
	check.eq(form.starts, "time", "a new routine starts at a time")
	form.what = "  Check the build.  "
	form.at = "weekdays 09:00"
	local item = Routine.from_form(form, "r3", false, no_problem)
	check.same(item, { id = "r3", what = "Check the build.", at = "weekdays 09:00", does = "act" }, "what, at a time, acts, until stopped")

	form.starts, form.command, form.every, form.quiet = "check", " gh pr checks 128 ", "30", "^ok"
	form.does, form.ends, form.outcome = "tell", "outcome", "the pull request is merged"
	item = Routine.from_form(form, "r3", true, no_problem)
	check.same(item, {
		id = "r3",
		what = "Check the build.",
		when = { command = "gh pr checks 128", every_minutes = 30, quiet = "^ok" },
		does = "tell",
		["until"] = "the pull request is merged",
		paused = true,
	}, "on a check, only telling, until an outcome, still paused")
	local made = routine(item :: any)
	check.same(Routine.form(made), {
		what = "Check the build.",
		starts = "check",
		at = "weekdays 09:00",
		command = "gh pr checks 128",
		every = "30",
		quiet = "^ok",
		does = "tell",
		ends = "outcome",
		outcome = "the pull request is merged",
	}, "a routine fills the form it came from")

	local function refused(change: (Routine.Form) -> ()): (string?, string?)
		local wrong = Routine.form(nil)
		wrong.what = "Do it."
		change(wrong)
		local none, field, why = Routine.from_form(wrong, "r1", false, function(spec: string): string?
			return if spec == "whenever" then "This is no time." else nil
		end)
		check.eq(none, nil, "a form that is wrong makes no routine")
		return field, why
	end
	check.eq((refused(function(f) f.at = "whenever" end)), "at", "a time that is none is the time's problem")
	check.eq(select(2, refused(function(f) f.at = "whenever" end)), "This is no time.", "in the grammar's words")
	check.eq((refused(function(f) f.at = " " end)), "at", "so is no time at all")
	check.eq((refused(function(f) f.what = "" end)), "what", "a time needs something to do")
	check.eq((refused(function(f) f.starts = "check" end)), "command", "a check needs its command")
	check.eq((refused(function(f) f.starts, f.command, f.every = "check", "x", "0" end)), "every", "and an interval")
	check.eq((refused(function(f) f.starts, f.command, f.every = "check", "x", "1.5" end)), "every", "of whole minutes")
	check.eq((refused(function(f) f.ends = "outcome" end)), "outcome", "an outcome has to be said")
end

-- What a routine's wake tells the bot beyond its instruction.
do
	local telling = routine({ id = "r7", what = "Say what changed.", when = { command = "./x", every_minutes = 5 }, does = "tell", ["until"] = "the branch is merged." })
	local wake = Text.check_wake("./x", "3 new commits", telling)
	check.truthy(string.find(wake, "[Periodic check] Your check command found something. Say what changed.", 1, true), "a check's wake carries its routine's instruction")
	check.truthy(string.find(wake, "Only tell the owner what you found (tell); change nothing.", 1, true), "that it only tells")
	check.truthy(string.find(wake, "This routine (r7) ends once this is reached: the branch is merged.", 1, true), "and what ends it, with its id")
	check.truthy(string.find(wake, "Its check (`./x`) printed:\n3 new commits", 1, true), "before what the command printed")
	check.eq(
		Text.check_wake("./x", "news"),
		"[Periodic check] Your check command found something. Act on what it printed; say only what is new.\n\nIts check (`./x`) printed:\nnews",
		"without a routine it reads as it always did"
	)
	check.eq(Text.schedule_wake("daily 09:00", "Go.", routine({ what = "Go.", at = "daily 09:00" })), "[Routine] Go.", "a plain routine adds nothing")
	check.eq(
		Text.answer_wake("Revert it?", "Leave it"),
		"[Answer from the owner] You asked: Revert it?\nThe owner answers: Leave it",
		"an answer reaches the bot with its question"
	)
	check.eq(Text.span(7200), "2 h", "two hours are two hours")
	check.eq(Text.span(7260), "2 h 1 min", "and a minute more says so")
end

---------------------------------------------------------------------------
-- The conversation and activity files

do
	local function encode(value: any): string
		return serde.encode("json", value)
	end
	local function decode(text: string): any
		return serde.decode("json", text)
	end
	local entries: { Log.Entry } = {}
	Log.add(entries, { at = 100, kind = "owner", text = "Is the build green?" }, 5)
	Log.add(entries, { at = 160, kind = "ask", id = "a1", text = "Which branch?", choices = { "main", "release" } }, 5)
	Log.add(entries, { at = 170, kind = "ask", id = "a2", text = "And when?" }, 5)
	local text = Log.encode(entries, encode)
	check.eq(#string.split(text, "\n"), 4, "one line per entry, the last one ended")
	check.same(Log.parse(text, decode), entries, "a file reads back as it was written")

	local open = Log.open_asks(entries)
	check.eq(#open, 2, "two questions wait")
	check.eq(open[1].id, "a1", "the oldest first")
	Log.add(entries, { at = 200, kind = "answer", ask = "a1", text = "main" }, 5)
	check.eq(#Log.open_asks(entries), 1, "an answered question no longer waits")
	check.eq(Log.open_asks(entries)[1].id, "a2", "the other one still does")
	local answer = Log.answer_to(entries, "a1")
	check.eq(answer and answer.text, "main", "the answer is found by its question")
	check.eq(Log.answer_to(entries, "a2"), nil, "and none where none was given")

	Log.add(entries, { at = 210, kind = "wake", trigger = "schedule", text = "Weekdays at 09:00: Go." }, 5)
	Log.add(entries, { at = 220, kind = "bot", via = "tell", text = "Green." }, 5)
	check.eq(#entries, 5, "the file keeps its newest entries only")
	check.eq(entries[1].id, "a1", "the oldest one went")
	local last = Log.last_words(entries)
	check.eq(last and last.text, "Green.", "the last words are what a side said, not a marker")

	local torn = '{"at": 1, "kind": "owner", "text": "whole"}\n{"at": 2, "kind": "bot", "te\n\nnot json\n{"kind": "bot", "text": "no time"}\n{"at": 3, "kind": "ask", "id": "q", "text": "ok", "choices": ["a", 7, ""]}\n'
	local read = Log.parse(torn, decode)
	check.eq(#read, 2, "a line that is no entry is left out; the rest reads")
	check.same(read[2].choices, { "a" }, "choices that are no text are dropped")
	check.eq(Log.encode({}, encode), "", "no entries, an empty file")
end

---------------------------------------------------------------------------
-- A text field

do
	local line = Edit.new("héllo")
	check.eq(line.cursor, 6, "the caret starts at the end, in bytes")
	check.eq(Edit.caret(line), 5, "and is five UTF-16 units for the node")
	Edit.key(line, "left")
	Edit.key(line, "left")
	Edit.key(line, "left")
	Edit.key(line, "backspace")
	check.eq(line.text, "hllo", "backspace takes a whole character")
	Edit.key(line, "x", "x")
	check.eq(line.text, "hxllo", "typing goes in at the caret")
	Edit.key(line, "paste", "two\nlines\t")
	check.eq(line.text, "hxtwo lines llo", "a paste into one line is one line")
	check.eq(Edit.key(line, "enter", nil, true), false, "one line takes no Enter")
	check.eq(Edit.key(line, "tab", "\t"), false, "nor a Tab")
	check.eq(Edit.key(line, "f5"), false, "a key that types nothing is not the field's")
	Edit.key(line, "home")
	check.eq(line.cursor, 0, "home goes to the start")
	Edit.set(line, "a😀b")
	check.eq(Edit.caret(line), 4, "a character outside the basic plane counts two units")

	local area = Edit.new("one\ntwo\r\nthree", true)
	check.eq(area.text, "one\ntwo\nthree", "several lines keep their breaks, as line feeds")
	Edit.key(area, "up")
	check.eq(area.cursor, 7, "up goes to the same column of the line above, or its end")
	Edit.key(area, "up")
	check.eq(area.cursor, 3, "and again")
	Edit.key(area, "up")
	check.eq(area.cursor, 0, "up on the first line goes to the start")
	Edit.key(area, "down")
	check.eq(area.cursor, 4, "down keeps the column")
	Edit.key(area, "end")
	check.eq(area.cursor, 7, "end is the line's end")
	Edit.key(area, "enter", nil, true)
	check.eq(area.text, "one\ntwo\n\nthree", "Enter breaks the line when the caller says so")
	check.eq(Edit.key(area, "enter"), false, "and is the caller's otherwise")
	Edit.set(area, "fix the build")
	Edit.key(area, "backspace", nil, false, true)
	check.eq(area.text, "fix the ", "with a word asked for, backspace takes a word")
	Edit.key(area, "down")
	check.eq(area.cursor, #area.text, "down on the last line goes to the end")
	check.truthy(Edit.blank(Edit.new("  \n ", true)), "spaces alone are nothing to send")
end

---------------------------------------------------------------------------
-- A form

do
	local function key(name: string, mods: { [string]: boolean }?): any
		local k: any = { name = name, text = if #name == 1 then name else nil, ctrl = false, alt = false, shift = false, meta = false }
		for mod in mods or {} :: { [string]: boolean } do
			k[mod] = true
		end
		return k
	end
	local form: Form.Form = {
		kind = "routine",
		title = "New routine",
		submit = "Make",
		focus = "what",
		fields = {
			Form.area("what", "What", ""),
			Form.choice("starts", "Starts", "time", { { id = "time", label = "At a time" }, { id = "check", label = "On a check" } }),
			Form.line("at", "When", "daily 09:00", { only = { field = "starts", is = "time" } }),
			Form.line("command", "Command", "", { only = { field = "starts", is = "check" } }),
		},
	}
	check.eq(#Form.shown(form), 3, "a field shows only while its choice says so")
	Form.key(form, key("g"))
	Form.key(form, key("o"))
	check.eq(Form.value(form, "what"), "go", "typing goes into the field with the keys")
	check.eq(Form.key(form, key("enter")), true, "Enter in a field of several lines breaks the line")
	check.eq(Form.value(form, "what"), "go\n", "there")
	Form.key(form, key("tab"))
	check.eq(form.focus, "starts", "Tab moves to the next field")
	form.error = { field = "at", text = "old" }
	Form.key(form, key("right"))
	check.eq(Form.value(form, "starts"), "check", "an arrow changes a choice")
	check.eq(form.error, nil, "and what was wrong before is taken back")
	Form.key(form, key("tab"))
	check.eq(form.focus, "command", "the next field is the one that shows now")
	Form.key(form, key("x"))
	check.eq(Form.key(form, key("enter")), "submit", "Enter in the last field sends the form")
	Form.key(form, key("tab"))
	check.eq(form.focus, "what", "Tab goes around")
	Form.key(form, key("tab", { shift = true }))
	check.eq(form.focus, "command", "and Shift+Tab back")
	check.eq(Form.key(form, key("enter", { ctrl = true })), "submit", "Ctrl+Enter sends from anywhere")
	check.eq(Form.key(form, key("escape")), "cancel", "Escape leaves")
	Form.pick(form, "starts", "time")
	check.eq(form.focus, "starts", "a click on a choice gives it the keys")
	check.eq(Form.value(form, "at"), "daily 09:00", "a field that was hidden kept its text")
	form.focus = "command"
	Form.key(form, key("z"))
	check.eq(form.focus, "what", "keys never go to a field that does not show")
	Form.focus_on(form, "command")
	check.eq(form.focus, "what", "nor does a click")
	check.eq(Form.key(form, key("f5")), false, "a key the form does not use is not its")
end
