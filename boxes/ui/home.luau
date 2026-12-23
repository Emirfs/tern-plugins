--!strict
-- The three views that read a box's home folder: Protocols (what was worked out), Work (what its bot did,
-- the notebook, the memory) and Files (the folder itself and its photos).

local Kit = require("./kit")
local Model = require("../lib/model")
local View = require("../lib/view")

local ui = tern.ui

local Home = {}

local MEDIUM_ICON: { [string]: string } = { rf = "broadcast", ir = "broadcast", bus = "plug", uart = "terminal" }
local TRIGGER_ICON: { [string]: string } = { message = "message", check = "search", schedule = "clock", owner = "user" }

-- The home's overview, or what stands in the view's place while it is not there.
local function overview(data: Model.BoxData, path: string, shape: string): (Model.Home?, Node?)
	local home = data.home
	if home.value then
		return home.value, nil
	elseif home.error then
		return nil, Kit.failed(path, "The home folder could not be read", home.error)
	end
	return nil, Kit.loading(string.match(path, "([^%.]+)$") or path, shape, 5)
end

local function file_link(label: string, file: string?): { Span | string }
	if not file then
		return {}
	end
	return { ui.link(label, View.file_url(file), "path") }
end

---------------------------------------------------------------------------
-- Protocols

--- The card the Protocols view shows: the one picked in this pane, else the newest.
function Home.card(pane: Model.Pane, box: string, home: Model.Home?): Model.Card?
	if not home then
		return nil
	end
	local picked = pane.card[box]
	for _, card in home.cards do
		if card.id == picked then
			return card
		end
	end
	return home.cards[1]
end

local function report(c: Kit.Ctx, data: Model.BoxData, card: Model.Card, path: string): Node
	local loaded = data.cards[card.id]
	local facts: { string } = {}
	for _, part in { card.brand, card.model } do
		if part and part ~= "" then
			table.insert(facts, part)
		end
	end
	table.insert(facts, "changed " .. View.ago(card.updatedAt, c.now))
	local full = loaded and loaded.value
	local head = Kit.row("head", { justify = "between", wrap = true }, {
		ui.node("row", { key = "name", gap = "sm", align = "center" }, {
			ui.node("text", { key = "title", spans = { ui.span(card.title, "strong"), ui.span("   " .. table.concat(facts, " · "), "muted") } }),
			Kit.with(ui.badge(card.confidence, View.CONFIDENCE_TONE[card.confidence] or "muted"), { key = "confidence" }),
		}),
		ui.node("buttons", { key = "open" }, {
			ui.button("Open report", {
				key = "report",
				size = "sm",
				icon = "doc",
				keys = { "o" },
				disabled = if full and (full.file or full.json) then false else "The card has no file in the home yet.",
				actions = { click = "do=open-card" },
			}),
			ui.button("Sheet", {
				key = "sheet",
				size = "sm",
				disabled = if full and full.sheet then false else "The card has no Excel sheet in the home.",
				actions = { click = "do=open-sheet" },
			}),
		}),
	})
	local body: Node
	if full then
		body = ui.node("md", { key = "text", text = full.markdown, run = false })
	elseif loaded and loaded.error then
		body = Kit.failed(path .. ".text", "The card could not be read", loaded.error)
	else
		body = Kit.loading("text", "text", 8)
	end
	return ui.node("col", { key = "report", gap = "md", grow = 1, basis = 0 }, { head, body })
end

function Home.protocols(c: Kit.Ctx, device: Model.Device, data: Model.BoxData, path: string): Node
	local home, waiting = overview(data, path, "rows")
	if not home then
		return ui.node("col", { key = "protocols" }, { waiting :: Node })
	end
	if #home.cards == 0 then
		return ui.node("col", { key = "protocols" }, {
			ui.node("empty", {
				key = "none",
				icon = "doc",
				title = "No protocol cards yet",
				text = "A protocol card is what an agent worked out about one protocol on this box (an air conditioner's RF frames, a bus): its commands, fields and example frames, each a guess until it is proven. The box's bot (or any agent with the boxes tools) writes one with the protocol_card tool.",
			}, {
				ui.button("Ask its bot", { key = "ask", icon = "sparkle", keys = { "enter" }, actions = { click = "do=ask-protocol" } }),
			}),
		})
	end
	local card = Home.card(c.pane, device.id, home) :: Model.Card
	local items: { Node } = {}
	for _, each in home.cards do
		table.insert(
			items,
			ui.node("item", {
				key = each.id,
				label = each.title,
				detail = View.card_line(each),
				value = { ui.span(each.confidence, View.CONFIDENCE_TONE[each.confidence] or "muted") },
				icon = MEDIUM_ICON[each.medium or ""] or "doc",
			})
		)
	end
	local list_path = if c.wide then `{path}.pick.cards` else `{path}.cards`
	local list = ui.node("list", { key = "cards", selected = `{list_path}.{card.id}` }, items)
	if c.wide then
		return ui.node("row", { key = "protocols", gap = "lg", align = "start" }, {
			ui.node("col", { key = "pick", min = { w = "38ch" }, max = { w = "48ch" }, basis = 0.3 }, { list }),
			report(c, data, card, path .. ".report"),
		})
	end
	return ui.node("col", { key = "protocols", gap = "lg" }, { list, report(c, data, card, path .. ".report") })
end

---------------------------------------------------------------------------
-- Work

--- The journal day the Work view shows: the one picked in this pane, else the newest.
function Home.day(pane: Model.Pane, box: string, home: Model.Home?): string?
	if not home then
		return nil
	end
	local picked = pane.day[box]
	if picked and table.find(home.journal, picked) then
		return picked
	end
	return home.journal[1]
end

local function entry(index: number, e: Model.JournalEntry): Node
	local children: { Node } = {
		ui.node("rule", {
			key = "when",
			variant = "pin",
			icon = TRIGGER_ICON[e.trigger] or "activity",
			label = (string.gsub(e.trigger, "^%l", string.upper)),
			time = e.time,
		}),
	}
	if e.prompt ~= "" then
		table.insert(children, ui.node("text", { key = "prompt", spans = { ui.span(e.prompt) } }))
	end
	if #e.steps > 0 then
		local lines: { Node } = {}
		for i, step in e.steps do
			local spans: { Span | string }
			if step.kind == "tool" then
				spans = { ui.span(step.time .. "  ", "mono dim"), ui.span(step.name or "tool", "mono"), ui.span("  " .. step.text, "muted mono") }
			elseif step.kind == "peer" then
				local who = if step.direction == "in" then "from " else "to "
				spans = { ui.span(step.time .. "  ", "mono dim"), ui.span(who .. (step.name or "?") .. "  ", "info"), ui.span(step.text, "muted") }
			elseif step.kind == "error" then
				spans = { ui.span(step.time .. "  ", "mono dim"), ui.span(step.text, "error") }
			else
				spans = { ui.span(step.text, "muted em") }
			end
			table.insert(lines, ui.node("text", { key = "s" .. i, spans = spans }))
			if step.failed then
				table.insert(lines, ui.node("text", { key = "f" .. i, spans = { ui.span("          failed: " .. step.failed, "error") } }))
			end
		end
		table.insert(children, ui.node("col", { key = "steps", gap = "none" }, lines))
	end
	if e.answer ~= "" then
		table.insert(children, ui.node("md", { key = "answer", text = e.answer, run = false, max = { w = "100ch" } }))
	end
	return ui.node("col", { key = "e" .. index, gap = "sm" }, children)
end

local function journal(c: Kit.Ctx, device: Model.Device, data: Model.BoxData, home: Model.Home, path: string): Node
	local day = Home.day(c.pane, device.id, home)
	if not day then
		return ui.node("empty", {
			key = "journal",
			icon = "history",
			title = "No journal yet",
			text = "The journal is the record from before this box had a bot: one file a day in the home's journal folder. Nothing writes it any more.",
		})
	end
	local loaded = data.journal[day]
	local body: Node
	if loaded and loaded.value then
		local entries: { Node } = {}
		for i, e in loaded.value.entries do
			table.insert(entries, entry(i, e))
		end
		if #entries == 0 then
			table.insert(entries, Kit.muted("This day's file holds no entry the pane can read.", "none"))
		elseif loaded.value.truncated then
			table.insert(entries, Kit.muted("The day's file is longer than what is read here: open it for the rest.", "cut"))
		end
		body = ui.node("col", { key = "day", gap = "lg", grow = 1, basis = 0 }, entries)
	elseif loaded and loaded.error then
		body = Kit.failed(path .. ".day", "The journal could not be read", loaded.error)
	else
		body = Kit.loading("day", "text", 8)
	end
	local about = Kit.muted("The record from before this box had a bot. Nothing writes it any more: what its bot does is under Activity.", "about")
	if not c.wide then
		return ui.node("col", { key = "journal", gap = "md" }, { about, body })
	end
	local items: { Node } = {}
	for _, each in home.journal do
		table.insert(items, ui.node("item", { key = each, label = View.day_label(each, c.now), value = { ui.span(each, "mono") }, icon = "clock" }))
	end
	return ui.node("col", { key = "journal", gap = "md" }, {
		about,
		ui.node("row", { key = "days", gap = "lg", align = "start" }, {
			ui.node("col", { key = "pick", min = { w = "30ch" }, max = { w = "36ch" }, basis = 0.22 }, {
				ui.node("list", { key = "days", selected = `{path}.journal.days.pick.days.{day}`, max = { lines = 24 } }, items),
			}),
			body,
		}),
	})
end

local ACTIVITY_COLS: { Col } = {
	{ id = "when", head = "When", mono = true, priority = 8 },
	{ id = "what", head = "What", priority = 9 },
	{ id = "text", head = "In words", grow = 1, priority = 7 },
}
local ACTIVITY_SHOWN = 100

-- What the box's bot did, newest first, from the Bots plugin's record of it.
local function activity(c: Kit.Ctx, device: Model.Device): Node
	local crew = c.crew
	local bot = crew and crew.bot
	if not crew or not bot then
		local why = if crew and crew.there
			then `{device.label} has no bot yet: what its bot does is listed here once it has one.`
			else "What the box's bot does is listed here. That needs the Bots plugin."
		return Kit.row("activity", { gap = "md", wrap = true }, {
			Kit.muted(why, "about"),
			ui.button("See Chat", { key = "chat", size = "sm", variant = "quiet", actions = { click = "do=to-chat" } }),
		})
	elseif not crew.acts_read then
		return Kit.loading("activity", "rows", 6)
	end
	local rows: { { Cell } | TableRow } = {}
	for i = 1, math.min(#crew.acts, ACTIVITY_SHOWN) do
		local act = crew.acts[i]
		local words: { Span | string } = { ui.span(act.text) }
		if act.detail then
			table.insert(words, ui.span("  " .. act.detail, "muted"))
		end
		table.insert(rows, { id = "a" .. i, cells = { Kit.time(act.at, c.now), { text = act.what, dot = act.tone }, words } })
	end
	local children: { Node } = {
		Kit.with(ui.table(ACTIVITY_COLS, rows, { empty = `Nothing on the record yet: every wake of {bot.name}, what started it and what it wrote down is listed here.` }), { key = "table" }),
	}
	if #crew.acts > ACTIVITY_SHOWN then
		table.insert(children, Kit.muted(`…and {#crew.acts - ACTIVITY_SHOWN} older entries, in Bots.`, "more"))
	end
	return ui.node("col", { key = "activity", gap = "sm" }, children)
end

local function document(c: Kit.Ctx, data: Model.BoxData, which: string, path: string): Node
	local name = Model.WORK_FILES[which]
	local loaded = data.docs[name]
	if loaded and loaded.error then
		return Kit.failed(path .. ".doc", `{name} could not be read`, loaded.error)
	elseif not loaded or not loaded.value then
		return Kit.loading("doc", "text", 10)
	end
	local doc = loaded.value
	if doc.text == "" then
		local what = "The notebook is what was learned about this board, kept by its bot with the device_notes tool (or by you, as a file)."
		return ui.node("empty", { key = "doc", icon = "note", title = `{name} is empty`, text = what })
	end
	local children: { Node } = {}
	if doc.truncated then
		table.insert(children, Kit.muted("The file is longer than what is read here: open it for the rest.", "cut"))
	end
	table.insert(children, ui.node("md", { key = "text", text = doc.text, run = false, max = { w = "100ch" } }))
	if doc.changedAt then
		table.insert(children, Kit.muted("Changed " .. View.ago(doc.changedAt, c.now), "when"))
	end
	return ui.node("col", { key = "doc", gap = "md" }, children)
end

--- The file the Work view's "Open file" opens.
function Home.work_file(pane: Model.Pane, device: Model.Device, data: Model.BoxData): string?
	local sep = if device.home and string.find(device.home, "\\", 1, true) then "\\" else "/"
	if not device.home or pane.work == "activity" then
		return nil
	elseif pane.work == "journal" then
		local day = Home.day(pane, device.id, data.home.value)
		return if day then device.home .. sep .. "journal" .. sep .. day .. ".md" else nil
	end
	return device.home .. sep .. Model.WORK_FILES[pane.work]
end

function Home.work(c: Kit.Ctx, device: Model.Device, data: Model.BoxData, path: string): Node
	local home, waiting = overview(data, path, "text")
	if not home then
		return ui.node("col", { key = "work" }, { waiting :: Node })
	end
	local shown = Model.work_shown(home)
	local which = if table.find(shown, c.pane.work) then c.pane.work else shown[1]
	local tabs: { any } = {}
	for _, id in shown do
		table.insert(tabs, { id = id, label = Model.WORK_TITLES[id] })
	end
	local right: { Node } = {}
	local day = Home.day(c.pane, device.id, home)
	if which == "journal" and not c.wide and day then
		local options: { any } = {}
		for _, each in home.journal do
			table.insert(options, { value = each, label = View.day_label(each, c.now), detail = each })
		end
		table.insert(right, ui.node("select", { key = "day", variant = "quiet", label = "Day", size = "sm", value = day, options = options }))
	end
	if which == "activity" then
		if c.crew and c.crew.bot then
			table.insert(right, ui.button("All of it in Bots", { key = "bots", size = "sm", icon = "sparkle", keys = { "b" }, actions = { click = "do=bot-activity" } }))
		end
	else
		local file = Home.work_file(c.pane, device, data)
		table.insert(right, ui.button("Open file", {
			key = "open",
			size = "sm",
			icon = "doc",
			keys = { "o" },
			disabled = if file then false else "There is no file yet.",
			actions = { click = "do=open-work" },
		}))
	end
	local view = if which == "activity"
		then activity(c, device)
		elseif which == "journal" then journal(c, device, data, home, path)
		else document(c, data, which, path)
	return ui.node("col", { key = "work", gap = "md" }, {
		Kit.row("bar", { justify = "between", wrap = true }, {
			ui.node("tabs", { key = "which", variant = "segmented", active = which, items = tabs }),
			Kit.row("tools", {}, right),
		}),
		view,
	})
end

---------------------------------------------------------------------------
-- Files

local function tree_nodes(c: Kit.Ctx, device: Model.Device, files: { Model.HomeFile }, cursor: string?): { any }
	local sep = if device.home and string.find(device.home, "\\", 1, true) then "\\" else "/"
	local out: { any } = {}
	for _, file in files do
		local at_cursor = file.path == cursor
		local label: { Span | string }
		if file.dir then
			label = { ui.span(file.name, if at_cursor then "strong" else "") }
		else
			local full = (device.home or "") .. sep .. (string.gsub(file.path, "/", sep))
			label = { ui.link(file.name, View.file_url(full), if at_cursor then "strong" else "") }
			local facts: { string } = {}
			if file.size then
				table.insert(facts, View.size(file.size))
			end
			if file.changedAt then
				table.insert(facts, View.ago(file.changedAt, c.now))
			end
			table.insert(label, ui.span("   " .. table.concat(facts, " · "), "muted"))
		end
		if at_cursor then
			table.insert(label, ui.span("   "))
			table.insert(label, ui.span("enter", "key"))
			table.insert(label, ui.span(if file.dir then " open or close" else " open", "muted"))
		end
		local node: { [string]: any } = {
			id = file.path,
			label = label,
			icon = if file.dir then (if c.pane.folders[device.id .. "/" .. file.path] then "folder-open" else "folder") else "file",
		}
		if file.dir then
			local children = tree_nodes(c, device, file.children or {}, cursor)
			if file.more and file.more > 0 then
				table.insert(children, { id = file.path .. "/…", label = { ui.span(`… {file.more} more`, "muted") } })
			elseif #children == 0 then
				table.insert(children, { id = file.path .. "/∅", label = { ui.span(if file.children then "empty" else "open the folder to see what is deeper", "muted") } })
			end
			node.children = children
			node.open = c.pane.folders[device.id .. "/" .. file.path] == true
		end
		table.insert(out, node)
	end
	return out
end

function Home.files(c: Kit.Ctx, device: Model.Device, data: Model.BoxData, path: string): Node
	local home, waiting = overview(data, path, "rows")
	if not home then
		return ui.node("col", { key = "files" }, { waiting :: Node })
	end
	local children: { Node } = {
		Kit.row("bar", { justify = "between", wrap = true }, {
			ui.node("text", { key = "path", spans = file_link(home.path, home.path) }),
			ui.node("buttons", { key = "acts" }, {
				ui.button("Copy path", { key = "copy", size = "sm", icon = "copy", keys = { "y" }, actions = { click = "do=copy-path" } }),
				ui.button("Open folder", { key = "open", size = "sm", icon = "folder-open", keys = { "o" }, actions = { click = "do=open-folder" } }),
				ui.button("Terminal here", { key = "term", size = "sm", icon = "terminal", keys = { "t" }, actions = { click = "do=terminal" } }),
			}),
		}),
	}
	local tree = ui.node("col", { key = "contents", gap = "sm", grow = 1, basis = 0, min = { w = "40ch" } }, {
		Kit.muted("Contents", "about"),
		ui.node("tree", { key = "tree", nodes = tree_nodes(c, device, home.files, c.pane.file[device.id]) }),
	})
	local slides: { Node } = {}
	for i, photo in home.photos do
		local blob = data.blobs[photo.path]
		if blob and blob ~= "" then
			table.insert(slides, ui.node("image", {
				key = "p" .. i,
				blob = blob,
				alt = photo.name,
				title = `{photo.name} · {View.ago(photo.at, c.now)}`,
			}))
		end
	end
	if #slides == 0 then
		table.insert(children, tree)
	else
		-- The photos beside the contents where there is room, under them where there is not.
		table.insert(children, ui.node("row", { key = "body", gap = "lg", align = "start", wrap = true }, {
			tree,
			ui.node("col", { key = "photos", gap = "sm", grow = 1, basis = 0, min = { w = "44ch" }, max = { w = "76ch" } }, {
				Kit.muted(`Photos, the newest {#slides}`, "about"),
				ui.node("carousel", {
					key = "shots",
					variant = "strip",
					index = math.clamp(c.pane.photo, 0, #slides - 1),
					h = "11lines",
				}, slides),
			}),
		}))
	end
	return ui.node("col", { key = "files", gap = "md" }, children)
end

return Home
