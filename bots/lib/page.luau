--!strict
-- The Bots pane as nodes: the head row, Needs you, the roster, the selected bot and its six views, the
-- composer, the forms. Everything it shows comes in as a `Model` (what the host half knows, and what this
-- pane has open); the node builders come in as `ui` (Tern's `tern.ui`). No `tern` here, so the tests draw the
-- same page the pane does.
--
-- Node ids are fixed by the keys below, because fields are focused and events are read by id:
--   main.head, main.body.side.roster | main.body.strip, main.body.side.needs | main.body.needs,
--   main.body.detail.who, main.body.detail.tabs, main.body.detail.<view>, main.body.detail.composer,
--   layer.form.<field>.in

local Crew = require("./crew")
local Cron = require("./cron")
local Def = require("./def")
local Edit = require("./edit")
local Form = require("./form")
local Log = require("./log")
local Routine = require("./routine")
local Text = require("./text")

type Bot = Def.Bot
type Entry = Log.Entry

local Page = {}

Page.TABS = { "chat", "routines", "memory", "skills", "activity", "setup" }
-- The message box of the Chat view.
Page.COMPOSER_ID = "main.body.detail.composer"
-- The select that picks the bot in a pane that shows one alone.
Page.PICK_ID = "main.body.detail.who.actions.pick"
-- From this many columns on the roster stands beside the selected bot; under it, it folds to a strip.
Page.WIDE_COLS = 170
-- Under this many the bot's head leaves out its handle: three panes share a screen.
local SLIM_COLS = 100
-- Rows of a view that are drawn; the rest is counted.
local CHAT_SHOWN = 120
local ACTIVITY_SHOWN = 100
local LESSONS_SHOWN = 60
local NEEDS_SHOWN = 4

export type Notes = { lessons: { Text.Lesson }, recipes: { Text.Recipe } }
export type Confirm = { action: string, handle: string, target: string?, head: string, text: string, label: string }
export type Setup = { field: string, edit: Edit.Edit, error: string? }
export type Pane = {
	selected: string?,
	tab: string,
	-- Shows the selected bot and nothing of the others: a pane opened beside another one.
	alone: boolean?,
	-- The field with the keys outside a form: "composer", or nil.
	focus: string?,
	drafts: { [string]: Edit.Edit },
	form: Form.Form?,
	confirm: Confirm?,
	-- A recipe open as a document.
	recipe: { name: string, text: string }?,
	-- The picked row of a view, by view.
	picked: { [string]: string },
	-- The Setup field being changed.
	setup: Setup?,
}
export type Model = {
	ui: any,
	now: number,
	cols: number,
	rows: number,
	clock: Cron.Clock,
	state: Crew.State,
	order: { string },
	-- The bots that run, and the problem of each one that does not.
	bots: { [string]: Bot },
	problems: { [string]: string },
	-- What a bot whose definition does not validate calls itself, where its file still says.
	names: { [string]: string },
	chats: { [string]: { Entry } },
	activity: { [string]: { Entry } },
	notes: { [string]: Notes },
	-- The MCP servers a bot's agent has, by name; nil when its configuration is not one this plugin reads.
	tools: (bot: Bot) -> { string }?,
	-- Where a bot's files are.
	folder: (handle: string) -> string,
	pane: Pane,
}
export type Face = { word: string, tone: string, detail: string? }
export type Need = { kind: "ask" | "input" | "held" | "check", handle: string, text: string, at: number?, ask: Entry?, routine: string? }

local MONTHS = { "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" }

local function id(...: string): string
	return table.concat({ ... }, ".")
end

local function blank(text: string?): boolean
	return text == nil or string.match(text, "^%s*$") ~= nil
end

--- A moment as a transcript shows it: the time today, the day before it otherwise.
function Page.stamp(m: Model, at: number): string
	local f, today = m.clock.fields(at), m.clock.fields(m.now)
	local time = string.format("%02d:%02d", f.hour, f.min)
	if f.year == today.year and f.month == today.month and f.day == today.day then
		return time
	end
	return `{f.day} {MONTHS[f.month]} {time}`
end

local function clock_time(m: Model, at: number): string
	local f = m.clock.fields(at)
	return string.format("%02d:%02d", f.hour, f.min)
end

-- The day a moment is on, as the rule over a day of the conversation says it.
local function day_of(m: Model, at: number): string
	local f, today, yesterday = m.clock.fields(at), m.clock.fields(m.now), m.clock.fields(m.now - 86400)
	if f.year == today.year and f.month == today.month and f.day == today.day then
		return "Today"
	elseif f.year == yesterday.year and f.month == yesterday.month and f.day == yesterday.day then
		return "Yesterday"
	end
	return `{f.day} {MONTHS[f.month]}`
end

--- The bot that is shown: the one picked, else the first.
function Page.selected(m: Model): string?
	local picked = m.pane.selected
	if picked and table.find(m.order, picked) then
		return picked
	end
	return m.order[1]
end

function Page.name(m: Model, handle: string): string
	local bot = m.bots[handle]
	return if bot then bot.name else (m.names[handle] or handle)
end

-- What the bot does next on its own: "weekdays at 09:00", "a check in 12 min".
local function next_up(m: Model, bot: Bot): string?
	local bs = Crew.of(m.state, bot.handle)
	local at: number? = nil
	local words: string? = nil
	for i, check in bot.checks do
		local cs = bs.checks[i]
		if cs and not check.paused and (not at or cs.next < at) then
			at, words = cs.next, "a check " .. Text.until_(cs.next, m.now)
		end
	end
	for i, schedule in bot.schedules do
		local ss = bs.schedules[i]
		if ss and ss.next and not schedule.paused and (not at or ss.next < at) then
			local spec = Cron.parse(schedule.spec)
			at = ss.next
			words = if spec then string.lower(string.sub(spec.description, 1, 1)) .. string.sub(spec.description, 2) else schedule.spec
		end
	end
	return words
end

--- The bot's state in a word, the tone to show it in, and what goes with it (how long, what comes next).
function Page.face(m: Model, handle: string): Face
	local bot = m.bots[handle]
	if not bot then
		return { word = "Needs fixing", tone = "error", detail = m.problems[handle] }
	end
	local bs = Crew.of(m.state, handle)
	local held = Crew.held(m.state, handle, m.now)
	if held then
		return { word = "Could not start", tone = "error", detail = held }
	end
	local label = Crew.status(m.state, handle, bot, m.now, m.clock)
	if #Log.open_asks(m.chats[handle] or {}) > 0 then
		return { word = "Waiting on you", tone = "pending", detail = "it asked a question" }
	elseif bs.pane and bs.agent == "waiting_input" then
		return { word = "Waiting on you", tone = "pending", detail = "its agent waits for input in its pane" }
	elseif label == "working" then
		local since = if bs.turn then bs.turn.at elseif bs.out then bs.out.at else m.now
		return { word = "Working", tone = "accent", detail = Text.span(m.now - since) }
	elseif label == "waiting its turn" then
		return { word = "Waiting its turn", tone = "pending", detail = "two bots work already" }
	elseif label == "waiting for a window" then
		return { word = "Waiting for a window", tone = "warning", detail = "its wake needs an open Tern window" }
	elseif label == "checking" then
		return { word = "Checking", tone = "info" }
	elseif label == "off" then
		return { word = "Off", tone = "muted", detail = "only your messages reach it" }
	elseif label == "paused" then
		return { word = "Paused", tone = "muted", detail = if m.state.paused and not bot.paused then "everything is paused" else nil }
	end
	local coming = next_up(m, bot)
	if label == "outside hours" then
		return { word = "Idle", tone = "muted", detail = "outside its hours" }
	end
	return { word = "Idle", tone = "muted", detail = if coming then "next: " .. coming else nil }
end

--- What waits on the owner, most pressing first: questions, agents that wait for input, bots that could not
--- start, checks that keep failing.
function Page.needs(m: Model): { Need }
	local out: { Need } = {}
	for _, handle in m.order do
		for _, ask in Log.open_asks(m.chats[handle] or {}) do
			table.insert(out, { kind = "ask", handle = handle, text = ask.text, at = ask.at, ask = ask })
		end
	end
	for _, handle in m.order do
		local bot, bs = m.bots[handle], Crew.of(m.state, handle)
		if bot then
			local held = Crew.held(m.state, handle, m.now)
			if held then
				table.insert(out, { kind = "held", handle = handle, text = held })
			elseif bs.pane and bs.agent == "waiting_input" then
				table.insert(out, { kind = "input", handle = handle, text = "Its agent waits for input in its pane." })
			end
			for i, check in bot.checks do
				local cs = bs.checks[i]
				if cs and cs.failure and not check.paused then
					table.insert(out, { kind = "check", handle = handle, text = cs.failure, at = cs.at, routine = check.id })
				end
			end
		end
	end
	return out
end

--- The head row's meta: how many work and how many wait on the owner.
function Page.summary(m: Model): string
	local working, waiting = 0, 0
	for _, handle in m.order do
		local face = Page.face(m, handle)
		if face.word == "Working" then
			working += 1
		elseif face.tone == "error" or face.word == "Waiting on you" then
			waiting += 1
		end
	end
	if #m.order == 0 then
		return "teammates with a job"
	elseif working == 0 and waiting == 0 then
		return `{#m.order} {if #m.order == 1 then "bot" else "bots"} · nothing needs you`
	end
	local parts: { string } = {}
	if working > 0 then
		table.insert(parts, `{working} working`)
	end
	if waiting > 0 then
		table.insert(parts, `{waiting} waiting on you`)
	end
	return table.concat(parts, " · ")
end

--- The row of the view `tab` that is picked: the one the pane remembers while it is still there, else the
--- first of `ids`.
function Page.picked(m: Model, tab: string, ids: { string }): string?
	local picked = m.pane.picked[tab]
	if picked and table.find(ids, picked) then
		return picked
	end
	return ids[1]
end

function Page.routine_ids(bot: Bot): { string }
	local ids: { string } = {}
	for i, routine in bot.routines do
		ids[i] = routine.id
	end
	return ids
end

--- The lessons as the Memory view lists them: newest first.
function Page.lesson_ids(notes: Notes?): { string }
	local ids: { string } = {}
	local lessons = if notes then notes.lessons else {}
	for i = #lessons, math.max(1, #lessons - LESSONS_SHOWN + 1), -1 do
		table.insert(ids, lessons[i].id)
	end
	return ids
end

--- The recipes as the Skills view lists them: most used first.
function Page.recipes(notes: Notes?): { Text.Recipe }
	local recipes = table.clone(if notes then notes.recipes else {})
	table.sort(recipes, function(a: Text.Recipe, b: Text.Recipe): boolean
		if a.uses ~= b.uses then
			return a.uses > b.uses
		end
		return a.name < b.name
	end)
	return recipes
end

--- Things to write to a bot whose conversation is empty, drawn from its job and its routines.
function Page.suggestions(bot: Bot): { string }
	local out = { "Where does your job stand right now?" }
	for _, routine in bot.routines do
		if #out < 3 and not blank(routine.what) then
			table.insert(out, "Do this now: " .. Text.clip(routine.what, 80))
		end
	end
	table.insert(out, "What do you need from me to do your job?")
	return out
end

---------------------------------------------------------------------------
-- Small pieces

local function muted(ui: any, text: string, key: string?): any
	return ui.node("text", { key = key, spans = { ui.span(text, "muted") } })
end

--- What a bot's mark says: a name that ends in a number keeps it ("pump 2" is P2), so bots of one kind
--- differ; Tern makes the initials of any other.
function Page.mark(name: string): string
	local letter, number = string.match(name, "^%s*(%a).-(%d%d?)%s*$")
	return if letter and number then string.upper(letter) .. number else name
end

local function avatar(ui: any, m: Model, handle: string, size: string, key: string?): any
	local face = Page.face(m, handle)
	return ui.node("avatar", {
		key = key,
		variant = "square",
		text = Page.mark(Page.name(m, handle)),
		seed = handle,
		size = size,
		status = if face.tone == "muted" then nil else face.tone,
		title = `{Page.name(m, handle)} · {face.word}`,
	})
end

local function legend(ui: any, entries: { { any } }): any
	local spans: { any } = {}
	for _, entry in entries do
		for _, key in entry[1] :: { string } do
			table.insert(spans, ui.span(key, "key"))
		end
		table.insert(spans, ui.span(` {entry[2]}   `, "muted"))
	end
	return ui.node("text", { key = "keys", spans = spans })
end

---------------------------------------------------------------------------
-- The head row and Needs you

local function head(m: Model): any
	local ui = m.ui
	local right: { any } = {}
	if m.state.paused then
		table.insert(right, ui.node("badge", { key = "paused", text = "Everything is paused", tone = "warning" }))
	end
	if #m.order > 0 then
		table.insert(
			right,
			ui.node("button", {
				key = "pause-all",
				text = if m.state.paused then "Resume everything" else "Pause everything",
				variant = "quiet",
				icon = if m.state.paused then "play" else "pause",
				keys = { "shift", "p" },
				actions = { click = "pause-all" },
			})
		)
	end
	table.insert(
		right,
		ui.node("button", { key = "new", text = "New bot", icon = "plus", keys = { "n" }, actions = { click = "new-bot" } })
	)
	return ui.node("row", { key = "head", justify = "between", align = "center" }, {
		ui.node("text", { key = "title", spans = { ui.span("Bots", "title"), ui.span("   " .. Page.summary(m), "muted") } }),
		ui.node("row", { key = "end", gap = "sm", align = "center" }, right),
	})
end

-- A question as the `questions` kind draws it; `key` carries whose it is, so its events say so.
local function question(m: Model, handle: string, ask: Entry): any
	return m.ui.node("questions", {
		key = `q-{handle}-{ask.id or ""}`,
		variant = "inline",
		hint = "",
		items = { { id = ask.id or "ask", prompt = ask.text, choices = ask.choices or {} } },
	})
end

-- What each kind of need says after the bot's name, its icon and tone, and the button that settles it.
local NEEDS: { [string]: { head: string, icon: string, tone: string, button: string, act: string } } = {
	ask = { head = " asks", icon = "help", tone = "pending", button = "Answer", act = "answer" },
	input = { head = " waits for you in its pane", icon = "terminal", tone = "warning", button = "Open its pane", act = "go-to-pane" },
	held = { head = " could not start", icon = "warn", tone = "error", button = "Retry", act = "retry" },
	check = { head = "'s check is failing", icon = "warn", tone = "error", button = "Retry", act = "retry-check" },
}

-- What waits on the owner, an entry each: under the roster in a wide pane, over the bot in a narrow one, where
-- an entry is `slim`, one line. A question's choices are in its bot's conversation, which Answer opens.
local function needs(m: Model, list: { Need }, slim: boolean): any
	local ui = m.ui
	local entries: { any } = {
		ui.node("text", { key = "label", spans = { ui.span("Needs you", "strong"), ui.span(`  {#list}`, "muted") } }),
	}
	for i, need in list do
		if i > NEEDS_SHOWN then
			table.insert(entries, muted(ui, `…and {#list - NEEDS_SHOWN} more: pick the bot to see them.`, "more"))
			break
		end
		local kind = NEEDS[need.kind]
		local at = need.at
		local why = ui.span(Text.clip(need.text, 400), "muted")
		local entry: { any } = {
			ui.node("row", { key = "top", gap = "sm", align = "center" }, {
				ui.node("icon", { key = "ic", name = kind.icon, tone = kind.tone }),
				ui.node("text", {
					key = "head",
					grow = 1,
					basis = 0,
					truncate = if slim then "end" else nil,
					title = if slim then need.text else nil,
					spans = {
						ui.span(Page.name(m, need.handle), "strong"),
						ui.span(kind.head),
						if slim then ui.span("  ", "muted") else ui.span(if at then "  " .. Text.ago(at, m.now) else "", "muted"),
						if slim then why else ui.span(""),
					},
				}),
				ui.node("button", {
					key = "end",
					text = kind.button,
					size = "sm",
					actions = { click = `{kind.act}={need.handle}{if need.kind == "check" then "/" .. (need.routine or "") else ""}` },
				}),
			}),
		}
		if not slim then
			table.insert(entry, ui.node("text", { key = "why", lines = 2, title = need.text, spans = { why } }))
		end
		table.insert(entries, ui.node("col", { key = `n{i}`, gap = "xs", role = "bots.need" }, entry))
	end
	return ui.node("col", { key = "needs", gap = "sm", role = "bots.needs" }, entries)
end

---------------------------------------------------------------------------
-- The roster

-- What the list says under a bot's name: its role, else the last thing said in its conversation.
local function under_name(m: Model, handle: string): string
	local bot = m.bots[handle]
	if not bot then
		return m.problems[handle] or ""
	elseif bot.role ~= "" then
		return bot.role
	end
	local last = Log.last_words(m.chats[handle] or {})
	if not last then
		return "Nothing said yet"
	end
	local said = string.gsub(last.text, "[%*`#]", "")
	return (if last.kind == "owner" or last.kind == "answer" then "You: " else "") .. Text.clip(said, 120)
end

-- One bot of the roster beside the selected bot: its mark, its name and state, and a line about it.
local function roster_row(m: Model, handle: string, selected: boolean): any
	local ui = m.ui
	local face = Page.face(m, handle)
	local state = face.word
	if face.detail and (face.word == "Working" or face.word == "Idle") then
		state ..= " · " .. face.detail
	end
	return ui.node("row", { key = handle }, {
		ui.node("row", {
			key = "bot",
			gap = "sm",
			align = "center",
			grow = 1,
			basis = 0,
			role = "bots.bot",
			mark = if selected then "pick" else nil,
			actions = { click = "pick=" .. handle, menu = { { id = "beside=" .. handle, label = "Open beside", icon = "columns" } } },
		}, {
			avatar(ui, m, handle, "md", "mark"),
			ui.node("col", { key = "words", gap = "none", grow = 1, basis = 0 }, {
				ui.node("row", { key = "top", gap = "sm", justify = "between" }, {
					ui.node("text", { key = "name", truncate = "end", spans = { ui.span(Page.name(m, handle), "strong") } }),
					-- The state's colour is the dot on the bot's mark.
					ui.node("text", { key = "state", basis = "content", spans = { ui.span(state, "muted") } }),
				}),
				ui.node("text", { key = "role", truncate = "end", spans = { ui.span(under_name(m, handle), "muted") } }),
			}),
		}),
	})
end

-- The roster folded to a strip over the selected bot: marks and names.
local function strip(m: Model, selected: string?): any
	local ui = m.ui
	local chips: { any } = {}
	for _, handle in m.order do
		local face = Page.face(m, handle)
		table.insert(
			chips,
			ui.node("row", {
				key = handle,
				gap = "sm",
				align = "center",
				role = "bots.chip",
				mark = if handle == selected then "pick" else nil,
				actions = { click = "pick=" .. handle },
				title = `{Page.name(m, handle)}: {face.word}`,
			}, {
				avatar(ui, m, handle, "sm", "mark"),
				ui.node("text", {
					key = "name",
					spans = {
						ui.span(Page.name(m, handle), if handle == selected then "strong" else nil),
						ui.span("  " .. face.word, "muted"),
					},
				}),
			})
		)
	end
	return ui.node("row", { key = "strip", gap = "md", wrap = true, role = "bots.strip" }, chips)
end

-- The left column of a wide pane: the bots, and under them what waits on the owner.
local function side(m: Model, selected: string?, need_list: { Need }): any
	local rows: { any } = {}
	for _, handle in m.order do
		table.insert(rows, roster_row(m, handle, handle == selected))
	end
	local children: { any } = { m.ui.node("col", { key = "roster", gap = "xs" }, rows) }
	if #need_list > 0 then
		table.insert(children, needs(m, need_list, false))
	end
	return m.ui.node("scroll", {
		key = "side",
		gap = "lg",
		role = "bots.side",
		basis = "content",
		min = { w = "44ch" },
		max = { w = "44ch" },
	}, children)
end

---------------------------------------------------------------------------
-- The selected bot: who it is, and what the owner can do with it

local function who(m: Model, handle: string): any
	local ui = m.ui
	local bot = m.bots[handle]
	local bs = Crew.of(m.state, handle)
	local face = Page.face(m, handle)
	local words: { any } = {
		ui.node("row", { key = "top", gap = "sm", align = "center" }, {
			ui.node("text", {
				key = "name",
				truncate = "end",
				spans = { ui.span(Page.name(m, handle), "strong"), ui.span(if m.cols >= SLIM_COLS then `  @{handle}` else "", "muted") },
			}),
			ui.node("text", {
				key = "state",
				truncate = "end",
				spans = { ui.span(" ·  " .. face.word .. (if bot and face.detail then " · " .. face.detail else ""), "muted") },
			}),
		}),
	}
	if not bot or bot.role ~= "" then
		table.insert(
			words,
			ui.node("text", {
				key = "role",
				truncate = "end",
				spans = if bot
					then { ui.span(bot.role, "muted") }
					else { ui.span(m.problems[handle] or "Its definition does not validate.", "warning") },
			})
		)
	end
	local working = face.word == "Working"
	local actions: { any } = {}
	if m.pane.alone then
		-- No list here: the bot is picked where the other actions stand, and those are in the menu.
		local options: { any } = {}
		for _, each in m.order do
			table.insert(options, { value = each, label = Page.name(m, each), detail = Page.face(m, each).word })
		end
		table.insert(actions, ui.node("select", { key = "pick", variant = "field", value = handle, options = options, title = "Pick a bot (↑ ↓)" }))
	elseif bot then
		if working and bs.pane then
			table.insert(
				actions,
				ui.node("button", { key = "stop", text = "Stop", icon = "stop", keys = { "s" }, actions = { click = "stop" } })
			)
		else
			table.insert(
				actions,
				ui.node("button", {
					key = "wake",
					text = "Wake now",
					icon = "bolt",
					keys = { "w" },
					disabled = if working then "It is working already." else false,
					actions = { click = "wake" },
				})
			)
		end
		table.insert(
			actions,
			ui.node("button", {
				key = "pause",
				text = if bot.paused then "Resume" else "Pause",
				variant = "quiet",
				on = bot.paused,
				keys = { "p" },
				actions = { click = "toggle-pause" },
			})
		)
		table.insert(
			actions,
			ui.node("button", {
				key = "beside",
				text = if m.cols >= Page.WIDE_COLS then "Open beside" else "",
				variant = "quiet",
				icon = "columns",
				keys = { "v" },
				title = "Open this bot alone in a pane beside this one",
				actions = { click = "beside" },
			})
		)
	end
	local more: { any } = {}
	if bot and m.pane.alone then
		table.insert(more, { id = "wake", label = "Wake now", icon = "bolt", keys = { "w" }, disabled = if working then "It is working already." else false })
		table.insert(more, { id = "toggle-pause", label = if bot.paused then "Resume" else "Pause", icon = if bot.paused then "play" else "pause", keys = { "p" } })
		table.insert(more, { id = "show-all", label = "Show every bot here", icon = "users" })
		table.insert(more, "-")
	end
	if bot then
		table.insert(more, { id = "run-routines", label = "Run its checks now", icon = "repeat", keys = { "c" } })
		table.insert(more, { id = "go-to-pane", label = "Open its pane", icon = "terminal", keys = { "g" }, disabled = if bs.pane then false else "Its agent starts with its next wake." })
		table.insert(more, { id = "open-folder", label = "Open its folder", icon = "folder", keys = { "f" } })
	end
	table.insert(more, { id = "open-definition", label = "Open its definition", icon = "braces", keys = { "e" } })
	if bot then
		table.insert(more, "-")
		table.insert(more, { id = "toggle-power", label = if bot.enabled then "Turn off" else "Turn on", icon = "power", keys = { "o" } })
	end
	table.insert(more, { id = "delete", label = "Delete…", icon = "trash", danger = true })
	table.insert(actions, ui.node("menu", { key = "more", title = "More", align = "end", items = more }))
	return ui.node("row", { key = "who", gap = "md", justify = "between", align = "center" }, {
		ui.node("row", { key = "id", gap = "md", align = "center", grow = 1, basis = 0 }, {
			avatar(ui, m, handle, "lg", "mark"),
			ui.node("col", { key = "words", gap = "none", grow = 1, basis = 0 }, words),
		}),
		ui.node("row", { key = "actions", gap = "sm", align = "center", basis = "content" }, actions),
	})
end

local function tabs(m: Model, handle: string): any
	local ui = m.ui
	local bot = m.bots[handle]
	local notes = m.notes[handle]
	local function count(n: number): string?
		return if n > 0 then tostring(n) else nil
	end
	return ui.node("tabs", {
		key = "tabs",
		active = m.pane.tab,
		items = {
			{ id = "chat", label = "Chat" },
			{ id = "routines", label = "Routines", badge = count(if bot then #bot.routines else 0) },
			{ id = "memory", label = "Memory", badge = count(if notes then #notes.lessons else 0) },
			{ id = "skills", label = "Skills", badge = count(if notes then #notes.recipes else 0) },
			{ id = "activity", label = "Activity" },
			{ id = "setup", label = "Setup" },
		},
	})
end

---------------------------------------------------------------------------
-- Chat

local function working(m: Model, handle: string): { any }
	local ui = m.ui
	local bs = Crew.of(m.state, handle)
	local face = Page.face(m, handle)
	local out: { any } = {
		ui.node("row", { key = "working", gap = "md", align = "center" }, {
			ui.node("spinner", {
				key = "spin",
				style = "dots",
				tone = "accent",
				label = { ui.span(`{Page.name(m, handle)} is working`), ui.span(" · " .. (face.detail or ""), "muted") },
			}),
			ui.node("button", {
				key = "stop",
				text = "Stop",
				size = "sm",
				icon = "stop",
				keys = { "s" },
				disabled = if bs.pane then false else "Its pane is not in an open window.",
				actions = { click = "stop" },
			}),
		}),
	}
	local tail = bs.tail
	if tail and #tail > 0 then
		local lines: { any } = {}
		for i, step in tail do
			table.insert(lines, {
				id = `s{i}`,
				icon = "terminal",
				title = step.title,
				target = step.target,
				status = if i == #tail then "running" else "done",
			})
		end
		table.insert(out, ui.node("trace", { key = "tail", lines = lines }))
	end
	return out
end

local WAKE_ICONS: { [string]: string } = { check = "search", schedule = "clock" }
local ROUTINE_OPS: { [string]: string } = {
	added = "Routine made",
	changed = "Routine changed",
	paused = "Routine paused",
	resumed = "Routine resumed",
	stopped = "Routine stopped",
}

local function chat(m: Model, handle: string): any
	local ui = m.ui
	local bot = m.bots[handle]
	local entries = m.chats[handle] or {}
	local name = Page.name(m, handle)
	local face = Page.face(m, handle)
	local base = id("main", "body", "detail", "chat")
	local nodes: { any } = {}
	if #entries == 0 and face.word ~= "Working" then
		local about = if bot then (if bot.role ~= "" then bot.role .. ". " else "") .. Text.clip(bot.job, 240) else (m.problems[handle] or "")
		local children: { any } = {}
		local items: { any } = {}
		local ideas: { string } = if bot then Page.suggestions(bot) else {}
		for i, text in ideas do
			items[i] = { id = text, text = text }
		end
		table.insert(
			nodes,
			ui.node("empty", {
				key = "empty",
				icon = if bot then "message" else "warn",
				tone = if bot then nil else "error",
				title = if bot then `Write to {name}` else `{name} cannot run yet`,
				text = about,
			}, children)
		)
		if #items > 0 then
			table.insert(nodes, ui.node("col", { key = "ideas", align = "center" }, {
				ui.node("suggestions", { key = "suggest", items = items }),
			}))
		end
		return ui.node("col", { key = "chat", gap = "md", grow = 1 }, nodes)
	end
	local first = math.max(1, #entries - CHAT_SHOWN + 1)
	if first > 1 then
		table.insert(nodes, ui.node("rule", { key = "older", label = `{first - 1} older entries are in chat.jsonl` }))
	end
	local open: { [string]: boolean } = {}
	for _, ask in Log.open_asks(entries) do
		open[ask.id or ""] = true
	end
	-- Who spoke last and when: a bot that goes on within a few minutes needs no second head.
	local before: string? = nil
	local before_at = 0
	local day: string? = nil
	-- What woke the bot, for the head of what it says next.
	local woken: { words: string, sentence: string }? = nil
	for i = first, #entries do
		local entry = entries[i]
		local key = `e{i}`
		local time = clock_time(m, entry.at)
		local on = day_of(m, entry.at)
		if on ~= day then
			day, before = on, nil
			table.insert(nodes, ui.node("rule", { key = `d{i}`, label = on }))
		end
		if entry.kind == "owner" or entry.kind == "answer" then
			table.insert(
				nodes,
				ui.node("message", { key = key, variant = "bubble", side = "end", time = time }, { ui.node("md", { key = "text", text = entry.text }) })
			)
			before, before_at, woken = "owner", entry.at, nil
		elseif entry.kind == "bot" or entry.kind == "ask" then
			local body: { any } = { avatar(ui, m, handle, "sm", "av") }
			local asks = entry.kind == "ask"
			if asks and open[entry.id or ""] and entry.choices then
				table.insert(body, question(m, handle, entry))
			else
				table.insert(body, ui.node("md", { key = "text", text = entry.text }))
			end
			table.insert(
				nodes,
				ui.node("message", {
					key = key,
					variant = "bubble",
					author = name,
					time = if woken then `{time} · {woken.words}` else time,
					title = if woken then woken.sentence else nil,
					avatar = id(base, key, "av"),
					continued = before == "bot" and not woken and entry.at - before_at < 300,
					status = if asks and open[entry.id or ""] then "Waiting for your answer" else nil,
				}, body)
			)
			before, before_at, woken = "bot", entry.at, nil
		elseif entry.kind == "wake" and entry.trigger == "message" then
			-- Another agent wrote: a message like any other, from that agent.
			local from = entry.from or ""
			local known = m.bots[from] ~= nil or m.problems[from] ~= nil
			table.insert(
				nodes,
				ui.node("message", {
					key = key,
					variant = "bubble",
					author = if known then Page.name(m, from) elseif from ~= "" then from else "Another program",
					time = `{time} · to {name}`,
					avatar = id(base, key, "av"),
				}, {
					if known then avatar(ui, m, from, "sm", "av") else ui.node("avatar", { key = "av", variant = "square", icon = "message", seed = from, size = "sm" }),
					ui.node("md", { key = "text", text = entry.text }),
				})
			)
			before, woken = nil, nil
		elseif entry.kind == "wake" then
			-- What the bot says next has it in its head, with the routine on its tooltip.
			local check = entry.trigger == "check"
			local sentence = Text.plain_routine(entry.text)
			local after = entries[i + 1]
			if after and after.kind == "bot" then
				woken = { words = if check then "its check found something" else "a routine woke it", sentence = sentence }
			else
				table.insert(
					nodes,
					ui.node("rule", {
						key = key,
						variant = "note",
						icon = WAKE_ICONS[entry.trigger or ""] or "clock",
						label = if check then "Its check found something" else "A routine woke it: " .. Text.clip(sentence, 160),
						title = sentence,
						time = time,
					})
				)
			end
			before = nil
		elseif entry.kind == "routine" then
			table.insert(
				nodes,
				ui.node("rule", {
					key = key,
					variant = "note",
					icon = "repeat",
					tone = "accent",
					label = {
						ui.span((ROUTINE_OPS[entry.op or ""] or "Routine") .. (if entry.by == "bot" then ` by {name}: ` else ": ")),
						ui.span(Text.clip(Text.plain_routine(entry.text), 160), "muted"),
					},
					time = time,
				})
			)
			before, woken = nil, nil
		end
	end
	if face.word == "Working" then
		for _, node in working(m, handle) do
			table.insert(nodes, node)
		end
	end
	return ui.node("scroll", {
		key = "chat",
		role = "bots.log",
		stick = "end",
		gap = "sm",
		noun = { "message", "messages" },
		grow = 1,
	}, nodes)
end

local function composer(m: Model, handle: string): any
	local ui = m.ui
	local bot = m.bots[handle]
	local name = Page.name(m, handle)
	local draft = m.pane.drafts[handle]
	local asked = #Log.open_asks(m.chats[handle] or {}) > 0
	local covered = m.pane.form ~= nil or m.pane.confirm ~= nil or m.pane.recipe ~= nil
	local placeholder = if not bot
		then `{name} cannot run until its definition is fixed`
		elseif asked then `Answer {name}…`
		else `Write to {name}…`
	return ui.node("editor", {
		key = "composer",
		variant = "field",
		text = if draft then draft.text else "",
		cursor = if draft then Edit.caret(draft) else 0,
		placeholder = placeholder,
		readonly = not bot,
		maxLines = 6,
		aria = `Message to {name}`,
		buttons = {
			{
				act = "send",
				text = if asked then "Send answer" else "Send",
				icon = "send",
				variant = if covered then "quiet" else "primary",
				keys = { "enter" },
				disabled = if not bot then "Its definition has a problem." elseif not draft or Edit.blank(draft) then true else false,
			},
		},
	})
end

---------------------------------------------------------------------------
-- Routines

-- A routine's state now, its last run and what came of it, each with its tone.
local function routine_state(m: Model, bot: Bot, index: number): ({ any }, string, { any })
	local ui = m.ui
	local routine = bot.routines[index]
	local bs = Crew.of(m.state, bot.handle)
	local stopped: string? = nil
	if routine.paused then
		stopped = "paused"
	elseif not bot.enabled then
		stopped = "the bot is off"
	elseif bot.paused or m.state.paused then
		stopped = "the bot is paused"
	end
	for i, check in bot.checks do
		if check.routine == index then
			local cs = bs.checks[i]
			local state: { any }
			if stopped then
				state = { ui.span(stopped, "muted") }
			elseif bs.checking and bs.checking.index == i then
				state = { ui.span("looking now", "info") }
			else
				state = { ui.span("looks " .. Text.until_(cs and cs.next, m.now)) }
			end
			local last = if cs and cs.at then Text.ago(cs.at, m.now) else "not yet"
			local result: { any }
			if not cs or not cs.at then
				result = { ui.span("", "muted") }
			elseif cs.failure then
				result = { ui.span("failed", "error") }
			elseif cs.quietAt == cs.at then
				result = { ui.span("nothing new", "muted") }
			else
				result = { ui.span("found something", "accent") }
			end
			return state, last, result
		end
	end
	for i, schedule in bot.schedules do
		if schedule.routine == index then
			local ss = bs.schedules[i]
			local state = if stopped
				then { ui.span(stopped, "muted") }
				else { ui.span("starts " .. Text.until_(ss and ss.next, m.now)) }
			local ran = ss and ss.last
			return state, if ran then Text.ago(ran, m.now) else "not yet", { ui.span(if ran then "started" else "", "muted") }
		end
	end
	return { ui.span("") }, "", { ui.span("") }
end

local function routine_card(m: Model, bot: Bot, index: number, covered: boolean): any
	local ui = m.ui
	local routine = bot.routines[index]
	local bs = Crew.of(m.state, bot.handle)
	local base = id("main", "body", "detail", "routines", "one")
	local facts: { { any } } = {
		{ "What", Routine.what(routine) },
		{ "Starts", Routine.starts(routine) },
		{ "Does", if routine.does == "tell" then "Only tells you what it found" else "Acts" },
		{ "Until", if routine.until_ then routine.until_ else "You stop it" },
	}
	local children: { any } = {
		ui.node("button", {
			key = "end",
			text = "Run now",
			size = "sm",
			variant = if covered then "default" else "primary",
			icon = "play",
			keys = { "r" },
			actions = { click = "routine-run" },
		}),
	}
	local when = routine.when
	if when and when.quiet then
		table.insert(facts, { "Nothing new when", { ui.span(when.quiet, "code") } } :: { any })
	end
	table.insert(children, ui.kv(facts))
	for i, check in bot.checks do
		local cs = bs.checks[i]
		if check.routine == index and cs and cs.at and cs.output and cs.output ~= "" then
			table.insert(children, muted(ui, `It printed {Text.ago(cs.at, m.now)}:`, "said"))
			table.insert(children, ui.node("code", { key = "output", text = Text.clip(cs.output, 600), max = { h = "6lines" } }))
		end
	end
	table.insert(
		children,
		ui.node("row", { key = "actions", gap = "sm" }, {
			ui.node("button", {
				key = "pause",
				text = if routine.paused then "Resume" else "Pause",
				size = "sm",
				on = routine.paused,
				keys = { "space" },
				actions = { click = "routine-pause" },
			}),
			ui.node("button", { key = "edit", text = "Change…", size = "sm", keys = { "enter" }, actions = { click = "routine-edit" } }),
			ui.node("button", {
				key = "remove",
				text = "Remove…",
				size = "sm",
				variant = "danger",
				keys = { "x" },
				actions = { click = "routine-remove" },
			}),
		})
	)
	return ui.node("card", {
		key = "one",
		icon = if when then "search" else "clock",
		head = if when then `Every {Routine.interval(when.every_minutes)}` else Routine.starts(routine),
		meta = if routine.paused then "paused" else routine.id,
		["end"] = id(base, "end"),
		min = { w = "44ch" },
		max = { w = "56ch" },
	}, children)
end

local function routines(m: Model, handle: string): any
	local ui = m.ui
	local bot = m.bots[handle]
	local name = Page.name(m, handle)
	local covered = m.pane.form ~= nil or m.pane.confirm ~= nil
	if not bot or #bot.routines == 0 then
		return ui.node("empty", {
			key = "routines",
			icon = "clock",
			title = "No routines yet",
			text = if bot
				then `A routine is work {name} starts by itself: at a time, or when a check command reports something. You can also ask for one in the chat.`
				else "Its definition has to validate first.",
		}, if bot
			then {
				ui.node("button", {
					key = "new",
					text = "New routine",
					icon = "plus",
					variant = if covered then "default" else "primary",
					keys = { "a" },
					actions = { click = "routine-new" },
				}),
			}
			else {})
	end
	local picked = Page.picked(m, "routines", Page.routine_ids(bot))
	local rows: { any } = {}
	local at = 1
	for i, routine in bot.routines do
		local state, last, result = routine_state(m, bot, i)
		local tail = Routine.tail(routine)
		if routine.id == picked then
			at = i
		end
		rows[i] = {
			id = routine.id,
			menu = { "routine-run", if routine.paused then "routine-resume" else "routine-pause", "routine-edit", "routine-remove" },
			cells = {
				routine = {
					ui.span(Routine.starts(routine) .. ": ", if routine.paused then "muted" else "strong"),
					ui.span(Text.clip(Routine.what(routine), 240), if routine.paused then "muted" else nil),
					ui.span(if tail ~= "" then "  " .. tail else "", "muted"),
				},
				state = state,
				last = { ui.span(last, "muted") },
				result = result,
			},
		}
	end
	local wide = m.cols >= Page.WIDE_COLS
	local list = ui.node("col", { key = "list", gap = "md", grow = 1, basis = 0 }, {
		ui.node("row", { key = "bar", justify = "between", align = "center" }, {
			muted(ui, `What {name} starts by itself`, "about"),
			ui.node("button", { key = "new", text = "New routine", icon = "plus", keys = { "a" }, actions = { click = "routine-new" } }),
		}),
		ui.node("table", {
			key = "table",
			selectable = true,
			selected = picked,
			cols = {
				{ id = "routine", head = "Routine", grow = 1, priority = 9 },
				{ id = "state", head = "Next", priority = 7 },
				{ id = "last", head = "Last run", priority = 4 },
				{ id = "result", head = "Result", priority = 5 },
			} :: { any },
			rows = rows,
		}),
	})
	return ui.node(if wide then "row" else "col", { key = "routines", gap = "lg", align = if wide then "start" else nil }, {
		list,
		routine_card(m, bot, at, covered),
	})
end

---------------------------------------------------------------------------
-- Memory, Skills, Activity

local function memory(m: Model, handle: string): any
	local ui = m.ui
	local notes = m.notes[handle]
	local name = Page.name(m, handle)
	local lessons = if notes then notes.lessons else {}
	if #lessons == 0 then
		return ui.node("empty", {
			key = "memory",
			icon = "brain",
			title = "Nothing taught yet",
			text = `When you correct {name}, it writes the rule down and follows it from then on. You can add one yourself.`,
		}, {
			ui.node("button", { key = "add", text = "Add a lesson", icon = "plus", keys = { "a" }, actions = { click = "lesson-add" } }),
		})
	end
	local ids = Page.lesson_ids(notes)
	local picked = Page.picked(m, "memory", ids)
	local rows: { any } = {}
	for i = #lessons, math.max(1, #lessons - LESSONS_SHOWN + 1), -1 do
		local lesson = lessons[i]
		local learned = if type(lesson.at) == "string" then string.sub(lesson.at :: string, 1, 10) else ""
		table.insert(
			rows,
			ui.node("row", { key = "l" .. lesson.id }, {
				ui.node("row", {
					key = "lesson",
					gap = "md",
					align = "start",
					grow = 1,
					basis = 0,
					role = "bots.lesson",
					mark = if lesson.id == picked then "pick" else nil,
					actions = { click = "lesson-pick=" .. lesson.id },
				}, {
					ui.node("text", { key = "text", grow = 1, basis = 0, spans = { ui.span(lesson.text) } }),
					ui.node("text", { key = "at", basis = "content", spans = { ui.span(learned, "muted mono") } }),
					ui.node("button", {
						key = "remove",
						text = "Remove",
						size = "sm",
						variant = "quiet",
						keys = if lesson.id == picked then { "x" } else nil,
						actions = { click = "forget=" .. lesson.id },
					}),
				}),
			})
		)
	end
	if #lessons > LESSONS_SHOWN then
		table.insert(rows, muted(ui, `…and {#lessons - LESSONS_SHOWN} older lessons in lessons.json`, "more"))
	end
	return ui.node("col", { key = "memory", gap = "md" }, {
		ui.node("row", { key = "bar", justify = "between", align = "center" }, {
			muted(ui, `What you taught {name}: it is in its brief from the next time its agent starts`, "about"),
			ui.node("button", { key = "add", text = "Add a lesson", icon = "plus", keys = { "a" }, actions = { click = "lesson-add" } }),
		}),
		ui.node("col", { key = "list", gap = "xs" }, rows),
	})
end

local function skills(m: Model, handle: string): any
	local ui = m.ui
	local name = Page.name(m, handle)
	local recipes = Page.recipes(m.notes[handle])
	if #recipes == 0 then
		return ui.node("empty", {
			key = "skills",
			icon = "lightbulb",
			title = "No recipes yet",
			text = `When a job worked, {name} saves how it did it as a recipe and follows it the next time.`,
		})
	end
	local ids: { string } = {}
	local rows: { any } = {}
	for i, recipe in recipes do
		ids[i] = recipe.name
		local worked: any = ""
		if recipe.uses > 0 then
			local share = recipe.successes / recipe.uses
			worked = { ui.span(`{recipe.successes} of {recipe.uses}`, if share < 0.5 then "warning" else nil) }
		end
		rows[i] = {
			id = recipe.name,
			menu = { "recipe-open" },
			cells = {
				recipe = { ui.span(recipe.name, "strong") },
				when = recipe.description,
				used = if recipe.uses > 0 then `{recipe.uses}×` else { ui.span("never", "muted") },
				worked = worked,
			},
		}
	end
	return ui.node("col", { key = "skills", gap = "md" }, {
		ui.node("row", { key = "bar", justify = "between", align = "center" }, {
			muted(ui, `What {name} knows how to do, most used first`, "about"),
			ui.node("button", { key = "open", text = "Open", icon = "doc", keys = { "enter" }, actions = { click = "recipe-open" } }),
		}),
		ui.node("table", {
			key = "table",
			selectable = true,
			selected = Page.picked(m, "skills", ids),
			cols = {
				{ id = "recipe", head = "Recipe", priority = 9 },
				{ id = "when", head = "When to use it", grow = 1, priority = 8 },
				{ id = "used", head = "Used", align = "end", mono = true, priority = 6 },
				{ id = "worked", head = "Worked", align = "end", mono = true, priority = 7 },
			} :: { any },
			rows = rows,
		}),
	})
end

local ACTIVITY: { [string]: { string } } = {
	wake = { "Woken", "accent" },
	turn = { "Finished", "success" },
	told = { "Told you", "muted" },
	ask = { "Asked you", "pending" },
	answer = { "You answered", "muted" },
	lesson = { "Lesson", "info" },
	recipe = { "Recipe", "info" },
	routine = { "Routine", "info" },
	failure = { "Failed", "error" },
	stopped = { "Stopped", "warning" },
	setup = { "Setup", "muted" },
}

local function activity(m: Model, handle: string): any
	local ui = m.ui
	local entries = m.activity[handle] or {}
	if #entries == 0 then
		return ui.node("empty", {
			key = "activity",
			icon = "activity",
			title = "Nothing on the record yet",
			text = `Every wake of {Page.name(m, handle)}, what started it, how long its turn took and what it wrote down is listed here.`,
		})
	end
	local rows: { any } = {}
	for i = #entries, math.max(1, #entries - ACTIVITY_SHOWN + 1), -1 do
		local entry = entries[i]
		local what = ACTIVITY[entry.kind] or { entry.kind, "muted" }
		local detail: { any } = { ui.span(Text.clip(entry.text, 300)) }
		if entry.detail and entry.detail ~= "" then
			table.insert(detail, ui.span("  " .. Text.clip(entry.detail, 300), "muted"))
		end
		table.insert(rows, {
			id = `a{i}`,
			cells = {
				at = Page.stamp(m, entry.at),
				what = { text = what[1], dot = what[2] },
				detail = detail,
			},
		})
	end
	local children: { any } = {
		ui.node("table", {
			key = "table",
			cols = {
				{ id = "at", head = "When", mono = true, priority = 7 },
				{ id = "what", head = "What", priority = 8 },
				{ id = "detail", head = "Detail", grow = 1, priority = 9 },
			} :: { any },
			rows = rows,
		}),
	}
	if #entries > ACTIVITY_SHOWN then
		table.insert(children, muted(ui, `…and {#entries - ACTIVITY_SHOWN} older entries in activity.jsonl`, "more"))
	end
	return ui.node("col", { key = "activity", gap = "md" }, children)
end

---------------------------------------------------------------------------
-- Setup

Page.SETUP_FIELDS = { "name", "role", "job", "instructions", "cwd", "command", "model" }
local SETUP: { [string]: { any } } = {
	name = { "Name", "line", "How you and other agents read it" },
	role = { "Role", "line", "One line: what it is on the team" },
	job = { "Job", "area", "What it looks after and what it should do about it, in your words" },
	instructions = { "Also", "area", "How it should work: tone, limits, what it must never do" },
	cwd = { "Folder", "line", "Where its agent and its check commands run" },
	command = { "Agent", "line", "The command that starts its agent; empty is omp" },
	model = { "Model", "line", "omp's --model; empty is the agent's own default" },
}

--- What a Setup field holds now, as text.
function Page.setup_value(bot: Bot, field: string): string
	local value: any = (bot :: any)[field]
	return if type(value) == "string" then value else ""
end

local function setup(m: Model, handle: string): any
	local ui = m.ui
	local bot = m.bots[handle]
	local bs = Crew.of(m.state, handle)
	local base = id("main", "body", "detail", "setup")
	if not bot then
		return ui.node("card", {
			key = "setup",
			icon = "warn",
			tone = "error",
			head = "Its definition does not validate",
			["end"] = id(base, "end"),
		}, {
			ui.node("button", { key = "end", text = "Open bot.json", icon = "braces", keys = { "e" }, actions = { click = "open-definition" } }),
			ui.node("code", { key = "why", text = m.problems[handle] or "" }),
			muted(ui, "The file is read again when it changes; nothing needs a restart.", "hint"),
		})
	end
	local editing = m.pane.setup
	local fields: { any } = {}
	for _, name in Page.SETUP_FIELDS do
		local spec = SETUP[name]
		local active = editing ~= nil and editing.field == name
		local text = if editing and active then editing.edit.text else Page.setup_value(bot, name)
		local props: { [string]: any } = {
			key = "in",
			text = text,
			cursor = if editing and active then Edit.caret(editing.edit) else nil,
			mono = name == "cwd" or name == "command" or name == "model",
			placeholder = if name == "command" then "omp" elseif name == "model" then "the agent's default" else nil,
		}
		local control
		if spec[2] == "area" then
			props.maxLines = 8
			props.variant = "field"
			control = ui.node("editor", props)
		else
			-- The framed look takes the pane's sans face; the well would keep the terminal's mono.
			props.variant = "field"
			control = ui.node("input", props)
		end
		table.insert(
			fields,
			ui.node("field", {
				key = name,
				variant = "grid",
				labelWidth = "12ch",
				label = spec[1],
				hint = if active then (if spec[2] == "area" then "Ctrl+Enter saves, Esc leaves it as it was" else "Enter saves, Esc leaves it as it was") else spec[3],
				error = if editing and active then editing.error else nil,
			}, { control })
		)
	end
	table.insert(
		fields,
		ui.node("field", { key = "hours", variant = "grid", labelWidth = "12ch", label = "Works", hint = "Its checks run in these hours; routines at a time start whenever they are due" }, {
			ui.node("tabs", {
				key = "pick",
				variant = "segmented",
				active = bot.hours,
				items = { { id = "always", label = "Always" }, { id = "office", label = "Weekdays 09:00 to 18:00" } },
			}),
		})
	)
	table.insert(
		fields,
		ui.node("field", { key = "enabled", variant = "grid", labelWidth = "12ch", label = "On", hint = "Off: no routines start; a message or your own wake still reaches it" }, {
			ui.node("switch", { key = "switch", on = bot.enabled }),
		})
	)
	table.insert(
		fields,
		ui.node("field", { key = "paused", variant = "grid", labelWidth = "12ch", label = "Paused", hint = "Nothing reaches it; wakes wait until it is resumed" }, {
			ui.node("switch", { key = "switch", on = bot.paused }),
		})
	)

	local tools = m.tools(bot)
	local tool_spans: { any } = {}
	if not tools then
		tool_spans = { ui.span("This plugin reads omp's and Claude Code's configuration only", "muted") }
	elseif #tools == 0 then
		tool_spans = { ui.span("none", "muted") }
	else
		tool_spans = { ui.span(table.concat(tools, ", "), "mono") }
	end
	local model = bot.model or bs.model
	local facts: { { any } } = {
		{ "Tools", tool_spans },
		{ "Model", if model then { ui.span(model, "mono") } else { ui.span("the agent's default", "muted") } },
		{
			"Pane",
			if bs.pane
				then { ui.span(`pane {bs.pane} in the Bots session`) }
				else { ui.span("none: its agent starts with its next wake", "muted") },
		},
		{ "Files", { ui.span(m.folder(handle), "path") } },
	}
	local covered = m.pane.confirm ~= nil
	return ui.node("col", { key = "setup", gap = "lg" }, {
		ui.node("col", { key = "fields", gap = "md", max = { w = "110ch" } }, fields),
		ui.node("card", { key = "computer", icon = "laptop", head = "Its computer", meta = "where it works and what it can reach" }, {
			ui.kv(facts),
			ui.node("row", { key = "actions", gap = "sm" }, {
				ui.node("button", {
					key = "pane",
					text = "Open its pane",
					size = "sm",
					keys = { "g" },
					disabled = if bs.pane then false else "Its agent starts with its next wake.",
					actions = { click = "go-to-pane" },
				}),
				ui.node("button", { key = "folder", text = "Open its folder", size = "sm", keys = { "f" }, actions = { click = "open-folder" } }),
				ui.node("button", { key = "file", text = "Open bot.json", size = "sm", keys = { "e" }, actions = { click = "open-definition" } }),
				ui.node("button", {
					key = "delete",
					text = "Delete bot…",
					size = "sm",
					variant = if covered then "default" else "danger",
					actions = { click = "delete" },
				}),
			}),
		}),
	})
end

---------------------------------------------------------------------------
-- The layer: forms and the recipe document

local function form_overlay(m: Model, form: Form.Form): any
	local ui = m.ui
	local children: { any } = {}
	for _, field in Form.shown(form) do
		local focused = form.focus == field.id
		local problem = if form.error and form.error.field == field.id then form.error.text else nil
		local control
		local edit = field.edit
		if field.kind == "choice" then
			local items: { any } = {}
			local about: string? = nil
			local options: { Form.Option } = field.options or {}
			for i, option in options do
				items[i] = { id = option.id, label = option.label }
				if option.id == field.value then
					about = option.about
				end
			end
			control = ui.node("tabs", { key = "pick", variant = "segmented", active = field.value, items = items })
			table.insert(
				children,
				ui.node("field", {
					key = field.id,
					variant = "grid",
					labelWidth = "13ch",
					label = field.label,
					hint = if focused then { ui.span("← →", "key"), ui.span("  " .. (about or field.hint or ""), "muted") } else (about or field.hint),
				}, { control })
			)
		elseif edit then
			local props: { [string]: any } = {
				key = "in",
				text = edit.text,
				cursor = Edit.caret(edit),
				placeholder = field.placeholder,
				mono = field.mono,
			}
			if field.kind == "area" then
				props.maxLines = 7
				props.variant = "field"
				control = ui.node("editor", props)
			else
				props.variant = "field"
				control = ui.node("input", props)
			end
			table.insert(
				children,
				ui.node("field", {
					key = field.id,
					variant = "grid",
					labelWidth = "13ch",
					label = field.label,
					hint = field.hint,
					error = problem,
					required = field.required,
				}, { control })
			)
		end
	end
	table.insert(
		children,
		ui.node("row", { key = "foot", gap = "sm", justify = "end" }, {
			ui.node("button", { key = "cancel", text = "Cancel", variant = "quiet", keys = { "esc" }, actions = { click = "form-cancel" } }),
			ui.node("button", { key = "go", text = form.submit, variant = "primary", keys = { "ctrl", "enter" }, actions = { click = "form-submit" } }),
		})
	)
	return ui.node("overlay", {
		key = "form",
		modal = true,
		size = "lg",
		anchor = "top",
		icon = if form.kind == "bot" then "sparkle" elseif form.kind == "routine" then "clock" else "brain",
		head = form.title,
		meta = if form.kind == "bot" then "Tab moves between the fields" else nil,
		foot = id("layer", "form", "foot"),
		actions = { outside = "form-cancel" },
	}, children)
end

local function recipe_overlay(m: Model, recipe: { name: string, text: string }): any
	local ui = m.ui
	return ui.node("overlay", {
		key = "recipe",
		side = "right",
		size = "lg",
		modal = true,
		icon = "lightbulb",
		head = recipe.name,
		meta = "recipe",
		["end"] = id("layer", "recipe", "close"),
		foot = id("layer", "recipe", "foot"),
		actions = { outside = "recipe-close" },
	}, {
		ui.node("button", { key = "close", text = "", icon = "x", size = "sm", variant = "quiet", title = "Close", actions = { click = "recipe-close" } }),
		ui.node("md", { key = "text", text = recipe.text }),
		ui.node("row", { key = "foot", gap = "sm", justify = "end" }, {
			ui.node("button", { key = "file", text = "Open the file", variant = "quiet", keys = { "e" }, actions = { click = "recipe-file" } }),
			ui.node("button", { key = "done", text = "Close", keys = { "esc" }, actions = { click = "recipe-close" } }),
		}),
	})
end

---------------------------------------------------------------------------
-- The page

local LEGENDS: { [string]: { { any } } } = {
	chat = { { { "enter" }, "write" } },
	routines = { { { "j", "k" }, "routine" }, { { "r" }, "run now" }, { { "space" }, "pause" }, { { "a" }, "new" }, { { "x" }, "remove" } },
	memory = { { { "j", "k" }, "lesson" }, { { "a" }, "add" }, { { "x" }, "remove" } },
	skills = { { { "j", "k" }, "recipe" }, { { "enter" }, "open" } },
	activity = {},
	setup = { { { "enter" }, "change" }, { { "g" }, "pane" }, { { "f" }, "folder" }, { { "e" }, "definition" } },
}

local function dock(m: Model, selected: string?): any
	local ui = m.ui
	local pane = m.pane
	local children: { any } = {}
	local confirm = pane.confirm
	if confirm then
		table.insert(
			children,
			ui.node("card", {
				key = "confirm",
				tone = "error",
				icon = "trash",
				head = confirm.head,
				["end"] = id("dock", "confirm", "end"),
			}, {
				ui.node("row", { key = "end", gap = "sm" }, {
					ui.node("button", { key = "no", text = "Cancel", variant = "quiet", keys = { "esc" }, actions = { click = "confirm-no" } }),
					ui.node("button", { key = "yes", text = confirm.label, variant = "danger", keys = { "enter" }, actions = { click = "confirm-yes" } }),
				}),
				muted(ui, confirm.text, "text"),
			})
		)
	end
	local keys: { { any } }
	if pane.recipe then
		keys = { { { "e" }, "open the file" }, { { "esc" }, "close" } }
	elseif pane.confirm then
		keys = { { { "enter" }, string.lower(pane.confirm.label) }, { { "esc" }, "cancel" } }
	elseif pane.form then
		keys = { { { "tab" }, "next field" }, { { "ctrl", "enter" }, pane.form.submit }, { { "esc" }, "cancel" } }
	elseif pane.focus == "composer" then
		keys = { { { "enter" }, "send" }, { { "shift", "enter" }, "new line" }, { { "esc" }, "leave the box" } }
	elseif pane.setup then
		keys = { { { "tab" }, "next field" }, { { "enter" }, "save" }, { { "esc" }, "leave it as it was" } }
	elseif #m.order == 0 then
		keys = { { { "n" }, "new bot" } }
	else
		keys = { { { "up", "down" }, "bot" }, { { "tab" }, "view" } }
		local own: { { any } } = LEGENDS[pane.tab] or {}
		for _, entry in own do
			table.insert(keys, entry)
		end
		local asked = if selected then Log.open_asks(m.chats[selected] or {})[1] else nil
		if pane.tab == "chat" and asked and asked.choices then
			table.insert(keys, { { "1", tostring(#asked.choices) }, "answer" } :: { any })
		end
		table.insert(keys, { { "w" }, "wake" } :: { any })
		table.insert(keys, { { "p" }, "pause" } :: { any })
		if not pane.alone then
			table.insert(keys, { { "v" }, "open beside" } :: { any })
			table.insert(keys, { { "n" }, "new bot" } :: { any })
		end
	end
	table.insert(children, legend(ui, keys))
	return ui.node("col", { gap = "sm" }, children)
end

--- The pane: its three regions, and the id of the field that has the keys (nil when none has).
function Page.view(m: Model): ({ main: any, dock: any, layer: any }, string?)
	local ui = m.ui
	local pane = m.pane
	local selected = Page.selected(m)
	local need_list = Page.needs(m)
	local alone = pane.alone and selected ~= nil
	if alone then
		-- Only its own, and not its question: that is in the conversation below.
		local own: { Need } = {}
		for _, need in need_list do
			if need.handle == selected and need.kind ~= "ask" then
				table.insert(own, need)
			end
		end
		need_list = own
	end
	local main: { any } = if alone then {} else { head(m) }
	if not selected then
		local starts: { any } = {}
		for i, start in Def.STARTS do
			starts[i] = ui.node("button", {
				key = start.id,
				text = start.label,
				variant = if i == 1 and not pane.form then "primary" else "default",
				title = start.about,
				actions = { click = "new-bot=" .. start.id },
			})
		end
		table.insert(
			main,
			ui.node("empty", {
				key = "body",
				icon = "users",
				title = "No bots yet",
				text = "A bot is a teammate with a job: you write to it, it works in an agent pane of its own, comes to you with what needs you, and remembers what you teach it. Start from one of these:",
			}, starts)
		)
	else
		local view
		if pane.tab == "routines" then
			view = routines(m, selected)
		elseif pane.tab == "memory" then
			view = memory(m, selected)
		elseif pane.tab == "skills" then
			view = skills(m, selected)
		elseif pane.tab == "activity" then
			view = activity(m, selected)
		elseif pane.tab == "setup" then
			view = setup(m, selected)
		else
			view = chat(m, selected)
		end
		local parts: { any } = { who(m, selected), tabs(m, selected), view }
		-- The Chat view takes the height the pane has (`bots.fill` in style.css): the conversation scrolls inside
		-- it, over the message box. Any other view takes what it needs, and the page scrolls.
		local fills = pane.tab == "chat"
		if fills then
			table.insert(parts, composer(m, selected))
		end
		local detail = ui.node("col", { key = "detail", gap = "md", grow = 1, basis = 0, min = if fills then { h = 0 } else nil }, parts)
		local body: { [string]: any } = { key = "body", grow = 1, role = if fills then "bots.fill" else nil }
		if m.cols >= Page.WIDE_COLS and not alone then
			body.gap, body.align = "lg", "stretch"
			table.insert(main, ui.node("row", body, { side(m, selected, need_list), detail }))
		else
			body.gap = "md"
			local stacked: { any } = {}
			if not alone then
				table.insert(stacked, strip(m, selected))
			end
			if #need_list > 0 then
				table.insert(stacked, needs(m, need_list, true))
			end
			table.insert(stacked, detail)
			table.insert(main, ui.node("col", body, stacked))
		end
	end
	if #m.state.problems > 0 then
		local lines: { any } = {}
		for i, problem in m.state.problems do
			lines[i] = muted(ui, `{Text.ago(problem.at, m.now)}: {problem.text}`)
		end
		table.insert(main, ui.node("section", { key = "problems", head = "Wake files that were no wakes" }, lines))
	end

	local layer: { any } = {}
	local focus: string? = nil
	local form = pane.form
	if form then
		table.insert(layer, form_overlay(m, form))
		local field = Form.field(form, form.focus)
		if field and field.kind ~= "choice" then
			focus = id("layer", "form", field.id, "in")
		end
	elseif pane.recipe then
		table.insert(layer, recipe_overlay(m, pane.recipe))
	elseif pane.setup and pane.tab == "setup" and selected then
		focus = id("main", "body", "detail", "setup", "fields", pane.setup.field, "in")
	elseif pane.focus == "composer" and pane.tab == "chat" and selected then
		focus = Page.COMPOSER_ID
	end
	return {
		main = ui.node("col", { gap = "lg", role = "bots.crew" }, main),
		dock = dock(m, selected),
		layer = ui.node("col", {}, layer),
	},
		focus
end

return Page
