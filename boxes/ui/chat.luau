--!strict
-- The Chat view of a box: the conversation with the box's bot. The Bots plugin owns the bot; this view shows
-- what Bots keeps of it (the directory's entry, `chat.jsonl`) and writes to it through wake files. Without
-- the Bots plugin, or without a bot for the box (one picked for it, or one whose folder is its home), it
-- says what is missing.

local Bot = require("../lib/bot")
local Kit = require("./kit")
local Line = require("../lib/line")
local Model = require("../lib/model")
local View = require("../lib/view")

local ui = tern.ui

local Chat = {}

local STATE_DOT: { [string]: string } = { accent = "pending", warning = "warning", error = "error", muted = "muted" }

--- The rows of the bot's menu in the Chat head.
function Chat.menu(crew: Model.BotView): { any }
	local items: { any } = { { id = "do=bot-use", label = "Use another bot…", icon = "swap", detail = "Pick the bot that looks after this box" } }
	if crew.picked then
		table.insert(items, { id = "do=bot-release", label = "Let it go", icon = "x", detail = "Back to the bot that works in this box's home" })
	end
	return items
end

local function head(c: Kit.Ctx, device: Model.Device, crew: Model.BotView, bot: Bot.Entry): Node
	local since = if bot.working_since then View.clock(bot.working_since, c.now) else nil
	local words, tone = Bot.state_words(bot, since)
	local names: { Span | string } = {
		ui.span(bot.name, "strong"),
		ui.span("  @" .. bot.handle .. (if bot.role and c.cols >= Kit.SLIM_COLS then "  ·  " .. bot.role else ""), "muted"),
	}
	local right: { Node } = {}
	local working = bot.state == "working" and not bot.problem
	if working then
		table.insert(right, ui.node("spinner", { key = "state", style = "dots", label = { ui.span(words, "muted") } }))
		if bot.pane then
			table.insert(right, ui.button("Stop", { key = "stop", size = "sm", icon = "stop", keys = { "x" }, actions = { click = "do=bot-stop" } }))
		end
	else
		table.insert(right, Kit.with(ui.badge(words, tone), { key = "state" }))
	end
	if bot.pane then
		table.insert(right, ui.button("Open its pane", { key = "pane", size = "sm", icon = "open", keys = { "g" }, actions = { click = "do=bot-pane" } }))
	end
	table.insert(right, ui.button("Open in Bots", {
		key = "bots",
		size = "sm",
		icon = "sparkle",
		keys = { "b" },
		title = "Its routines, memory, skills and setup",
		actions = { click = "do=bot-open" },
	}))
	local menu = c.pane.menu
	local open = menu ~= nil and menu.id == "bot"
	table.insert(right, ui.node("menu", {
		key = "bot",
		text = "Bot",
		caret = true,
		title = "Use another bot, or let a picked one go (u)",
		open = open,
		active = if open and menu then menu.active else nil,
		items = Chat.menu(crew),
	}))
	local lines: { Node } = { ui.node("text", { key = "name", truncate = "end", spans = names }) }
	-- Where it works, when that is not this box's home.
	if bot.folder and crew.elsewhere then
		table.insert(lines, ui.node("text", {
			key = "where",
			spans = {
				ui.span("works in ", "muted"),
				ui.link(View.short_path(bot.folder, c.user_home), View.file_url(bot.folder), "path"),
				ui.span(", not in this box's home", "muted"),
			},
		}))
	end
	return Kit.row("head", { justify = "between", wrap = true }, {
		Kit.row("who", { gap = "md" }, {
			ui.node("avatar", { key = "mark", variant = "square", text = Bot.mark(bot.name), seed = bot.handle, size = "md", status = STATE_DOT[tone], title = bot.name }),
			ui.node("col", { key = "names", gap = "none" }, lines),
		}),
		Kit.row("state", {}, right),
	})
end

-- The log's node id: a message names its avatar by it.
local LOG = "main.body.box.chat.log"

type Bubble = { author: string?, seed: string?, time: string?, title: string?, status: string?, continued: boolean? }

-- A message: yours without an author, anyone else's with a name and a mark.
local function bubble(key: string, b: Bubble, body: Node): Node
	local children: { Node } = { body }
	if b.author then
		table.insert(children, 1, ui.node("avatar", { key = "av", variant = "square", text = Bot.mark(b.author), seed = b.seed, size = "sm" }))
	end
	return ui.node("message", {
		key = key,
		variant = "bubble",
		side = if b.author then "start" else "end",
		author = b.author,
		avatar = if b.author then `{LOG}.{key}.av` else nil,
		time = b.time,
		title = b.title,
		continued = b.continued,
		status = b.status,
	}, children)
end

-- The day a moment is on, as the rule over a day of the conversation says it.
local function day_of(at: number, now: number): string
	local day = os.date("%Y-%m-%d", at)
	if day == os.date("%Y-%m-%d", now) then
		return "Today"
	elseif day == os.date("%Y-%m-%d", now - 86400) then
		return "Yesterday"
	end
	return day
end

-- The conversation's entries as nodes; the open question is left out here and asked at the end.
local function entries(c: Kit.Ctx, bot: Bot.Entry, rows: { Bot.Row }): { Node }
	local out: { Node } = {}
	local open = bot.ask and bot.ask.id
	-- Who spoke last and when: one who goes on within a few minutes needs no second head.
	local last: string? = nil
	local last_at = 0
	local day: string? = nil
	-- What woke the bot, for the head of what it says next.
	local woken: { words: string, whole: string }? = nil
	for i, row in rows do
		local key = "m" .. i
		local when = os.date("%H:%M", row.at)
		local on = day_of(row.at, c.now)
		if on ~= day then
			day, last = on, nil
			table.insert(out, ui.node("rule", { key = "d" .. i, label = on }))
		end
		local goes_on = row.at - last_at < 300
		if row.kind == "owner" or row.kind == "answer" then
			table.insert(out, bubble(key, {
				time = when,
				status = if row.kind == "answer" then "your answer · " .. when else nil,
				continued = last == "mine" and goes_on,
			}, ui.node("text", { key = "text", spans = { ui.span(row.text) } })))
			last, last_at, woken = "mine", row.at, nil
		elseif row.kind == "bot" or row.kind == "ask" then
			if not (row.kind == "ask" and open and row.id == open) then
				table.insert(out, bubble(key, {
					author = bot.name,
					seed = bot.handle,
					time = if woken then `{when} · {woken.words}` else when,
					title = if woken then woken.whole else nil,
					status = if row.kind == "ask" then "asked you" else nil,
					continued = last == "bot" and goes_on and not woken,
				}, ui.node("md", { key = "text", text = row.text, run = false })))
				last, last_at, woken = "bot", row.at, nil
			end
		elseif row.kind == "wake" and row.trigger == "message" then
			-- Another agent wrote: a message like any other, from that agent.
			table.insert(out, bubble(key, {
				author = row.from or "Another program",
				seed = row.from,
				time = `{when} · to {bot.name}`,
			}, ui.node("md", { key = "text", text = row.text, run = false })))
			last, woken = nil, nil
		else
			local words, whole = Bot.marker(row)
			local after = rows[i + 1]
			if row.kind == "wake" and after and after.kind == "bot" then
				woken = { words = if row.trigger == "check" then "its check found something" else "a routine woke it", whole = whole }
			else
				table.insert(out, ui.node("rule", { key = key, variant = "note", icon = if row.kind == "routine" then "repeat" else "clock", label = words, title = whole, time = when }))
				woken = nil
			end
			last = nil
		end
	end
	return out
end

-- The messages written here that Bots has not taken yet.
local function waiting(c: Kit.Ctx, sent: { Model.Sent }): { Node }
	local out: { Node } = {}
	for i, message in sent do
		local children: { Node } = { ui.node("text", { key = "text", spans = { ui.span(message.text) } }) }
		if message.lost then
			table.insert(children, Kit.row("lost", { gap = "sm", wrap = true }, {
				ui.node("text", { key = "why", spans = { ui.span("Not taken: the Bots plugin may be off or not installed.", "error") } }),
				ui.button("Take it back", { key = "back", size = "sm", variant = "quiet", actions = { click = "unsend=" .. message.id } }),
			}))
		end
		table.insert(out, bubble("s" .. i, { status = if message.lost then "not taken" else "sending…" }, ui.node("col", { key = "body", gap = "sm" }, children)))
	end
	return out
end

local function question(ask: Bot.Ask, bot: Bot.Entry, answered: boolean, typing: boolean): Node
	local children: { Node } = { ui.node("md", { key = "text", text = ask.text, run = false }) }
	if answered then
		table.insert(children, Kit.muted("Your answer is on its way.", "sent"))
	elseif #ask.choices > 0 then
		local items: { any } = {}
		for i, choice in ask.choices do
			-- The digits answer while the composer does not have the keys.
			table.insert(items, { id = tostring(i), text = choice, keys = if typing or i > 9 then tern.json.array({}) else { tostring(i) } })
		end
		table.insert(children, ui.node("suggestions", { key = "choices", items = items }))
		table.insert(children, Kit.muted("Or write your answer below.", "or"))
	else
		table.insert(children, Kit.muted("Write your answer below.", "or"))
	end
	return ui.node("card", { key = "ask", tone = "warning", icon = "help", head = bot.name .. " asks you" }, children)
end

local function no_plugin(): Node
	return ui.node("empty", {
		key = "log",
		icon = "sparkle",
		title = "Chat is the box's bot",
		text = "A bot is a named agent of the Bots plugin with a job, a memory and routines. The bot you pick for this box, or the one whose folder is this box's home, is the box's bot: this view shows your conversation with it and writes to it. The Bots plugin is not installed here (or has never run). Everything else in this pane works without it.",
	}, {
		ui.code(Bot.INSTALL),
		ui.button("Copy the line", { key = "copy", size = "sm", icon = "copy", keys = { "y" }, actions = { click = "do=copy-install" } }),
	})
end

local function no_bot(c: Kit.Ctx, device: Model.Device, crew: Model.BotView): Node
	local making = crew.making
	local where = if device.home then View.short_path(device.home, c.user_home) else "its home folder"
	local children: { Node } = {}
	if making and making.answer then
		table.insert(children, ui.node("spinner", { key = "making", style = "dots", label = { ui.span("Asking the Bots plugin to make it…", "muted") } }))
	else
		table.insert(children, ui.button("Give it a bot", {
			key = "give",
			variant = "primary",
			icon = "sparkle",
			keys = { "enter" },
			disabled = if device.home then false else "This box has no home folder yet.",
			actions = { click = "do=bot-give" },
		}))
		table.insert(children, ui.button("Use one of my bots", {
			key = "use",
			icon = "swap",
			keys = { "u" },
			disabled = if crew.listed > 0 then false else "The Bots plugin has no bots yet.",
			actions = { click = "do=bot-use" },
		}))
	end
	local nodes: { Node } = {
		ui.node("empty", {
			key = "log",
			icon = "sparkle",
			title = `No bot looks after {device.label} yet`,
			text = `Give it one and it is named {device.label}, works in the box's home, {where}, reads the notebook and the protocol cards, reaches the board through the boxes tools and asks before it changes anything.`,
		}, children),
	}
	if making and making.error then
		table.insert(nodes, ui.node("row", { key = "failed", gap = "sm", justify = "center" }, {
			ui.node("icon", { key = "ic", name = "warn", tone = "error" }),
			ui.node("text", { key = "why", spans = { ui.span(making.error, "error") } }),
		}))
	end
	table.insert(nodes, ui.node("text", {
		key = "other",
		spans = { ui.span("A bot you already have becomes this box's bot when you pick it here, or when its folder is set to this home in Bots > Setup.", "muted") },
	}))
	return ui.node("col", { key = "none", gap = "md", align = "center" }, nodes)
end

--- The Chat view.
function Chat.view(c: Kit.Ctx, device: Model.Device, _path: string): Node
	local crew = c.crew
	local bot = crew and crew.bot
	if not crew or not crew.there then
		return ui.node("col", { key = "chat", gap = "md" }, { no_plugin() })
	elseif not bot then
		return ui.node("col", { key = "chat", gap = "md" }, { no_bot(c, device, crew) })
	end
	local children: { Node } = { head(c, device, crew, bot) }
	if bot.problem then
		table.insert(children, ui.node("row", { key = "problem", gap = "sm" }, {
			ui.node("icon", { key = "ic", name = "warn", tone = "error" }),
			ui.node("text", { key = "why", grow = 1, basis = 0, spans = { ui.span("Needs fixing: " .. bot.problem, "error") } }),
		}))
	end
	local log = entries(c, bot, crew.rows)
	for _, node in waiting(c, crew.sent) do
		table.insert(log, node)
	end
	local ask = bot.ask
	if ask then
		local answered = false
		for _, message in crew.sent do
			answered = answered or message.ask == ask.id
		end
		table.insert(log, question(ask, bot, answered, c.pane.focus == "draft"))
	end
	if #log == 0 then
		if crew.read then
			table.insert(log, ui.node("empty", {
				key = "quiet",
				variant = "inline",
				icon = "sparkle",
				title = "Nothing was said yet",
				text = `Write to {bot.name} below, or start from one of these.`,
			}))
			local items: { any } = {}
			for i, text in Bot.SUGGESTIONS do
				table.insert(items, { id = tostring(i), text = text, keys = tern.json.array({}) })
			end
			table.insert(log, ui.node("suggestions", { key = "ideas", items = items }))
		else
			table.insert(log, Kit.loading("reading", "text", 4))
		end
	end
	table.insert(children, ui.node("scroll", { key = "log", role = "boxes.log", stick = "end", gap = "sm", noun = { "message", "messages" }, grow = 1 }, log))
	return ui.node("col", { key = "chat", gap = "md", role = "boxes.talk", grow = 1 }, children)
end

--- The composer, under the conversation: shown while the Chat view has a bot to write to.
function Chat.composer(c: Kit.Ctx, device: Model.Device): { Node }
	local crew = c.crew
	local bot = crew and crew.bot
	if c.pane.view ~= "chat" or not bot then
		return {}
	end
	local out: { Node } = {}
	local waits = Bot.waits(bot)
	if waits then
		table.insert(out, ui.node("text", { key = "waits", spans = { ui.span(waits, "warning") } }))
	end
	local draft = Model.draft(c.pane, device.id)
	table.insert(out, ui.node("editor", {
		key = "draft",
		text = draft.text,
		cursor = Line.caret(draft),
		placeholder = if bot.ask then `Answer {bot.name}…` else `Write to {bot.name}…`,
		variant = "field",
		maxLines = 8,
		aria = "Message",
		buttons = { { act = "send", text = if bot.ask then "Answer" else "Send", variant = if c.pane.confirm then "default" else "primary", keys = { "enter" } } },
	}))
	return out
end

return Chat
