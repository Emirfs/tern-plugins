--!strict
-- What a pane keeps and what the host half knows about a box beyond the helper's state: the shapes the
-- helper answers in, and the pane's own state. Types and the few rules about them; no `tern` here.

local Bot = require("./bot")
local Line = require("./line")
local View = require("./view")

local Model = {}

export type Device = View.Device
export type State = View.State

-- The views of a box, in the order of their tabs.
Model.VIEWS = { "status", "chat", "control", "protocols", "work", "files" }
Model.VIEW_TITLES = {
	status = "Status",
	chat = "Chat",
	control = "Control",
	protocols = "Protocols",
	work = "Work",
	files = "Files",
} :: { [string]: string }
-- The parts of the Work view: what the bot did, the notebook, and the journal from before the box had a bot.
Model.WORK = { "activity", "notes", "journal" }
Model.WORK_TITLES = { activity = "Activity", notes = "Notebook", journal = "Journal" } :: { [string]: string }
Model.WORK_FILES = { notes = "NOTES.md" } :: { [string]: string }

export type Card = View.Card
export type CardReport = Card & { markdown: string, file: string?, sheet: string?, json: string? }
export type HomeFile = {
	path: string,
	name: string,
	dir: boolean,
	size: number?,
	changedAt: string?,
	children: { HomeFile }?,
	more: number?,
}
export type Photo = { path: string, name: string, size: number, at: string }
export type Home = {
	path: string,
	journal: { string },
	documents: { { name: string, size: number, changedAt: string } },
	photos: { Photo },
	files: { HomeFile },
	cards: { Card },
}
export type JournalStep = { kind: string, time: string, name: string?, direction: string?, text: string, failed: string? }
export type JournalEntry = { time: string, trigger: string, prompt: string, steps: { JournalStep }, answer: string }
export type Journal = { days: { string }, day: string?, file: string?, entries: { JournalEntry }, truncated: boolean }
export type Document = { name: string, file: string, text: string, changedAt: string?, truncated: boolean }
export type Wire = { lines: { View.TrafficLine }, port: string? }
export type Signal = { hours: number, signal: { { at: string, value: number } }, drops: number }
export type FaultInfo = { title: string, hint: string, severity: string }
export type Port = { port: string, description: string?, esp: boolean, deviceId: string?, open: boolean }

-- Something read from the helper: on its way, there, or why not.
export type Loaded<T> = { value: T?, error: string?, loading: boolean, at: number? }

-- What is read about one box on top of the state; every pane shows the same.
export type BoxData = {
	home: Loaded<Home>,
	cards: { [string]: Loaded<CardReport> },
	-- By day; the newest day is asked for as "".
	journal: { [string]: Loaded<Journal> },
	docs: { [string]: Loaded<Document> },
	signal: Loaded<Signal>,
	wire: Loaded<Wire>,
	releases: Loaded<{ View.Release }>,
	-- The photos' pictures as blobs, by path.
	blobs: { [string]: string },
}

function Model.box_data(): BoxData
	local function none(): Loaded<any>
		return { loading = false }
	end
	return {
		home = none(),
		cards = {},
		journal = {},
		docs = {},
		signal = none(),
		wire = none(),
		releases = none(),
		blobs = {},
	}
end

-- A message written for a bot that the Bots plugin has not taken yet.
export type Sent = {
	id: string,
	box: string,
	handle: string,
	text: string,
	-- The question it answers.
	ask: string?,
	-- When it was written, in ms, and the wake file it is.
	at: number,
	file: string,
	-- Still there after a while: nobody took it.
	lost: boolean?,
}

-- A bot being made for a box: the request that waits for its answer, or why none was made.
export type Making = { at: number, request: string?, answer: string?, error: string? }

-- What the views show of a box's bot.
export type BotView = {
	-- Whether the Bots plugin's directory is there at all.
	there: boolean,
	bot: Bot.Entry?,
	-- Picked for the box by hand, instead of found by its folder; and working in another folder than the
	-- box's home.
	picked: boolean,
	elsewhere: boolean,
	-- How many bots the directory lists.
	listed: number,
	-- Its conversation, and whether its file was read yet.
	rows: { Bot.Row },
	read: boolean,
	-- What it did, newest first, and whether that file was read yet.
	acts: { Bot.Act },
	acts_read: boolean,
	sent: { Sent },
	making: Making?,
}

export type Notice = { level: "error" | "info", text: string }

-- A question before something changes a board or cannot be undone: nothing is sent until `go`.
export type Confirm = {
	box: string,
	title: string,
	-- Exactly what will be sent, line by line.
	lines: { string },
	note: string?,
	go: string,
	stay: string,
	danger: boolean,
	-- Whether the board must be online when it is confirmed.
	board: boolean,
	run: () -> (),
}

export type Field = {
	id: string,
	label: string,
	hint: string?,
	placeholder: string?,
	secret: boolean?,
	mono: boolean?,
	line: Line.Line,
	error: string?,
}
-- A small form over the pane: a few fields, Tab between them, Enter submits.
export type Form = {
	id: string,
	box: string?,
	title: string,
	note: string?,
	fields: { Field },
	at: number,
	go: string,
	submit: (values: { [string]: string }) -> (),
}

export type Choice = { id: string, label: string, detail: string?, icon: string?, value: any }
-- A list to take one from, over the pane.
export type Pick = {
	id: string,
	box: string?,
	title: string,
	note: string?,
	items: { Choice },
	at: number,
	loading: string?,
	empty: string?,
	choose: (choice: Choice) -> (),
}

export type MenuState = { id: string, active: string? }

export type Pane = {
	cx: BlockCx,
	selected: string?,
	-- A box to select once the state names it (a launch argument, `open(box)`).
	want: string?,
	-- Shows the selected box and nothing of the others: a pane opened beside another one.
	alone: boolean?,
	view: string,
	-- The text field that has the keys: "filter", "command", "find", "draft" or "form".
	focus: string?,
	-- The node the `focus` op last named, so it is sent again only when it changes.
	focused: string?,
	filter: Line.Line,
	-- The window that last sent this pane an event.
	window: string?,
	notice: Notice?,
	-- The call this pane waits for.
	busy: string?,
	confirm: Confirm?,
	form: Form?,
	pick: Pick?,
	-- A new box's key, shown this once.
	secret: { id: string, label: string, key: string }?,
	menu: MenuState?,
	-- Status: more events than the state carries.
	more: { box: string, events: { View.Event } }?,
	-- Chat: what is being written, per box.
	drafts: { [string]: Line.Line },
	-- Control.
	command: Line.Line,
	sent: { string },
	sent_at: number?,
	find: Line.Line,
	paused: { box: string, lines: { View.TrafficLine } }?,
	-- Protocols, Work, Files: what is picked there, per box.
	card: { [string]: string },
	work: string,
	day: { [string]: string },
	folders: { [string]: boolean },
	file: { [string]: string },
	photo: number,
}

--- The draft of the box's chat in this pane.
function Model.draft(pane: Pane, box: string): Line.Line
	local draft = pane.drafts[box]
	if not draft then
		draft = Line.new("", true)
		pane.drafts[box] = draft
	end
	return draft
end

--- The files of a home as the tree shows them now: one row per file or folder that is in sight, a folder's
--- children only while it is open.
function Model.rows(files: { HomeFile }, open: { [string]: boolean }, into: { HomeFile }?): { HomeFile }
	local out: { HomeFile } = into or {}
	for _, file in files do
		table.insert(out, file)
		if file.dir and file.children and open[file.path] then
			Model.rows(file.children, open, out)
		end
	end
	return out
end

--- The file at `path` in a home's list.
function Model.file(files: { HomeFile }, path: string): HomeFile?
	for _, file in files do
		if file.path == path then
			return file
		elseif file.children and string.sub(path, 1, #file.path + 1) == file.path .. "/" then
			return Model.file(file.children, path)
		end
	end
	return nil
end

--- The parts the Work view shows for a home: the journal only while the home has days of it.
function Model.work_shown(home: Home?): { string }
	local shown: { string } = {}
	for _, id in Model.WORK do
		if id ~= "journal" or (home ~= nil and #home.journal > 0) then
			table.insert(shown, id)
		end
	end
	return shown
end

return Model
