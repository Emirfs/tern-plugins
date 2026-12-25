--!strict
-- Window half: the palette commands, the status segment, Carly's tools, and the one link the pane opens
-- that only a window can follow (`tern-boxes:terminal/<folder>`: a terminal in a box's home folder).
--
-- It never talks to the helper itself: everything goes to the host half (`cx.hosts:send`), which holds
-- the one link to it. What the status segment and Carly's context line say is the host's summary, asked
-- for every few seconds, because a formatter cannot wait for an answer.

local KIND = "boxes.panel"
local OPEN = "plugin.boxes.open"
local SUMMARY_MS = 10000
local RPC_MS = 30000
-- A board answers within a minute; a person may take longer to confirm.
local BOARD_MS = 60000
local CARLY_MS = 120000

type Args = { [string]: any }
type Summary = {
	text: string,
	tone: string?,
	context: string?,
	problem: string?,
	homes: string?,
	releases: string?,
	signingKey: boolean?,
	alone: { { pane: number, box: string } }?,
}

local summary: Summary? = nil
-- The Boxes panes that show one box alone, by pane: its id.
local alone: { [number]: string } = {}

---------------------------------------------------------------------------
-- Asking the host half

-- One helper call through the host half: `done(data, nil, cx)` or `done(nil, error, cx)`.
local function rpc(cx: WindowCx, name: string, args: Args?, timeout_ms: number?, done: (data: any, err: string?, cx: WindowCx) -> ())
	local limit = timeout_ms or RPC_MS
	cx.hosts:send(nil, { op = "rpc", name = name, args = args, timeout_ms = limit }, { timeout_ms = limit + 5000 }):next(function(answer, err, fresh)
		if not fresh then
			return
		end
		if err then
			done(nil, "The Boxes host half did not answer: " .. err, fresh)
		elseif type(answer) ~= "table" or answer.ok ~= true then
			done(nil, if type(answer) == "table" and type(answer.error) == "string" then answer.error else "The Boxes host half gave no answer.", fresh)
		else
			done(answer.data, nil, fresh)
		end
	end)
end

local function refresh(cx: WindowCx)
	cx.hosts:send(nil, { op = "summary" }):next(function(answer, err)
		local before = summary
		if not err and type(answer) == "table" and type(answer.text) == "string" then
			summary = answer
			alone = {}
			for _, entry in if type(answer.alone) == "table" then answer.alone else {} do
				alone[entry.pane] = entry.box
			end
		elseif before then
			-- It answered before and does not now: say so instead of showing an old count.
			summary = {
				text = "Boxes: no answer",
				tone = "error",
				problem = err,
				homes = before.homes,
				releases = before.releases,
				signingKey = before.signingKey,
			}
		end
		local now = summary
		if now and (not before or before.text ~= now.text or before.tone ~= now.tone) then
			tern.chrome.refresh()
		end
	end)
end

local function poll(cx: WindowCx?)
	tern.timer(SUMMARY_MS, poll)
	if cx then
		refresh(cx)
	end
end
tern.timer(300, poll)

---------------------------------------------------------------------------
-- A box beside the others

-- Adds the panes of a tab's split tree to `out`, left to right.
local function leaves(tree: any, out: { number })
	if tree.split then
		leaves(tree[1], out)
		leaves(tree[2], out)
	elseif tree.pane then
		table.insert(out, tree.pane)
	end
end

-- `tern-boxes:beside/<id>`: that box alone in a pane of its own, right of the last bot or box in the tab. A tab
-- that holds nothing else shares its width evenly; any other keeps the widths the owner gave it.
local function open_beside(cx: WindowCx, box: string)
	local kinds: { [number]: string } = {}
	for _, pane in cx.session:panes() do
		if pane.block and not pane.parked then
			kinds[pane.pane] = pane.block
			if pane.block == KIND and alone[pane.pane] == box then
				cx.layout:focus(pane.pane)
				return
			end
		end
	end
	local focused = cx.session:focused()
	local tab = focused and cx.session:tab_of(focused)
	local layout = tab and cx.session:layout(tab)
	local tiled: { number } = {}
	if layout then
		leaves(layout.root, tiled)
	end
	local last, others = focused, false
	for _, pane in tiled do
		if kinds[pane] == KIND or kinds[pane] == "bots.crew" then
			last = pane
		else
			others = true
		end
	end
	local opened = cx:new_block(KIND, { box, "only", "chat" }, "beside", { target = last, dir = "right" })
	if opened == nil then
		cx:toast("error", "Boxes could not open its pane", "Its host half is not loaded: see Preferences › Plugins.")
		return
	end
	alone[opened] = box
	if tab and not others then
		cx.layout:even(tab)
	end
end

---------------------------------------------------------------------------
-- Links

local TERMINAL = "tern-boxes:terminal/"
local BESIDE = "tern-boxes:beside/"

local function unescape(text: string): string
	return (string.gsub(text, "%%(%x%x)", function(hex: string): string
		return string.char(tonumber(hex, 16) :: number)
	end))
end

-- The pane's "Open beside", and its "Terminal here": a terminal on this machine, in the folder the link names.
tern.route.link(function(link: LinkRequest, cx: WindowCx): RouteDecision?
	if string.sub(link.url, 1, #BESIDE) == BESIDE then
		open_beside(cx, string.sub(link.url, #BESIDE + 1))
		return { handled = true }
	end
	if string.sub(link.url, 1, #TERMINAL) ~= TERMINAL then
		return nil
	end
	local cwd = unescape(string.sub(link.url, #TERMINAL + 1))
	local ok, err = pcall(function()
		cx.hosts:terminal("local", { cwd = cwd })
	end)
	if not ok then
		cx:toast("error", "Boxes: no terminal could be opened", string.match(tostring(err), "^[^\r\n]*"))
	end
	return { handled = true }
end)

tern.chrome.status(function(_pane: StatusPaneInfo): { StatusSegment }?
	local s = summary
	if not s then
		return nil
	end
	return { { text = s.text, icon = "box", tone = s.tone, command = OPEN } }
end)

---------------------------------------------------------------------------
-- The pane

-- Focuses the open pane or opens one beside the focused pane; `box` is selected in it. A pane that shows one
-- box alone is left to that box.
local function open_pane(cx: WindowCx, box: string?): boolean
	for _, pane in cx.session:panes() do
		if pane.block == KIND and not pane.parked and not alone[pane.pane] then
			cx.layout:focus(pane.pane)
			if box then
				cx.hosts:send(nil, { op = "select", box = box, pane = pane.pane })
			end
			return true
		end
	end
	if cx:new_block(KIND, if box then { box } else nil, "beside") == nil then
		cx:toast("error", "Boxes could not open its pane", "Its host half is not loaded: see Preferences › Plugins.")
		return false
	end
	return true
end

tern.command({
	id = "open",
	title = "Boxes: open",
	icon = "box",
	run = function(cx: WindowCx)
		open_pane(cx)
	end,
})

---------------------------------------------------------------------------
-- Commands that ask for a line or two

local function fail(cx: WindowCx, what: string, err: string)
	cx:toast("error", what, err)
end

-- The key leaves the helper once: it is shown here and nowhere else, and never written down. A picker
-- that closes without a choice (Escape, a click outside, another question taking its place) would lose
-- it for good, so it shows again until the key is copied or "Close without copying" is chosen.
local function show_key(cx: WindowCx, id: string, key: string)
	cx:pick({
		placeholder = `The key of {id}: shown this once`,
		action = "copy",
		items = {
			{ label = key, detail = "enter copies it", copy = true },
			{ label = "Close without copying", detail = "it cannot be read again" },
		},
	}):next(function(choice, _err, fresh)
		if not fresh then
			return
		end
		if not choice then
			show_key(fresh, id, key)
		elseif choice.copy then
			fresh:copy(key)
			fresh:toast("success", `The key of {id} is on the clipboard`, "Flash it into the board. Boxes keeps its own copy in the credential store.")
		end
	end)
end

local function add_known(cx: WindowCx, label: string)
	cx:prompt({ placeholder = `The id of {label} (as flashed into the board)`, action = "next" }):next(function(id, _err, cx2)
		if not id or id == "" or not cx2 then
			return
		end
		cx2:prompt({ placeholder = `The key of {id}: 64 hexadecimal characters`, action = "add the box" }):next(function(key, _err2, cx3)
			if not key or not cx3 then
				return
			end
			local hex = string.gsub(key, "%s", "")
			if #hex ~= 64 or string.find(hex, "%X") then
				return fail(cx3, "The box was not added", "A key is 64 hexadecimal characters.")
			end
			rpc(cx3, "add", { id = id, label = label, key = hex }, nil, function(_data, err, cx4)
				if err then
					fail(cx4, "The box was not added", err)
				else
					cx4:toast("success", `{label} was added`, `It shows as online once {id} is heard.`)
					refresh(cx4)
				end
			end)
		end)
	end)
end

local function add_generated(cx: WindowCx, label: string)
	cx:prompt({ placeholder = "Its id (empty: a new fa-… id)", action = "generate the key" }):next(function(id, _err, cx2)
		if id == nil or not cx2 then
			return
		end
		rpc(cx2, "generate", { label = label, id = if id ~= "" then id else nil }, nil, function(data, err, cx3)
			if err or type(data) ~= "table" or type(data.key) ~= "string" then
				return fail(cx3, "No box was generated", err or "The helper sent no key.")
			end
			show_key(cx3, tostring(data.id), data.key)
		end)
	end)
end

tern.command({
	id = "add",
	title = "Boxes: add a box",
	icon = "box",
	run = function(cx: WindowCx)
		cx:pick({
			placeholder = "Add a box",
			items = {
				{ label = "A box that has its id and key", detail = "type them in", generate = false },
				{ label = "A new box", detail = "generate its id and key; the key is shown once", generate = true },
			},
		}):next(function(choice, _err, cx2)
			if not choice or not cx2 then
				return
			end
			cx2:prompt({ placeholder = "A name for the box", action = "next" }):next(function(label, _err2, cx3)
				if not label or label == "" or not cx3 then
					return
				end
				if choice.generate then
					add_generated(cx3, label)
				else
					add_known(cx3, label)
				end
			end)
		end)
	end,
})

tern.command({
	id = "import",
	title = "Boxes: import devices.json",
	icon = "box",
	run = function(cx: WindowCx)
		cx:prompt({ placeholder = "Path of a devices.json (ids, labels and keys)", action = "import" }):next(function(path, _err, cx2)
			if not path or path == "" or not cx2 then
				return
			end
			rpc(cx2, "import", { path = path }, nil, function(data, err, cx3)
				if err then
					return fail(cx3, "Nothing was imported", err)
				end
				local ids: { any } = if type(data) == "table" and type(data.ids) == "table" then data.ids else {}
				cx3:toast("success", `Imported {#ids} {if #ids == 1 then "box" else "boxes"}`, table.concat(ids, ", "))
				refresh(cx3)
			end)
		end)
	end,
})

tern.command({
	id = "restart",
	title = "Boxes: restart helper",
	icon = "box",
	run = function(cx: WindowCx)
		cx.hosts:send(nil, { op = "restart" }, { timeout_ms = 120000 }):next(function(answer, err, fresh)
			if not fresh then
				return
			end
			if err or type(answer) ~= "table" or answer.ok ~= true then
				fail(fresh, "The Boxes helper did not come back", err or tostring(answer and answer.error))
			else
				fresh:toast("success", "The Boxes helper restarted")
			end
			refresh(fresh)
		end)
	end,
})

tern.command({
	id = "settings",
	title = "Boxes: settings",
	icon = "box",
	run = function(cx: WindowCx)
		local s = summary
		local homes_now, releases_now = if s then s.homes else nil, if s then s.releases else nil
		local ask_homes: PromptOptions = { value = homes_now, placeholder = "Homes folder: one folder per box is kept here", action = "next" }
		local ask_releases: PromptOptions = {
			value = releases_now,
			placeholder = "Releases folder: signed firmware images (empty: leave as it is)",
			action = "next",
		}
		local ask_key: PromptOptions = {
			placeholder = if s and s.signingKey
				then "Firmware signing key: a PEM file to replace the stored key (empty: keep it)"
				else "Firmware signing key: its PEM file (empty: none; updates stay off)",
			action = "save",
		}
		cx:prompt(ask_homes):next(function(homes, _err, cx2)
			if homes == nil or not cx2 then
				return
			end
			cx2:prompt(ask_releases):next(function(releases, _err2, cx3)
				if releases == nil or not cx3 then
					return
				end
				cx3:prompt(ask_key):next(function(key_path, _err3, cx4)
					if key_path == nil or not cx4 then
						return
					end
					-- A folder left as it was shown is not written again.
					local args: Args = {
						homes = if homes ~= "" and homes ~= homes_now then homes else nil,
						releases = if releases ~= "" and releases ~= releases_now then releases else nil,
						signingKeyPath = if key_path ~= "" then key_path else nil,
					}
					if next(args) == nil then
						return
					end
					rpc(cx4, "settings", args, nil, function(data, err, cx5)
						if err then
							return fail(cx5, "The settings were not saved", err)
						end
						local saved: Args = if type(data) == "table" then data else {}
						local key = if saved.signingKey == true then "stored" elseif saved.signingKey == false then "none" else "?"
						cx5:toast(
							"success",
							"Boxes settings saved",
							`Homes: {saved.homesDir or "?"} · Releases: {saved.releasesDir or "not set"} · Signing key: {key}`
						)
						refresh(cx5)
					end)
				end)
			end)
		end)
	end,
})

---------------------------------------------------------------------------
-- Carly

-- A box as Carly needs it: who it is and how it is doing, without the raw status and event lists.
local function brief(device: any): Args
	local info: Args = if type(device.info) == "table" then device.info else {}
	local faults: { Args } = {}
	for _, fault in if type(device.faults) == "table" then device.faults else {} do
		table.insert(faults, { code = fault.code, title = fault.title, since = fault.since, detail = fault.detail })
	end
	return {
		id = device.id,
		label = device.label,
		aliases = tern.json.array(if type(device.aliases) == "table" then device.aliases else {}),
		board = device.board,
		online = device.online,
		lastSeen = device.lastSeen,
		firmware = info.firmware,
		rssi = info.rssi,
		faults = tern.json.array(faults),
		job = device.job,
	}
end

-- Answers a Carly call with one helper call.
local function answer(call: ExportCall, cx: WindowCx, name: string, args: Args, timeout_ms: number, shape: ((data: any) -> any)?): ExportWait
	rpc(cx, name, args, timeout_ms, function(data, err)
		if err then
			call:fail(err)
		else
			local value = if shape then shape(data) else data
			call:reply(if value == nil then tern.json.null else value)
		end
	end)
	return call:wait(math.min(timeout_ms + 10000, CARLY_MS))
end

local function box_name(box: any, what: string): string
	if type(box) ~= "string" or box == "" then
		error(`{what}: name the box by its id, label or alias`, 0)
	end
	return box
end

-- Only desktop windows have Carly.
local carly = (tern :: any).carly
if carly then
	carly.export("list", {
		sig = "() -> {{id: string, label: string, aliases: {string}, board: string?, online: boolean, lastSeen: string?, "
			.. "firmware: string?, rssi: number?, faults: {{code: string, title: string, since: string?, detail: string?}}, job: table?}}",
		doc = "The ESP boxes: which are online, when each was last seen, its firmware, signal, active faults and a running firmware update.",
	}, function(cx: WindowCx, call: ExportCall): any
		return answer(call, cx, "list", {}, RPC_MS, function(data)
			local out: { Args } = {}
			for _, device in if type(data) == "table" then data else {} do
				table.insert(out, brief(device))
			end
			return tern.json.array(out)
		end)
	end)

	carly.export("status", {
		sig = "(box: string) -> {at: string, esp: table, stm: table?, stmError: string?}",
		doc = "Reads a box's status now (STATUS and STM STATUS on the board). The box is named by id, label or alias and must be online. Reads only.",
	}, function(box: any, cx: WindowCx, call: ExportCall): any
		return answer(call, cx, "status", { box = box_name(box, "status(box)") }, BOARD_MS)
	end)

	carly.export("events", {
		sig = "(box: string, limit: number?) -> {{name: string, at: string, text: string, data: table}}",
		doc = "A box's events, newest first, from its home folder: online, offline, faults, firmware, restarts. "
			.. "limit defaults to 50, at most 500. Heartbeats are left out.",
	}, function(box: any, limit: any, cx: WindowCx, call: ExportCall): any
		local args: Args = { box = box_name(box, "events(box, limit?)"), limit = if type(limit) == "number" then limit else nil }
		return answer(call, cx, "events", args, RPC_MS, function(data)
			return tern.json.array(if type(data) == "table" and type(data.events) == "table" then data.events else {})
		end)
	end)

	carly.export("command", {
		sig = "(box: string, line: string) -> any",
		doc = "Sends one command line of the firmware's list to a box (STATUS, STM STATUS, GPIO LIST, PING 1, STM RF STATUS, …) "
			.. "and returns the board's reply. A line that only reads runs at once; a line that changes the board is shown to "
			.. "the user first and is sent only if they confirm.",
	}, function(box: any, line: any, cx: WindowCx, call: ExportCall): any
		local name = box_name(box, "command(box, line)")
		if type(line) ~= "string" or line == "" then
			error("command(box, line): the line is one command, such as STATUS", 0)
		end
		local function send(fresh: WindowCx)
			rpc(fresh, "command", { box = name, cmd = line }, BOARD_MS, function(reply, err)
				if err then
					call:fail(err)
				else
					call:reply(if reply == nil then tern.json.null else reply)
				end
			end)
		end
		rpc(cx, "classify", { cmd = line }, nil, function(kind, err, cx2)
			if err then
				call:fail(err)
			elseif type(kind) ~= "table" or kind.allowed ~= true then
				call:fail(`The board does not accept "{line}".`)
			elseif kind.readOnly == true then
				send(cx2)
			else
				cx2:pick({
					placeholder = `Carly asks to send a command that changes {name}`,
					action = "decide",
					items = {
						{ label = "Do not send", detail = "nothing reaches the board" },
						{ label = `Send "{line}" to {name}`, detail = "it changes something on the board", send = true },
					},
				}):next(function(choice, _err, cx3)
					if not (choice and choice.send and cx3) then
						call:fail(`The user did not confirm "{line}": it was not sent.`)
					elseif call.cancelled then
						-- Carly's call ended while the question stood: nobody would hear the board's reply.
						cx3:toast("warning", "Carly's request expired", `"{line}" was not sent to {name}.`)
					else
						send(cx3)
					end
				end)
			end
		end)
		return call:wait(CARLY_MS)
	end)

	carly.export("news", {
		sig = "(cursor: string) -> {string}",
		doc = "What happened on the boxes since this cursor last asked, oldest first, one line per event; empty when "
			.. "nothing did. A new cursor name starts from now. Repeats of the same trouble are thinned.",
	}, function(cursor: any, cx: WindowCx, call: ExportCall): any
		if type(cursor) ~= "string" or cursor == "" then
			error("news(cursor): give the cursor a name, such as carly", 0)
		end
		return answer(call, cx, "news", { cursor = cursor }, RPC_MS, function(data)
			return tern.json.array(if type(data) == "table" and type(data.lines) == "table" then data.lines else {})
		end)
	end)

	carly.export("open", {
		sig = "(box: string?) -> boolean",
		doc = "Opens the Boxes pane (or focuses the open one) and selects the named box in it.",
	}, function(box: any, cx: WindowCx, _call: ExportCall): any
		return open_pane(cx, if type(box) == "string" and box ~= "" then box else nil)
	end)

	carly.context(function(_cx: WindowCx): string?
		return if summary then summary.context else nil
	end)
end
