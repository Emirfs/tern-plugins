--!strict
-- What every view of the pane builds with: the context a view is drawn from, and small node helpers.

local Model = require("../lib/model")
local View = require("../lib/view")

local ui = tern.ui

local Kit = {}

-- Everything a view is drawn from, gathered once per render.
export type Ctx = {
	pane: Model.Pane,
	state: Model.State?,
	-- Why the helper does not answer, and in how many seconds it is tried again.
	problem: string?,
	retry_in: number?,
	-- What the helper says is wrong with its files.
	health: { string },
	-- The boxes the filter leaves, and the selected one with what was read about it.
	shown: { Model.Device },
	device: Model.Device?,
	data: Model.BoxData?,
	-- The selected box's bot, as the Bots plugin's files have it.
	crew: Model.BotView?,
	faults: { [string]: Model.FaultInfo },
	-- Seconds since 1970.
	now: number,
	-- The pane has room for the boxes beside the selected one.
	wide: boolean,
	cols: number,
	rows: number,
	user_home: string?,
}

-- Under this many columns the heads keep to their names, states and controls: three panes share a screen.
Kit.SLIM_COLS = 100

function Kit.with(node: Node, props: { [string]: any }): Node
	local p: { [string]: any } = node.p or {}
	for k, v in props do
		p[k] = v
	end
	node.p = p
	return node
end

--- A moment given in seconds since 1970 on the local clock: the hour today, the date too on another day.
function Kit.time(at: number, now: number): string
	return View.clock(os.date("!%Y-%m-%dT%H:%M:%SZ", at), now)
end

function Kit.muted(text: string, key: string?): Node
	return ui.node("text", { key = key, spans = { ui.span(text, "muted") } })
end

function Kit.row(key: string, props: { [string]: any }, children: { Node }): Node
	local p: { [string]: any } = { key = key, gap = "sm", align = "center" }
	for k, v in props do
		p[k] = v
	end
	return ui.node("row", p, children)
end

function Kit.col(key: string, props: { [string]: any }, children: { Node }): Node
	local p: { [string]: any } = { key = key, gap = "md" }
	for k, v in props do
		p[k] = v
	end
	return ui.node("col", p, children)
end

-- A key as a button shows it: keycaps upper-case a letter, so a shifted one says so.
function Kit.keycaps(key: string): { string }
	if #key == 1 and key ~= string.lower(key) then
		return { "shift", string.lower(key) }
	end
	return { key }
end

export type Hint = { keys: { string }, what: string }

--- The page's keys as a muted line with keycaps.
function Kit.legend(hints: { Hint }): Node
	local spans: { Span | string } = {}
	for _, hint in hints do
		for _, k in hint.keys do
			table.insert(spans, ui.span(k, "key"))
		end
		table.insert(spans, ui.span(" " .. hint.what .. "   ", "muted"))
	end
	return ui.node("text", { key = "keys", spans = spans })
end

--- A view whose data is on its way, in the view's place.
function Kit.loading(key: string, shape: string, count: number?): Node
	return ui.node("skeleton", { key = key, shape = shape, rows = count, lines = count, tiles = count })
end

--- A card whose `end` child is named by its own id: `path` is the card's node id.
function Kit.card(path: string, head: Spans, props: { [string]: any }, tail: Node?, body: { Node }): Node
	local children: { Node } = {}
	local p: { [string]: any } = { head = head }
	for k, v in props do
		p[k] = v
	end
	if tail then
		table.insert(children, Kit.with(tail, { key = "end" }))
		p["end"] = path .. ".end"
	end
	for _, child in body do
		table.insert(children, child)
	end
	return ui.node("card", p, children)
end

--- What a view shows instead of its data when the helper could not read it; `path` is the card's node id.
function Kit.failed(path: string, what: string, why: string): Node
	local retry = ui.button("Retry", { size = "sm", icon = "repeat", keys = { "r" }, actions = { click = "refresh" } })
	return Kit.card(path, what, { key = string.match(path, "([^%.]+)$") or path, tone = "error", icon = "warn" }, retry, {
		Kit.with(ui.code(why), { key = "why" }),
	})
end

return Kit
