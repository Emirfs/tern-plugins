--!strict
-- The Chat view of a box: its agent's conversation as the windows report it, the agent's state, and a
-- composer that writes into it (or starts it).

local Chat = require("../lib/chat")
local Kit = require("./kit")
local Line = require("../lib/line")
local Model = require("../lib/model")
local View = require("../lib/view")

local ui = tern.ui

-- Tool calls of one message that are shown; earlier ones are counted.
local TOOLS_SHOWN = 6
local STATE_DOT: { [string]: string } = { working = "pending", waiting_input = "warning", idle = "success" }

local function head(c: Kit.Ctx, device: Model.Device, agent: Chat.Agent?): Node
	local words, tone = Chat.state_words(agent)
	local where: { Span | string } = { ui.span("works in ", "muted") }
	if device.home then
		table.insert(where, ui.link(View.short_path(device.home, c.user_home), View.file_url(device.home), "path"))
	else
		table.insert(where, ui.span("a home folder it does not have yet", "muted"))
	end
	local right: { Node } = {}
	if agent and agent.state == "working" then
		table.insert(right, ui.node("spinner", { key = "state", style = "dots", label = { ui.span(words, "muted") } }))
		table.insert(right, ui.button("Stop", { key = "stop", size = "sm", icon = "stop", keys = { "x" }, actions = { click = "do=agent-stop" } }))
	else
		table.insert(right, Kit.with(ui.badge(words, tone), { key = "state" }))
	end
	if agent then
		table.insert(right, ui.button("Open its pane", { key = "open", size = "sm", icon = "open", keys = { "g" }, actions = { click = "do=agent-open" } }))
	end
	return Kit.row("head", { justify = "between", wrap = true }, {
		Kit.row("who", { gap = "md" }, {
			ui.node("avatar", {
				key = "mark",
				variant = "square",
				icon = "sparkle",
				seed = device.id,
				size = "md",
				status = if agent then STATE_DOT[agent.state] else nil,
				title = device.label .. "'s agent",
			}),
			ui.node("col", { key = "names", gap = "none" }, {
				ui.node("text", { key = "name", spans = { ui.span(device.label .. "'s agent", "strong") } }),
				ui.node("text", { key = "where", spans = where }),
			}),
		}),
		Kit.row("state", {}, right),
	})
end

local function message(path: string, index: number, m: Chat.Message, previous: Chat.Message?, label: string): Node
	local mine = m.role == "user"
	local key = "m" .. index
	local children: { Node } = {}
	local continued = previous ~= nil and previous.role == m.role
	if not mine and not continued then
		table.insert(children, ui.node("avatar", { key = "av", variant = "square", icon = "sparkle", seed = label, size = "sm" }))
	end
	local text, briefed = Chat.shown(m.text)
	-- What it did comes before what it said about it.
	if #m.tools > 0 then
		local lines: { Node } = {}
		local skipped = math.max(0, #m.tools - TOOLS_SHOWN)
		if skipped > 0 then
			table.insert(lines, ui.node("text", { key = "earlier", spans = { ui.span(`… {skipped} earlier steps`, "dim") } }))
		end
		for i = skipped + 1, #m.tools do
			table.insert(lines, ui.node("text", { key = "t" .. i, spans = { ui.span("› ", "dim"), ui.span(m.tools[i], "muted mono") } }))
		end
		table.insert(children, ui.node("col", { key = "tools", gap = "none" }, lines))
	end
	if text ~= "" then
		table.insert(children, ui.node("md", { key = "text", text = text, run = false }))
	end
	return ui.node("message", {
		key = key,
		side = if mine then "end" else "start",
		author = if mine then nil else label .. "'s agent",
		continued = continued,
		avatar = if not mine and not continued then `{path}.{key}.av` else nil,
		status = if briefed then "sent with the briefing" else nil,
	}, children)
end

local function composer(c: Kit.Ctx, device: Model.Device, talk: Model.Talk?): { Node }
	local draft = Model.draft(c.pane, device.id)
	local agent = talk and talk.agent
	local out: { Node } = {}
	if talk and talk.sending then
		table.insert(out, ui.node("spinner", { key = "note", style = "dots", label = { ui.span("Handing your message to its pane…", "muted") } }))
	elseif talk and talk.note then
		table.insert(out, ui.node("text", { key = "note", spans = { ui.span(talk.note.text, talk.note.tone) } }))
	end
	local placeholder = if not device.home
		then "This box has no home folder yet, so its agent has nowhere to work."
		elseif not c.windows then "No Tern window answers: agents are reached through a window."
		elseif agent and agent.state ~= "exited" then `Write to {device.label}'s agent…`
		else `Write to start {device.label}'s agent…`
	table.insert(
		out,
		ui.node("editor", {
			key = "draft",
			text = draft.text,
			cursor = Line.caret(draft),
			placeholder = placeholder,
			variant = "field",
			maxLines = 8,
			readonly = not device.home or not c.windows,
			aria = "Message",
			buttons = { { act = "send", text = "Send", variant = "primary", keys = { "enter" } } },
		})
	)
	return out
end

return function(c: Kit.Ctx, device: Model.Device, path: string): Node
	local talk = c.talk
	local agent = talk and talk.agent
	local children: { Node } = { head(c, device, agent) }
	-- The conversation keeps the room the pane has left over the composer.
	local lines = math.max(8, c.rows - 19)
	if not agent then
		local where = if device.home then View.short_path(device.home, c.user_home) else "its home folder"
		table.insert(
			children,
			ui.node("empty", {
				key = "log",
				icon = "sparkle",
				title = `{device.label} has no agent yet`,
				text = `Its agent works in {where}: it reads the notebook, its memory and the protocol cards there, reaches the board through the boxes tools, and keeps what it learns. Write to it below, or start from one of these.`,
			})
		)
		local items: { { [string]: any } } = {}
		for i, text in Chat.SUGGESTIONS do
			table.insert(items, { id = tostring(i), text = text, keys = if c.pane.focus == "draft" then tern.json.array({}) else nil })
		end
		table.insert(children, ui.node("suggestions", { key = "ideas", variant = "rows", items = items }))
	else
		local log: { Node } = {}
		local messages: { Chat.Message } = if talk then talk.messages else {}
		for i, m in messages do
			table.insert(log, message(path .. ".log", i, m, messages[i - 1], device.label))
		end
		if #messages == 0 then
			if agent.last and agent.last ~= "" then
				table.insert(log, message(path .. ".log", 1, { role = "assistant", text = agent.last, tools = {} }, nil, device.label))
			end
			local readable = Chat.is_omp(agent.command) or agent.session ~= nil
			if readable and not (talk and talk.read) then
				-- A window reads it on its next round.
				table.insert(log, ui.node("spinner", { key = "quiet", style = "dots", label = { ui.span("Reading its conversation…", "muted") } }))
			else
				local quiet = if readable
					then "Nothing was said in this conversation yet."
					else "This agent keeps its conversation in its own pane: only its last message can be read here."
				table.insert(log, ui.node("empty", { key = "quiet", variant = "inline", icon = "info", text = quiet }, {
					ui.button("Open its pane", { key = "open", size = "sm", variant = "quiet", actions = { click = "do=agent-open" } }),
				}))
			end
		end
		if agent.state == "waiting_input" then
			table.insert(log, ui.node("empty", { key = "asks", variant = "inline", icon = "help", tone = "warning", title = "It waits for your answer", text = "Its question is in its pane." }, {
				ui.button("Open its pane", { key = "open", size = "sm", variant = "quiet", actions = { click = "do=agent-open" } }),
			}))
		elseif agent.error and agent.error ~= "" then
			table.insert(log, ui.node("empty", { key = "asks", variant = "inline", icon = "warn", tone = "error", title = "A message did not reach it", text = agent.error }))
		end
		table.insert(children, ui.node("scroll", { key = "log", stick = "end", noun = { "message", "messages" }, max = { h = `{lines}lines` } }, log))
	end
	for _, node in composer(c, device, talk) do
		table.insert(children, node)
	end
	return ui.node("col", { key = "chat", gap = "md" }, children)
end
