--!strict
-- The `panel` block and the host half's link to the helper.
--
-- One `lib/client` follows the helper's state by long poll for as long as the plugin is loaded; every open
-- pane draws from that one state, and the window half asks through `cx.hosts:send`. What a view shows beyond
-- the state (a box's home, its wire, its signal's history) is read from the helper while that view shows.
--
-- The pane is one page: the boxes on the left, the selected box on the right in six views (`ui/`). It takes
-- text itself: `input` and `editor` nodes the block edits from its `key` handler. Anything that changes a
-- board is shown first, exactly as it will be sent, and sent once after enter.
--
-- A box's agent is its bot: the bot of the Bots plugin the person picked for it, else the one whose folder is
-- the box's home folder. This half
-- reads what Bots writes about it (its directory, the bot's conversation and activity) from the folder
-- `bots` beside this plugin's data, and writes to the bot through the files Bots takes from other programs
-- (`lib/bot`). Nothing here starts, asks, stops or reads an agent.

local Bot = require("./lib/bot")
local ChatView = require("./ui/chat")
local Client = require("./lib/client")
local Control = require("./ui/control")
local Home = require("./ui/home")
local Kit = require("./ui/kit")
local Line = require("./lib/line")
local Model = require("./lib/model")
local Page = require("./ui/page")
local Status = require("./ui/status")
local View = require("./lib/view")

type Device = Model.Device
type State = Model.State
type Pane = Model.Pane
type Args = { [string]: any }
type Done = (data: any) -> ()

local ui = tern.ui

local TICK_MS = 1000
local EVENTS_STEP = 50
local EVENTS_MAX = 500
-- A pane this wide shows the boxes beside the selected one; a narrower one folds them into a select.
local WIDE_COLS = 170
-- How old what was read from the helper may get while its view shows, in ms.
local FRESH = { home = 15000, card = 30000, journal = 15000, doc = 15000, signal = 60000, releases = 60000, wire = 2000 }
local PHOTOS_SHOWN = 6
local PHOTO_BYTES = 4 * 1024 * 1024
local PHOTO_MIME: { [string]: string } = { jpg = "image/jpeg", jpeg = "image/jpeg", png = "image/png", webp = "image/webp", gif = "image/gif" }
-- How old what was read of the Bots plugin's files may get while its view shows, in ms. Tern cannot say when
-- a file changed: a file is read again when the directory changed or this long passed, and taken in again
-- only when its text differs.
local BOTS = { directory = 1000, chat = 2000, activity = 5000 }
local DIRECTORY_BYTES = 1024 * 1024
local BOT_FILE_BYTES = 4 * 1024 * 1024
local WINDOWS = tern.runtime.os == "windows"
local COMMANDS_KEPT = 50

local state: State? = nil
local panes: { [number]: Pane } = {}
local ticking = false
-- What was read about each box, by id.
local boxes: { [string]: Model.BoxData } = {}
local faults: { [string]: Model.FaultInfo } = {}
local faults_asked = false

-- The bots: what the Bots plugin's directory lists, what was read of a bot's two files, the messages written
-- for a bot that Bots has not taken yet, and the bots being made.
local crew: { there: boolean, bots: { Bot.Entry }?, text: string?, at: number?, rev: number } = { there = false, rev = 0 }
type BotFiles = {
	rows: { Bot.Row },
	acts: { Bot.Act },
	chat_text: string?,
	chat_at: number?,
	chat_rev: number?,
	act_text: string?,
	act_at: number?,
	act_rev: number?,
}
local read_of: { [string]: BotFiles } = {}
local sent: { Model.Sent } = {}
local making: { [string]: Model.Making } = {}
local write_seq = 0
-- The bot the person picked for a box, by box id: kept in the plugin's store, read when first needed.
local picks: { [string]: string }? = nil

local function trim(text: string): string
	return string.match(text, "^%s*(.-)%s*$") or ""
end

---------------------------------------------------------------------------
-- The helper

-- Draws every open pane again; a pane whose block ended is forgotten.
local function render_all()
	local live: { [number]: boolean } = {}
	for _, pane in tern.pane.list() do
		live[pane.pane] = true
	end
	for id, pane in panes do
		if live[id] then
			pane.cx:render()
		else
			panes[id] = nil
		end
	end
end

local function device_of(id: string?): Device?
	if state and id then
		for _, device in state.devices do
			if device.id == id then
				return device
			end
		end
	end
	return nil
end

local function data_of(id: string): Model.BoxData
	local data = boxes[id]
	if not data then
		data = Model.box_data()
		boxes[id] = data
	end
	return data
end

local function shown_boxes(pane: Pane): { Device }
	return if state then View.filter(state.devices, pane.filter.text) else {}
end

local function settle_selection(pane: Pane)
	local s = state
	if not s then
		return
	end
	-- A wanted box is looked for in the first state that arrives, and not again: a name nothing
	-- answers to must not move the selection later.
	local wanted = View.find(s, pane.want)
	pane.want = nil
	if wanted then
		pane.selected = wanted.id
	end
	local shown = shown_boxes(pane)
	for _, device in shown do
		if device.id == pane.selected then
			return
		end
	end
	pane.selected = if shown[1] then shown[1].id elseif s.devices[1] then s.devices[1].id else nil
end

local client = Client.new({
	run = function(argv, opts, cb)
		tern.process.run(argv, { cwd = opts.cwd, timeout_ms = opts.timeout_ms }, function(result)
			cb(result)
		end)
	end,
	fetch = function(url, opts, cb)
		tern.fetch(url, { method = opts.method, headers = opts.headers, body = opts.body, timeout_ms = opts.timeout_ms }, function(result)
			cb(result)
		end)
	end,
	timer = function(ms, fn)
		tern.timer(ms, function()
			fn()
		end)
	end,
	exists = tern.fs.exists,
	read = function(path)
		local ok, text = pcall(tern.fs.read, path, 64 * 1024)
		return if ok then text else nil
	end,
	getenv = tern.getenv,
	encode = function(value)
		return tern.json.encode(value)
	end,
	decode = tern.json.decode,
	now = tern.now,
	dir = tern.plugin.dir,
	data = tern.plugin.data,
	windows = tern.runtime.os == "windows",
	on_state = function(next_state)
		state = next_state
		local there: { [string]: boolean } = {}
		for _, device in next_state.devices do
			there[device.id] = true
		end
		for id in boxes do
			if not there[id] then
				boxes[id] = nil
			end
		end
		for _, pane in panes do
			settle_selection(pane)
		end
		render_all()
	end,
	on_change = render_all,
})

-- Reads something from the helper into `slot` unless it is on its way or fresh enough. What was read
-- before stays on screen while the next read runs, and when that one fails.
local function load<T>(slot: Model.Loaded<T>, fresh_ms: number, op: string, args: Args, shape: (data: any) -> T?)
	if slot.loading or client.problem then
		return
	end
	local at = slot.at
	if at and tern.now() - at < fresh_ms then
		return
	end
	slot.loading = true
	client.rpc(op, args, function(data, err)
		slot.loading = false
		slot.at = tern.now()
		local value = if err then nil else shape(data)
		if value ~= nil then
			slot.value, slot.error = value, nil
		elseif slot.value == nil then
			slot.error = err or `The helper's answer to "{op}" was not what the pane reads.`
		end
		render_all()
	end)
end

local function table_or_nil(data: any): any
	return if type(data) == "table" then data else nil
end

-- Has what was read about a box read again the next time its view draws.
local function stale(id: string)
	local data = boxes[id]
	if not data then
		return
	end
	data.home.at, data.signal.at, data.wire.at, data.releases.at = nil, nil, nil, nil
	for _, group in { data.cards, data.journal, data.docs } :: { { [string]: Model.Loaded<any> } } do
		for _, slot in group do
			slot.at = nil
		end
	end
end

-- Sends the pictures of a home's newest photos to the pane.
local function load_photos(pane: Pane, data: Model.BoxData, home: Model.Home)
	for i = 1, math.min(#home.photos, PHOTOS_SHOWN) do
		local photo = home.photos[i]
		local mime = PHOTO_MIME[string.lower(string.match(photo.name, "%.(%w+)$") or "")]
		if mime and not data.blobs[photo.path] and photo.size <= PHOTO_BYTES then
			local ok, bytes = pcall(tern.fs.read, photo.path, PHOTO_BYTES)
			if ok and type(bytes) == "string" and #bytes > 0 then
				data.blobs[photo.path] = pane.cx:blob(bytes, mime)
			else
				-- Not asked for again on every draw.
				data.blobs[photo.path] = ""
			end
		end
	end
end

-- Asks the helper for what the pane's view shows and does not have, or has had for too long.
local function need(pane: Pane)
	local device = device_of(pane.selected)
	if not device then
		return
	end
	if not faults_asked and not client.problem then
		faults_asked = true
		client.rpc("faults", {}, function(data, err)
			if not err and type(data) == "table" and type(data.faults) == "table" then
				faults = data.faults
				render_all()
			else
				faults_asked = false
			end
		end)
	end
	local id = device.id
	local data = data_of(id)
	local view = pane.view
	-- The overview also counts the protocol cards for their tab.
	local home_views = view == "protocols" or view == "work" or view == "files"
	if device.home then
		load(data.home, if home_views then FRESH.home else 10 * FRESH.home, "home", { box = id }, table_or_nil)
	end
	local home = data.home.value
	if view == "status" then
		load(data.signal, FRESH.signal, "history", { box = id, hours = 6 }, table_or_nil)
		if state and state.releasesDir then
			load(data.releases, FRESH.releases, "releases", { box = id }, function(answer)
				return if type(answer) == "table" and type(answer.releases) == "table" then answer.releases else nil
			end)
		end
	elseif view == "control" then
		load(data.wire, FRESH.wire, "traffic", { box = id, limit = 300 }, function(answer)
			return if type(answer) == "table" and type(answer.lines) == "table" then answer else nil
		end)
	elseif view == "protocols" and home then
		local card = Home.card(pane, id, home)
		if card then
			local slot = data.cards[card.id]
			if not slot then
				slot = { loading = false }
				data.cards[card.id] = slot
			end
			load(slot, FRESH.card, "card", { box = id, id = card.id }, table_or_nil)
		end
	elseif view == "work" and home then
		-- The journal shows only while the home has days of it.
		if not table.find(Model.work_shown(home), pane.work) then
			pane.work = Model.WORK[1]
		end
		if pane.work == "activity" then
			-- Read from the Bots plugin's files, not from the helper.
		elseif pane.work == "journal" then
			local day = Home.day(pane, id, home)
			if day then
				local slot = data.journal[day]
				if not slot then
					slot = { loading = false }
					data.journal[day] = slot
				end
				load(slot, FRESH.journal, "journal", { box = id, day = day }, table_or_nil)
			end
		else
			local name = Model.WORK_FILES[pane.work]
			local slot = data.docs[name]
			if not slot then
				slot = { loading = false }
				data.docs[name] = slot
			end
			load(slot, FRESH.doc, "document", { box = id, name = name }, table_or_nil)
		end
	elseif view == "files" and home then
		load_photos(pane, data, home)
	end
end

-- Relative times keep counting, and what a view shows is read again, while a pane is open.
local function tick()
	if next(panes) == nil then
		ticking = false
		return
	end
	render_all()
	tern.timer(TICK_MS, function()
		tick()
	end)
end

---------------------------------------------------------------------------
-- Telling the person

local function say(pane: Pane, level: "error" | "info", text: string)
	pane.notice = { level = level, text = text }
end

local function close_layers(pane: Pane)
	pane.form, pane.pick, pane.confirm, pane.menu = nil, nil, nil, nil
	if pane.focus == "form" then
		pane.focus = nil
	end
end

-- One call to the helper; its error, if any, lands in the pane.
local function call(pane: Pane, busy: string, op: string, args: Args, timeout_ms: number?, done: Done)
	pane.busy = busy
	pane.notice = nil
	client.rpc(op, args, function(data, err)
		pane.busy = nil
		if err then
			say(pane, "error", err)
		else
			done(data)
		end
		if panes[pane.cx.pane] == pane then
			pane.cx:render()
		end
	end, timeout_ms)
end

-- A call that needs the board: refused here when the box is offline (it may have gone since the action
-- was chosen), and the wire is read again once the board answered.
local function board_call(pane: Pane, device: Device, busy: string, op: string, args: Args, timeout_ms: number?, done: Done)
	local fresh = device_of(device.id)
	if not fresh then
		return say(pane, "error", "That box is no longer in the list.")
	end
	local offline = View.offline_reason(fresh, os.time())
	if offline then
		return say(pane, "error", offline)
	end
	pane.busy = busy
	pane.notice = nil
	client.rpc(op, args, function(data, err)
		pane.busy = nil
		local kept = boxes[device.id]
		if kept then
			kept.wire.at = nil
		end
		if err then
			say(pane, "error", err)
		else
			done(data)
		end
		if panes[pane.cx.pane] == pane then
			pane.cx:render()
		end
	end, timeout_ms or 60000)
end

-- A question before something changes a board: nothing is sent until enter.
local function confirm(pane: Pane, device: Device, c: { title: string, lines: { string }, note: string?, go: string, stay: string?, danger: boolean?, board: boolean?, run: () -> () })
	pane.form, pane.pick, pane.menu = nil, nil, nil
	pane.focus = nil
	pane.confirm = {
		box = device.id,
		title = c.title,
		lines = c.lines,
		note = c.note,
		go = c.go,
		stay = c.stay or "Cancel",
		danger = c.danger == true,
		board = c.board ~= false,
		run = c.run,
	}
end

local function form(pane: Pane, f: { id: string, box: string?, title: string, note: string?, go: string, fields: { { id: string, label: string, hint: string?, placeholder: string?, secret: boolean?, mono: boolean?, value: string? } }, submit: (values: { [string]: string }) -> () })
	close_layers(pane)
	local fields: { Model.Field } = {}
	for _, field in f.fields do
		table.insert(fields, {
			id = field.id,
			label = field.label,
			hint = field.hint,
			placeholder = field.placeholder,
			secret = field.secret,
			mono = field.mono,
			line = Line.new(field.value),
		})
	end
	pane.form = { id = f.id, box = f.box, title = f.title, note = f.note, fields = fields, at = 1, go = f.go, submit = f.submit }
	pane.focus = "form"
end

local function open_file(pane: Pane, path: string?)
	if path then
		pane.cx:open(path)
	else
		say(pane, "error", "There is no file to open yet.")
	end
end

---------------------------------------------------------------------------
-- A box's bot

-- The files of the Bots plugin's data folder. A fake helper names a made-up one in its state (`fixtureBots`),
-- so that a test never reads or writes the real one.
local function bot_files()
	local fixture = state and (state :: any).fixtureBots
	return Bot.files(if type(fixture) == "string" and fixture ~= "" then fixture else Bot.data(tern.plugin.data))
end

local function read_text(path: string, max: number): string?
	local ok, text = pcall(tern.fs.read, path, max)
	return if ok and type(text) == "string" then text else nil
end

local function there(path: string): boolean
	local ok, exists = pcall(tern.fs.exists, path)
	return ok and exists == true
end

local function first_line(value: any): string
	return string.match(tostring(value), "^[^\r\n]*") or ""
end

-- Reads the directory again when it is due. A text that is no directory (caught half written) keeps the
-- last one that was.
local function read_directory()
	local now = tern.now()
	if crew.at and now - crew.at < BOTS.directory then
		return
	end
	crew.at = now
	local file = bot_files().directory
	local text = read_text(file, DIRECTORY_BYTES)
	if not text then
		if not there(file) then
			crew.there, crew.bots, crew.text = false, nil, nil
		end
		return
	end
	crew.there = true
	if text ~= crew.text then
		local bots = Bot.directory(text, tern.json.decode)
		if bots then
			crew.bots, crew.text = bots, text
			crew.rev += 1
		end
	end
end

local function picked(): { [string]: string }
	if picks then
		return picks
	end
	local kept: { [string]: string } = {}
	local ok, stored = pcall(tern.kv.get, "bots")
	if ok and type(stored) == "table" then
		for id, handle in stored do
			if type(id) == "string" and type(handle) == "string" then
				kept[id] = handle
			end
		end
	end
	picks = kept
	return kept
end

-- The box's bot: the one picked for it while the directory lists that bot, else the one whose folder is
-- the box's home. A pick is never forgotten because the directory was missing for a moment.
local function bot_of(device: Device?): Bot.Entry?
	if not device then
		return nil
	end
	return (Bot.of(crew.bots, picked()[device.id], device.home, WINDOWS))
end

local function pick_bot(device: Device, handle: string?)
	local kept = picked()
	kept[device.id] = handle :: string
	pcall(tern.kv.set, "bots", kept)
end

local function files_of(handle: string): BotFiles
	local slot = read_of[handle]
	if not slot then
		slot = { rows = {}, acts = {} }
		read_of[handle] = slot
	end
	return slot
end

-- What became of what this half wrote: a wake file that is gone was taken, one that is still there after a
-- while was not; a request's answer says whether the bot was made.
local function follow_written()
	local now = tern.now()
	for i = #sent, 1, -1 do
		local message = sent[i]
		if not there(message.file) then
			table.remove(sent, i)
			-- Its entry is in the conversation now.
			files_of(message.handle).chat_at = nil
			crew.at = nil
		elseif now - message.at >= Bot.NOT_TAKEN_MS then
			message.lost = true
		end
	end
	for id, made in making do
		if made.answer then
			local text = read_text(made.answer, DIRECTORY_BYTES)
			local answer = text and Bot.answer(text, tern.json.decode)
			if answer then
				pcall(tern.fs.remove, made.answer)
				crew.at = nil
				if answer.ok then
					making[id] = nil
				else
					making[id] = { at = made.at, error = answer.error or "The Bots plugin made no bot and did not say why." }
				end
			elseif now - made.at >= Bot.ANSWER_MS then
				if made.request then
					pcall(tern.fs.remove, made.request)
				end
				making[id] = {
					at = made.at,
					error = "The Bots plugin did not answer within 20 seconds, so no bot was made. It answers while Tern runs with the Bots plugin on.",
				}
			end
		end
	end
end

-- Reads what the pane's view shows of the selected box's bot: its conversation for Chat, what it did for
-- Work's Activity.
local function read_bot(pane: Pane, device: Device)
	read_directory()
	follow_written()
	read_directory()
	local bot = bot_of(device)
	if not bot then
		return
	end
	local slot = files_of(bot.handle)
	local files = bot_files()
	local now = tern.now()
	if pane.view == "chat" and (slot.chat_rev ~= crew.rev or not slot.chat_at or now - slot.chat_at >= BOTS.chat) then
		slot.chat_at, slot.chat_rev = now, crew.rev
		local text = read_text(files.chat(bot.handle), BOT_FILE_BYTES) or ""
		if text ~= slot.chat_text then
			slot.chat_text, slot.rows = text, Bot.chat(text, tern.json.decode)
		end
	elseif pane.view == "work" and pane.work == "activity" and (slot.act_rev ~= crew.rev or not slot.act_at or now - slot.act_at >= BOTS.activity) then
		slot.act_at, slot.act_rev = now, crew.rev
		local text = read_text(files.activity(bot.handle), BOT_FILE_BYTES) or ""
		if text ~= slot.act_text then
			slot.act_text, slot.acts = text, Bot.activity(text, tern.json.decode)
		end
	end
end

local function fresh_id(): string
	write_seq += 1
	return Bot.id(os.time(), (write_seq * 4099 + math.random(0, 4098)) % 0x10000)
end

-- Says `text` to the box's bot as the owner (with `ask`, as the answer to that question): a wake file the
-- Bots plugin takes. Tern cannot rename a file, so it is written in one write under its final name.
local function write_bot(pane: Pane, device: Device, text: string, ask: string?): boolean
	local bot = bot_of(device)
	if not bot then
		return false
	end
	local files = bot_files()
	local id = fresh_id()
	local file = files.wake(id)
	local ok, err = pcall(function()
		tern.fs.mkdir(files.wake_dir)
		tern.fs.write(file, Bot.wake_text(id, bot.handle, text, ask))
	end)
	if not ok then
		say(pane, "error", "The message could not be written for the Bots plugin: " .. first_line(err))
		return false
	end
	table.insert(sent, { id = id, box = device.id, handle = bot.handle, text = text, ask = ask, at = tern.now(), file = file })
	return true
end

local function send_chat(pane: Pane, device: Device)
	local draft = Model.draft(pane, device.id)
	local text = trim(draft.text)
	local bot = bot_of(device)
	if text == "" or not bot then
		return
	end
	-- What is written while a question is open answers it.
	if write_bot(pane, device, text, bot.ask and bot.ask.id) then
		Line.set(draft, "")
	end
end

-- Answers the bot's open question with its choice number `n`, once.
local function answer_choice(pane: Pane, device: Device, n: number)
	local bot = bot_of(device)
	local ask = bot and bot.ask
	local choice = ask and ask.choices[n]
	if not ask or not choice then
		return
	end
	for _, message in sent do
		if message.ask == ask.id then
			return
		end
	end
	write_bot(pane, device, choice, ask.id)
end

-- Takes back a message the Bots plugin did not take: its file goes, its text is the draft again.
local function unsend(pane: Pane, id: string)
	for i, message in sent do
		if message.id == id then
			pcall(tern.fs.remove, message.file)
			table.remove(sent, i)
			local draft = Model.draft(pane, message.box)
			if draft.text == "" and not message.ask then
				Line.set(draft, message.text)
			end
			return
		end
	end
end

-- Asks the Bots plugin to make the box's bot: named after the box, working in its home.
local function give_bot(pane: Pane, device: Device)
	local home = device.home
	local waiting = making[device.id]
	if not home then
		return say(pane, "error", `{device.label} has no home folder yet, so a bot has nowhere to work.`)
	elseif not crew.there or bot_of(device) or (waiting and waiting.answer) then
		return
	end
	local files = bot_files()
	local id = fresh_id()
	local request = files.request(id)
	local ok, err = pcall(function()
		tern.fs.mkdir(files.requests_dir)
		tern.fs.write(request, Bot.create_text(device, home, device.port))
	end)
	if ok then
		making[device.id] = { at = tern.now(), request = request, answer = files.answer(id) }
	else
		making[device.id] = { at = tern.now(), error = "The request could not be written for the Bots plugin: " .. first_line(err) }
	end
end

-- What the views show of the box's bot.
local function bot_view(device: Device): Model.BotView
	local bot = bot_of(device)
	local slot = bot and read_of[bot.handle]
	local waiting: { Model.Sent } = {}
	for _, message in sent do
		if message.box == device.id then
			table.insert(waiting, message)
		end
	end
	local _, by_hand = Bot.of(crew.bots, picked()[device.id], device.home, WINDOWS)
	return {
		there = crew.there,
		bot = bot,
		picked = by_hand,
		elsewhere = bot ~= nil and not Bot.same_folder(bot.folder, device.home, WINDOWS),
		listed = if crew.bots then #crew.bots else 0,
		rows = if slot then slot.rows else {},
		read = slot ~= nil and slot.chat_text ~= nil,
		acts = if slot then slot.acts else {},
		acts_read = slot ~= nil and slot.act_text ~= nil,
		sent = waiting,
		making = making[device.id],
	}
end

---------------------------------------------------------------------------
-- Acting on a box

local function send_command(pane: Pane, device: Device, cmd: string)
	board_call(pane, device, `Sending "{cmd}" to {device.label}…`, "command", { box = device.id, cmd = cmd }, 60000, function()
		if pane.view ~= "control" then
			say(pane, "info", `{device.label} answered "{cmd}": its reply is on the wire in Control.`)
		end
	end)
end

-- A typed command line: read-only ones go out at once, one that changes the board asks first.
local function submit_command(pane: Pane, device: Device)
	local cmd = trim(pane.command.text)
	if cmd == "" then
		return
	end
	local offline = View.offline_reason(device, os.time())
	if offline then
		return say(pane, "error", offline)
	end
	-- The helper knows the firmware's command list: which lines it accepts and which only read.
	call(pane, `Checking "{cmd}"…`, "classify", { cmd = cmd }, nil, function(data)
		if type(data) ~= "table" or data.allowed ~= true then
			return say(pane, "error", `The board does not accept "{cmd}".`)
		end
		if pane.sent[#pane.sent] ~= cmd then
			table.insert(pane.sent, cmd)
			while #pane.sent > COMMANDS_KEPT do
				table.remove(pane.sent, 1)
			end
		end
		pane.sent_at = nil
		Line.set(pane.command, "")
		if data.readOnly == true then
			return send_command(pane, device, cmd)
		end
		confirm(pane, device, {
			title = `Send this command to {device.label}?`,
			lines = { cmd },
			note = "It changes something on the board.",
			go = "Send",
			run = function()
				send_command(pane, device, cmd)
			end,
		})
	end)
end

local function wifi_read(pane: Pane, device: Device, op: string, busy: string)
	board_call(pane, device, busy, "request", { box = device.id, message = { type = "wifi", op = op } }, 60000, function() end)
end

local function wifi_form(pane: Pane, device: Device, op: string, title: string, note: string, go: string, with_password: boolean)
	local fields = { { id = "ssid", label = "Network name (SSID)", placeholder = "as the box has it saved", value = nil :: string?, secret = nil :: boolean?, hint = nil :: string? } }
	if with_password then
		fields[1].placeholder = "the network's name"
		table.insert(fields, { id = "pass", label = "Password", placeholder = "empty for an open network", secret = true, hint = "It goes to the board in an encrypted envelope and is kept nowhere else." })
	end
	form(pane, {
		id = "wifi-" .. op,
		box = device.id,
		title = title,
		go = "Next",
		fields = fields,
		submit = function(values)
			local ssid = trim(values.ssid)
			if ssid == "" then
				return say(pane, "error", "A network needs its name.")
			end
			local message: Args = { type = "wifi", op = op, ssid = ssid }
			if with_password and values.pass ~= "" then
				message.pass = values.pass
			end
			confirm(pane, device, {
				title = title .. "?",
				lines = { `wifi {op} "{ssid}"` .. (if message.pass then " with the password as typed" else "") },
				note = note,
				go = go,
				run = function()
					board_call(pane, device, `{device.label}: wifi {op} "{ssid}"…`, "request", { box = device.id, message = message }, 60000, function()
						say(pane, "info", `{device.label} took it: wifi {op} "{ssid}".`)
					end)
				end,
			})
		end,
	})
end

local function pick_release(pane: Pane, device: Device)
	if state and not state.signingKey then
		return say(pane, "error", `No firmware signing key is stored, so no update can be signed: give its PEM file in "Boxes: settings".`)
	end
	local pick: Model.Pick = {
		id = "release",
		box = device.id,
		title = `Firmware for {device.label}`,
		items = {},
		at = 1,
		loading = "Reading the releases…",
		empty = if state and state.releasesDir
			then `No firmware release in {state.releasesDir} fits {device.label}.`
			else `No releases folder is set (command "Boxes: settings").`,
		choose = function(choice)
			local release = choice.value
			confirm(pane, device, {
				title = `Update the {release.kind} firmware of {device.label}?`,
				lines = { `{release.kind} {release.target} {release.version} ({View.size(release.size)})`, tostring(release.path) },
				note = "The box restarts into the new firmware; a failed update goes back to the last good one where the board can.",
				go = "Update",
				run = function()
					local args = { box = device.id, kind = release.kind, path = release.path, version = release.version }
					board_call(pane, device, `Starting the update of {device.label}…`, "firmware", args, 60000, function()
						say(pane, "info", `The update of {device.label} started; its progress shows under Firmware.`)
					end)
				end,
			})
		end,
	}
	close_layers(pane)
	pane.pick = pick
	client.rpc("releases", { box = device.id }, function(data, err)
		if pane.pick ~= pick then
			return
		end
		pick.loading = nil
		if err then
			pane.pick = nil
			say(pane, "error", err)
		else
			local running = View.running(device)
			for i, release in if type(data) == "table" and type(data.releases) == "table" then data.releases else {} do
				local now = running[release.kind]
				table.insert(pick.items, {
					id = "r" .. i,
					label = `{release.kind} {release.target} {release.version}`,
					detail = (if View.newer(release.version, now) then "newer" elseif now == release.version then "running now" else "not newer")
						.. ` · {View.size(release.size)}`,
					icon = "cpu",
					value = release,
				})
			end
		end
		render_all()
	end)
end

local function pick_board(pane: Pane, device: Device)
	local items: { Model.Choice } = {}
	for _, board in View.BOARDS do
		table.insert(items, { id = board, label = View.BOARD_NAMES[board] or board, detail = board, icon = "cpu", value = board })
	end
	table.insert(items, { id = "none", label = "Not set", detail = "forget the board", value = tern.json.null })
	close_layers(pane)
	pane.pick = {
		id = "board",
		box = device.id,
		title = `The board behind {device.label}`,
		items = items,
		at = table.find(View.BOARDS, device.board or "") or #items,
		choose = function(choice)
			call(pane, `Saving the board of {device.label}…`, "rename", { box = device.id, board = choice.value }, nil, function()
				pane.cx:toast("success", `{device.label}: {choice.label}`)
			end)
		end,
	}
end

local function pick_port(pane: Pane, device: Device)
	local pick: Model.Pick = {
		id = "port",
		box = device.id,
		title = `Serial port of {device.label}`,
		note = "What the board prints on USB then shows on its wire, and it can be restarted from here.",
		items = {},
		at = 1,
		loading = "Listing the serial ports…",
		empty = "This computer has no serial port now: plug the board in.",
		choose = function(choice)
			call(pane, `Linking {device.label}…`, "link", { box = device.id, port = choice.value }, nil, function()
				stale(device.id)
				pane.cx:toast("success", if choice.value ~= tern.json.null then `{device.label} is on {choice.label}` else `{device.label} has no serial port now`)
			end)
		end,
	}
	close_layers(pane)
	pane.pick = pick
	client.rpc("ports", {}, function(data, err)
		if pane.pick ~= pick then
			return
		end
		pick.loading = nil
		if err then
			pane.pick = nil
			say(pane, "error", err)
		else
			for _, port in if type(data) == "table" and type(data.ports) == "table" then data.ports else {} do
				local owner = device_of(port.deviceId)
				local detail = { if type(port.description) == "string" then port.description else "serial port" }
				if port.esp == true then
					table.insert(detail, "an ESP board")
				end
				if owner then
					table.insert(detail, if owner.id == device.id then "linked to this box" else "linked to " .. owner.label)
				end
				table.insert(pick.items, { id = tostring(port.port), label = tostring(port.port), detail = table.concat(detail, " · "), icon = "plug", value = port.port })
				if owner and owner.id == device.id then
					pick.at = #pick.items
				end
			end
			if device.port then
				table.insert(pick.items, { id = "none", label = "No port", detail = "unlink " .. device.port, value = tern.json.null })
			end
		end
		render_all()
	end)
end

-- What each action of a box does.
local begin: { [string]: (pane: Pane, device: Device) -> () } = {
	["read-status"] = function(pane, device)
		board_call(pane, device, `Reading the status of {device.label}…`, "status", { box = device.id }, 60000, function()
			pane.cx:toast("success", `Status of {device.label} read`)
		end)
	end,
	ping = function(pane, device)
		send_command(pane, device, `PING {os.time() % 1000}`)
	end,
	display = function(pane, device)
		if device.board == "arm" then
			return say(pane, "error", `{device.label} is the arm box: it has no display.`)
		end
		local rows = View.DISPLAY_ROWS - View.DISPLAY_FIRST_ROW
		form(pane, {
			id = "display",
			box = device.id,
			title = `Text for the display of {device.label}`,
			go = "Next",
			fields = { { id = "text", label = "Text", hint = `Up to {rows} rows of {View.DISPLAY_COLUMNS} characters; | starts a new row.`, placeholder = "Hello | from the desk" } },
			submit = function(values)
				local lines = View.display_lines(values.text)
				if #lines == 0 then
					return say(pane, "error", "Nothing to show: no printable character was typed.")
				end
				local shown: { string } = {}
				for i, row in lines do
					table.insert(shown, `row {View.DISPLAY_FIRST_ROW + i - 1}: "{row}"`)
				end
				confirm(pane, device, {
					title = `Show this on the display of {device.label}?`,
					lines = shown,
					note = "The rows below the board's own header are cleared first.",
					go = "Show",
					run = function()
						local message = { type = "display", lines = lines, start = View.DISPLAY_FIRST_ROW, clear = true }
						board_call(pane, device, `Writing to the display of {device.label}…`, "request", { box = device.id, message = message }, 60000, function()
							say(pane, "info", `{device.label} shows the text.`)
						end)
					end,
				})
			end,
		})
	end,
	["wifi-list"] = function(pane, device)
		wifi_read(pane, device, "list", `Reading the saved networks of {device.label}…`)
	end,
	["wifi-scan"] = function(pane, device)
		wifi_read(pane, device, "scan", `{device.label} is scanning for networks…`)
	end,
	["wifi-use"] = function(pane, device)
		wifi_form(pane, device, "use", `Switch {device.label} to a saved network`, "The box drops its link while it switches; it stays away if that network is out of reach.", "Switch", false)
	end,
	["wifi-add"] = function(pane, device)
		wifi_form(pane, device, "add", `Add a Wi-Fi network to {device.label}`, "The box saves the network; it joins it when it is the best one in reach.", "Add", true)
	end,
	["wifi-forget"] = function(pane, device)
		wifi_form(pane, device, "forget", `Make {device.label} forget a network`, "Its password is gone from the box with it.", "Forget", false)
	end,
	photo = function(pane, device)
		if device.board ~= nil and device.board ~= "arm" then
			return say(pane, "error", `{device.label} is a {device.board} box: only the arm box has a camera.`)
		end
		board_call(pane, device, `{device.label} is taking a photo…`, "camera", { box = device.id }, 180000, function(data)
			if type(data) ~= "table" or type(data.path) ~= "string" then
				return say(pane, "error", "The helper saved no photo.")
			end
			stale(device.id)
			say(pane, "info", `Photo saved: {data.path} ({data.width or "?"}×{data.height or "?"}, {View.size(data.size)}).`)
			pane.cx:open(data.path)
		end)
	end,
	restart = function(pane, device)
		if not device.port then
			return say(pane, "error", `{device.label} is not linked to a serial port: link one under More first.`)
		end
		confirm(pane, device, {
			title = `Restart {device.label} through its USB port?`,
			lines = { `reset on {device.port}` },
			note = "What the board was doing stops; it comes back online by itself.",
			go = "Restart",
			board = false,
			run = function()
				call(pane, `Restarting {device.label}…`, "serial_reset", { box = device.id }, nil, function()
					stale(device.id)
					say(pane, "info", `{device.label} was reset; it shows as online again once it has started.`)
				end)
			end,
		})
	end,
	update = pick_release,
	["cancel-update"] = function(pane, device)
		local job = device.job
		if not job or job.state ~= "running" then
			return say(pane, "error", `No firmware update is running on {device.label}.`)
		end
		confirm(pane, device, {
			title = `Cancel the firmware update of {device.label}?`,
			lines = { View.job_text(job) },
			note = "The board keeps the firmware it ran before.",
			go = "Cancel the update",
			stay = "Keep updating",
			danger = true,
			board = false,
			run = function()
				call(pane, `Cancelling the update of {device.label}…`, "firmware_cancel", { box = device.id }, nil, function(data)
					local cancelled = type(data) == "table" and data.cancelled == true
					say(pane, "info", if cancelled then `The update of {device.label} was cancelled.` else `No update was running on {device.label}.`)
				end)
			end,
		})
	end,
	["more-events"] = function(pane, device)
		local have = if pane.more and pane.more.box == device.id then #pane.more.events else 0
		local limit = math.min(have + EVENTS_STEP, EVENTS_MAX)
		call(pane, `Reading the events of {device.label}…`, "events", { box = device.id, limit = limit }, nil, function(data)
			local events = if type(data) == "table" and type(data.events) == "table" then data.events else {}
			pane.more = { box = device.id, events = events }
		end)
	end,
	rename = function(pane, device)
		form(pane, {
			id = "rename",
			box = device.id,
			title = `Rename {device.label}`,
			note = "Its home folder keeps its name; its id never changes.",
			go = "Rename",
			fields = { { id = "label", label = "Name", value = device.label } },
			submit = function(values)
				local label = trim(values.label)
				if label == "" or label == device.label then
					return
				end
				call(pane, `Renaming {device.label}…`, "rename", { box = device.id, label = label }, nil, function()
					pane.cx:toast("success", `{device.label} is now called {label}`)
				end)
			end,
		})
	end,
	aliases = function(pane, device)
		form(pane, {
			id = "aliases",
			box = device.id,
			title = `Other names of {device.label}`,
			note = "Agents and the command line find the box by these too.",
			go = "Save",
			fields = { { id = "names", label = "Names", hint = "Separated by commas; empty for none.", value = table.concat(device.aliases, ", ") } },
			submit = function(values)
				local aliases: { string } = {}
				for part in string.gmatch(values.names, "[^,]+") do
					local alias = trim(part)
					if alias ~= "" then
						table.insert(aliases, alias)
					end
				end
				call(pane, `Saving the names of {device.label}…`, "rename", { box = device.id, aliases = tern.json.array(aliases) }, nil, function()
					local names = table.concat(aliases, ", ")
					pane.cx:toast("success", if #aliases > 0 then `{device.label} also answers to {names}` else `{device.label} has no other names now`)
				end)
			end,
		})
	end,
	board = pick_board,
	link = pick_port,
	["copy-id"] = function(pane, device)
		pane.cx:copy(device.id)
		pane.cx:toast("success", `Copied {device.id}`)
	end,
	["copy-path"] = function(pane, device)
		if device.home then
			pane.cx:copy(device.home)
			pane.cx:toast("success", "Copied the home folder's path")
		end
	end,
	["beside"] = function(pane, device)
		pane.cx:open(Bot.link_beside(device.id))
	end,
	["show-all"] = function(pane)
		pane.alone = nil
	end,
	["open-folder"] = function(pane, device)
		local home = device.home
		if not home then
			return say(pane, "error", `{device.label} has no home folder yet.`)
		end
		-- The operating system's file manager, on the machine the box's home is on.
		local opener = if tern.runtime.os == "windows" then "explorer.exe" elseif tern.runtime.os == "macos" then "open" else "xdg-open"
		if not pcall(tern.process.run, { opener, home }, { timeout_ms = 15000 }, function() end) then
			pane.cx:open(home)
		end
	end,
	terminal = function(pane, device)
		if not device.home then
			return say(pane, "error", `{device.label} has no home folder yet.`)
		end
		-- A terminal is a window's to open: the window half claims this link.
		pane.cx:open("tern-boxes:terminal/" .. Bot.escape(device.home))
	end,
	remove = function(pane, device)
		confirm(pane, device, {
			title = `Remove {device.label} from Boxes?`,
			lines = { `{device.label} · {device.id}` },
			note = "Its key is deleted from the credential store: without the key it cannot be added again. Its home folder is kept.",
			go = "Remove",
			stay = "Keep it",
			danger = true,
			board = false,
			run = function()
				call(pane, `Removing {device.label}…`, "remove", { box = device.id }, nil, function()
					pane.cx:toast("success", `{device.label} was removed`)
				end)
			end,
		})
	end,
	["bot-pane"] = function(pane, device)
		local bot = bot_of(device)
		if bot and bot.pane then
			pane.cx:open(Bot.link_pane(bot.pane))
		end
	end,
	["bot-stop"] = function(pane, device)
		local bot = bot_of(device)
		if bot and bot.pane and bot.state == "working" then
			pane.cx:open(Bot.link_stop(bot.pane))
		end
	end,
	["bot-open"] = function(pane, device)
		local bot = bot_of(device)
		if bot then
			pane.cx:open(Bot.link(bot.handle))
		end
	end,
	["bot-activity"] = function(pane, device)
		local bot = bot_of(device)
		if bot then
			pane.cx:open(Bot.link(bot.handle, "activity"))
		end
	end,
	["bot-give"] = give_bot,
	["bot-use"] = function(pane, device)
		local listed: { Bot.Entry } = crew.bots or {}
		if #listed == 0 then
			return say(pane, "info", "The Bots plugin has no bots yet.")
		end
		local current = bot_of(device)
		local items: { Model.Choice } = {}
		local at = 1
		for i, bot in listed do
			local facts = { "@" .. bot.handle }
			-- A bot that already is another box's is marked, not hidden.
			local others: { Device } = if state then state.devices else {}
			for _, other in others do
				local theirs = bot_of(other)
				if other.id ~= device.id and theirs and theirs.handle == bot.handle then
					table.insert(facts, "looks after " .. other.label)
				end
			end
			if bot.problem then
				table.insert(facts, "needs fixing")
			end
			if bot.folder then
				table.insert(facts, Bot.brief(bot.folder))
			end
			if current and current.handle == bot.handle then
				at = i
			end
			table.insert(items, { id = bot.handle, label = bot.name, detail = table.concat(facts, " · "), value = bot.handle })
		end
		close_layers(pane)
		pane.pick = {
			id = "bot",
			box = device.id,
			title = `The bot that looks after {device.label}`,
			note = "A bot you pick here is this box's bot wherever its folder is.",
			items = items,
			at = at,
			choose = function(choice)
				pick_bot(device, choice.id)
				-- Its conversation is what the pick was for: the composer takes the keys, as when the view opens.
				if pane.view == "chat" then
					pane.focus = "draft"
				end
				pane.cx:toast("success", `{choice.label} looks after {device.label}`)
			end,
		}
	end,
	["bot-release"] = function(pane, device)
		pick_bot(device, nil)
		pane.cx:toast("success", `{device.label}: back to the bot that works in its home`)
	end,
	["copy-install"] = function(pane)
		pane.cx:copy(Bot.INSTALL)
		pane.cx:toast("success", "Install line copied")
	end,
	["to-chat"] = function(pane, device)
		read_directory()
		pane.view = "chat"
		pane.focus = if bot_of(device) then "draft" else nil
	end,
	["ask-protocol"] = function(pane, device)
		read_directory()
		pane.view = "chat"
		pane.focus = if bot_of(device) then "draft" else nil
		local draft = Model.draft(pane, device.id)
		if draft.text == "" and bot_of(device) then
			Line.set(draft, Bot.SUGGESTIONS[2])
		end
	end,
	["open-card"] = function(pane, device)
		local data = data_of(device.id)
		local card = Home.card(pane, device.id, data.home.value)
		local report = card and data.cards[card.id] and data.cards[card.id].value
		open_file(pane, report and (report.file or report.json))
	end,
	["open-sheet"] = function(pane, device)
		local data = data_of(device.id)
		local card = Home.card(pane, device.id, data.home.value)
		local report = card and data.cards[card.id] and data.cards[card.id].value
		open_file(pane, report and report.sheet)
	end,
	["open-work"] = function(pane, device)
		if pane.work == "activity" then
			-- The whole record is the Bots plugin's to show.
			local bot = bot_of(device)
			if bot then
				pane.cx:open(Bot.link(bot.handle, "activity"))
			end
			return
		end
		open_file(pane, Home.work_file(pane, device, data_of(device.id)))
	end,
	pause = function(pane, device)
		if pane.paused then
			pane.paused = nil
		else
			local wire = data_of(device.id).wire.value
			pane.paused = { box = device.id, lines = if wire then table.clone(wire.lines) else {} }
		end
	end,
}

-- Adding boxes: no box is needed for these.
local function add_import(pane: Pane)
	form(pane, {
		id = "add-import",
		title = "Import a devices.json",
		note = "Every box of the file is added with its key; a box that is here already gets the file's name.",
		go = "Import",
		fields = { { id = "path", label = "Path of the file", placeholder = "~/project/devices.json", mono = true } },
		submit = function(values)
			local path = trim(values.path)
			if path == "" then
				return
			end
			call(pane, "Importing…", "import", { path = path }, nil, function(data)
				local ids: { any } = if type(data) == "table" and type(data.ids) == "table" then data.ids else {}
				pane.cx:toast("success", `Imported {#ids} {if #ids == 1 then "box" else "boxes"}`, table.concat(ids, ", "))
			end)
		end,
	})
end

local function add_new(pane: Pane)
	form(pane, {
		id = "add-new",
		title = "New box",
		note = "The helper makes a key for a board that has none yet and shows it once, to flash into the board.",
		go = "Make its key",
		fields = {
			{ id = "label", label = "Name", placeholder = "Bench" },
			{ id = "id", label = "Id", hint = "Empty: a new fa-… id.", mono = true },
		},
		submit = function(values)
			local label, id = trim(values.label), trim(values.id)
			if label == "" then
				return say(pane, "error", "A box needs a name.")
			end
			call(pane, `Making {label}…`, "generate", { label = label, id = if id ~= "" then id else nil }, nil, function(data)
				if type(data) ~= "table" or type(data.key) ~= "string" then
					return say(pane, "error", "The helper sent no key.")
				end
				-- The key leaves the helper once: it stays on screen until it is copied or closed on purpose.
				pane.secret = { id = tostring(data.id), label = label, key = data.key }
			end)
		end,
	})
end

local function add_known(pane: Pane)
	form(pane, {
		id = "add-known",
		title = "Box with its id and key",
		go = "Add the box",
		fields = {
			{ id = "label", label = "Name", placeholder = "Bench" },
			{ id = "id", label = "Id", hint = "As flashed into the board.", mono = true },
			{ id = "key", label = "Key", hint = "64 hexadecimal characters; it goes to the credential store.", secret = true, mono = true },
		},
		submit = function(values)
			local label, id = trim(values.label), trim(values.id)
			local key = string.gsub(values.key, "%s", "")
			if label == "" or id == "" then
				return say(pane, "error", "A box needs a name and its id.")
			elseif #key ~= 64 or string.find(key, "%X") then
				return say(pane, "error", "A key is 64 hexadecimal characters.")
			end
			call(pane, `Adding {label}…`, "add", { id = id, label = label, key = key }, nil, function()
				pane.want = id
				pane.cx:toast("success", `{label} was added`, `It shows as online once {id} is heard.`)
			end)
		end,
	})
end

local GLOBAL: { [string]: (pane: Pane) -> () } = {
	["add-import"] = add_import,
	["add-new"] = add_new,
	["add-known"] = add_known,
	health = function(pane)
		local health = client.health
		local problems = if type(health) == "table" and type(health.problems) == "table" then health.problems else {}
		say(pane, "error", table.concat(problems, "  ·  "))
	end,
}

-- Starts action `act`, or says in the pane why not.
local function start(pane: Pane, act: string)
	local global = GLOBAL[act]
	if global or begin[act] then
		if pane.busy then
			return say(pane, "info", "One thing at a time: " .. pane.busy)
		end
		pane.menu = nil
		pane.notice = nil
	end
	if global then
		return global(pane)
	end
	local action = begin[act]
	if not action then
		return
	end
	local device = device_of(pane.selected)
	if not device then
		return say(pane, "error", if state and #state.devices > 0 then "Select a box first." else "There is no box to act on yet.")
	end
	action(pane, device)
end

local function refresh(pane: Pane)
	if client.problem then
		client.retry()
	end
	if pane.selected then
		stale(pane.selected)
	end
	pane.notice = nil
end

local function go(pane: Pane)
	local c = pane.confirm
	if not c then
		return
	end
	-- Cleared before the call, so a second enter sends nothing.
	pane.confirm = nil
	local device = device_of(c.box)
	if not device then
		return say(pane, "error", "That box is no longer in the list.")
	end
	local offline = if c.board then View.offline_reason(device, os.time()) else nil
	if offline then
		return say(pane, "error", offline)
	end
	c.run()
end

local function submit_form(pane: Pane)
	local f = pane.form
	if not f then
		return
	end
	local values: { [string]: string } = {}
	for _, field in f.fields do
		values[field.id] = field.line.text
	end
	pane.form = nil
	pane.focus = nil
	if f.box and not device_of(f.box) then
		return say(pane, "error", "That box is no longer in the list.")
	end
	f.submit(values)
end

local function choose(pane: Pane)
	local pick = pane.pick
	local choice = pick and pick.items[pick.at]
	if not pick or not choice then
		return
	end
	pane.pick = nil
	if pick.box and not device_of(pick.box) then
		return say(pane, "error", "That box is no longer in the list.")
	end
	pick.choose(choice)
end

local function copy_secret(pane: Pane)
	local secret = pane.secret
	if secret then
		pane.cx:copy(secret.key)
		pane.cx:toast("success", `The key of {secret.id} is on the clipboard`, "Flash it into the board. Boxes keeps its own copy in the credential store.")
		pane.secret = nil
	end
end

---------------------------------------------------------------------------
-- Moving around

local function set_view(pane: Pane, view: string)
	if not Model.VIEW_TITLES[view] then
		return
	end
	pane.view = view
	pane.menu = nil
	-- The chat's composer takes the keys as its view opens: writing is what the view is for.
	read_directory()
	pane.focus = if view == "chat" and bot_of(device_of(pane.selected)) then "draft" else nil
	if view ~= "control" then
		pane.paused = nil
	end
end

local function step_view(pane: Pane, by: number)
	local at = table.find(Model.VIEWS, pane.view) or 1
	set_view(pane, Model.VIEWS[(at - 1 + by) % #Model.VIEWS + 1])
end

local function select_box(pane: Pane, id: string)
	if not device_of(id) or pane.selected == id then
		return
	end
	pane.selected = id
	pane.paused = nil
	pane.photo = 0
	if pane.more and pane.more.box ~= id then
		pane.more = nil
	end
end

local function move_box(pane: Pane, by: number)
	local shown = shown_boxes(pane)
	if #shown == 0 then
		return
	end
	local at = 1
	for i, device in shown do
		if device.id == pane.selected then
			at = i
		end
	end
	select_box(pane, shown[math.clamp(at + by, 1, #shown)].id)
end

-- The rows of an open menu that can be chosen, in order.
local function menu_rows(pane: Pane): { string }
	local menu = pane.menu
	local device = device_of(pane.selected)
	local items: { any } = {}
	if menu and menu.id == "add" then
		items = Page.ADD
	elseif menu and device and menu.id == "more" then
		items = Page.more(device, pane.alone == true)
	elseif menu and device and menu.id == "actions" then
		items = Control.menu(device, View.offline_reason(device, os.time()))
	elseif menu and device and menu.id == "bot" then
		items = ChatView.menu(bot_view(device))
	end
	local rows: { string } = {}
	for _, item in items do
		if type(item) == "table" and type(item.id) == "string" and not item.disabled then
			table.insert(rows, item.id)
		end
	end
	return rows
end

local function open_menu(pane: Pane, id: string)
	local menu: Model.MenuState = { id = id }
	pane.menu = menu
	menu.active = menu_rows(pane)[1]
	pane.focus = nil
end

-- Moves within what the view lists: protocol cards, journal days, files.
local function move_in_view(pane: Pane, by: number): boolean
	local device = device_of(pane.selected)
	if not device then
		return false
	end
	local home = data_of(device.id).home.value
	if not home then
		return false
	end
	if pane.view == "protocols" and #home.cards > 0 then
		local current = Home.card(pane, device.id, home)
		local at = 1
		for i, card in home.cards do
			if current and card.id == current.id then
				at = i
			end
		end
		pane.card[device.id] = home.cards[math.clamp(at + by, 1, #home.cards)].id
		return true
	elseif pane.view == "work" and pane.work == "journal" and #home.journal > 0 then
		local at = table.find(home.journal, Home.day(pane, device.id, home) or "") or 1
		pane.day[device.id] = home.journal[math.clamp(at + by, 1, #home.journal)]
		return true
	elseif pane.view == "files" then
		local open: { [string]: boolean } = {}
		local prefix = device.id .. "/"
		for key, value in pane.folders do
			if value and string.sub(key, 1, #prefix) == prefix then
				open[string.sub(key, #prefix + 1)] = true
			end
		end
		local rows = Model.rows(home.files, open)
		if #rows == 0 then
			return false
		end
		local at = 0
		for i, file in rows do
			if file.path == pane.file[device.id] then
				at = i
			end
		end
		pane.file[device.id] = rows[math.clamp(at + by, 1, #rows)].path
		return true
	end
	return false
end

-- Enter on the view's own selection.
local function open_in_view(pane: Pane): boolean
	local device = device_of(pane.selected)
	if not device then
		return false
	end
	if pane.view == "chat" then
		-- Writing to the bot; without one, the one thing to do about it.
		local crew_now = bot_view(device)
		if crew_now.bot then
			pane.focus = "draft"
		elseif crew_now.there then
			start(pane, "bot-give")
		else
			return false
		end
	elseif pane.view == "control" then
		pane.focus = "command"
	elseif pane.view == "protocols" then
		local home = data_of(device.id).home.value
		start(pane, if home and #home.cards == 0 then "ask-protocol" else "open-card")
	elseif pane.view == "work" then
		start(pane, "open-work")
	elseif pane.view == "files" then
		local home = data_of(device.id).home.value
		local path = pane.file[device.id]
		local file = if home and path then Model.file(home.files, path) else nil
		if not file or not device.home then
			return false
		elseif file.dir then
			local key = device.id .. "/" .. file.path
			pane.folders[key] = not pane.folders[key]
		else
			local sep = if string.find(device.home, "\\", 1, true) then "\\" else "/"
			pane.cx:open(device.home .. sep .. (string.gsub(file.path, "/", sep)))
		end
	else
		return false
	end
	return true
end

-- Esc backs out one layer: a sheet or a question first, then an open menu, a field, a filter, and what
-- the last action left on screen.
local function back(pane: Pane): boolean
	if pane.form or pane.pick or pane.confirm then
		close_layers(pane)
	elseif pane.menu then
		pane.menu = nil
	elseif pane.focus then
		if pane.focus == "filter" then
			Line.set(pane.filter, "")
			settle_selection(pane)
		elseif pane.focus == "find" then
			Line.set(pane.find, "")
		end
		pane.focus = nil
	elseif pane.filter.text ~= "" then
		Line.set(pane.filter, "")
	elseif pane.find.text ~= "" and pane.view == "control" then
		Line.set(pane.find, "")
	elseif pane.paused then
		pane.paused = nil
	elseif pane.notice or pane.more then
		pane.notice, pane.more = nil, nil
	else
		return false
	end
	return true
end

---------------------------------------------------------------------------
-- The view

local function context(pane: Pane, cx: BlockCx): Kit.Ctx
	local device = device_of(pane.selected)
	local retry = client.retry_at
	local health = client.health
	local problems: { string } = {}
	if type(health) == "table" and type(health.problems) == "table" and not client.problem then
		for _, text in health.problems do
			table.insert(problems, tostring(text))
		end
	end
	return {
		pane = pane,
		state = state,
		problem = client.problem,
		retry_in = if retry then math.max(0, math.ceil((retry - tern.now()) / 1000)) else nil,
		health = problems,
		shown = shown_boxes(pane),
		device = device,
		data = if device then data_of(device.id) else nil,
		crew = if device then bot_view(device) else nil,
		faults = faults,
		now = os.time(),
		wide = cx.cols >= WIDE_COLS and not pane.alone,
		cols = cx.cols,
		rows = cx.rows,
		user_home = tern.getenv("USERPROFILE") or tern.getenv("HOME"),
	}
end

-- The node of the text field that has the keys.
local function focus_node(pane: Pane): string?
	local focus = pane.focus
	if pane.form and focus == "form" then
		local field = pane.form.fields[pane.form.at]
		return if field then `layer.form.{field.id}.in` else nil
	elseif pane.confirm or pane.pick or pane.secret or not device_of(pane.selected) then
		return nil
	elseif focus == "filter" then
		return "main.body.side.filter"
	elseif focus == "find" and pane.view == "control" then
		return "main.body.box.control.bar.tools.find"
	elseif focus == "command" and pane.view == "control" then
		return "main.body.box.control.line"
	elseif focus == "draft" and pane.view == "chat" and bot_of(device_of(pane.selected)) then
		return "main.body.box.draft"
	end
	return nil
end

local function view(pane: Pane, cx: BlockCx): BlockView
	need(pane)
	local shown = device_of(pane.selected)
	if shown then
		read_bot(pane, shown)
	end
	local c = context(pane, cx)
	if (pane.focus == "filter" and not c.wide) or (pane.focus == "draft" and not (c.crew and c.crew.bot)) then
		pane.focus = nil
	end
	-- A pane that shows one box alone has no head: that box's own is its head.
	local main: { Node } = if pane.alone and c.device then {} else { Page.head(c) }
	local s = c.state
	if c.problem then
		table.insert(main, Page.problem(c))
	end
	if not s then
		if not c.problem then
			table.insert(main, Page.starting())
		end
	elseif #s.devices == 0 then
		table.insert(main, Page.no_boxes())
	else
		local detail: { Node } = {}
		local device, data = c.device, c.data
		if device and data then
			table.insert(detail, Page.box_head(c, device))
			table.insert(detail, Page.nav(c))
			local path = "main.body.box." .. pane.view
			if pane.view == "status" then
				table.insert(detail, Status(c, device, data, path))
			elseif pane.view == "chat" then
				table.insert(detail, ChatView.view(c, device, path))
				for _, node in ChatView.composer(c, device) do
					table.insert(detail, node)
				end
			elseif pane.view == "control" then
				table.insert(detail, Control.view(c, device, data, path))
			elseif pane.view == "protocols" then
				table.insert(detail, Home.protocols(c, device, data, path))
			elseif pane.view == "work" then
				table.insert(detail, Home.work(c, device, data, path))
			else
				table.insert(detail, Home.files(c, device, data, path))
			end
		end
		-- The Chat view takes the height the pane has (`boxes.fill` in style.css): the conversation scrolls inside
		-- it, over the composer. Any other view takes what it needs, and the page scrolls.
		local fills = if pane.view == "chat" then "boxes.fill" else nil
		local box = ui.node("col", { key = "box", gap = "md", grow = 1, basis = 0, min = if fills then { h = 0 } else nil }, detail)
		if c.wide then
			table.insert(main, ui.node("row", { key = "body", gap = "lg", align = "stretch", grow = 1, role = fills }, { Page.side(c), box }))
		else
			table.insert(main, ui.node("col", { key = "body", gap = "md", grow = 1, role = fills }, { box }))
		end
	end
	local target = focus_node(pane)
	if target ~= pane.focused then
		pane.focused = target
		cx:frame({ { "focus", if target then target else tern.json.null } :: { any } })
	end
	return { main = ui.node("col", { gap = "lg" }, main), dock = Page.dock(c), layer = Page.layer(c) }
end

---------------------------------------------------------------------------
-- Keys

-- The text a key types; on Windows AltGr arrives as ctrl+alt (a Turkish keyboard types | @ # \ { [ with it).
local function typed(key: Key): string?
	local text = key.text
	if key.name == "paste" then
		return text
	elseif text == nil or text == "" or string.find(text, "%c") or key.meta then
		return nil
	elseif key.ctrl ~= key.alt then
		return nil
	end
	return text
end

-- An editing key for a field: true when the field took it.
local function edit(line: Line.Line, key: Key): boolean
	if key.name == "paste" then
		return Line.key(line, "paste", key.text)
	end
	local text = typed(key)
	if text then
		Line.insert(line, text)
		return true
	elseif key.ctrl or key.alt or key.meta then
		return false
	end
	return Line.key(line, key.name, nil)
end

local function key_in_field(pane: Pane, key: Key): boolean?
	local focus = pane.focus
	local device = device_of(pane.selected)
	if key.name == "escape" then
		return back(pane)
	elseif key.name == "tab" then
		step_view(pane, if key.shift then -1 else 1)
		return true
	end
	if focus == "filter" then
		if key.name == "enter" then
			pane.focus = nil
		elseif key.name == "up" or key.name == "down" then
			move_box(pane, if key.name == "up" then -1 else 1)
		elseif edit(pane.filter, key) then
			settle_selection(pane)
		else
			return false
		end
	elseif focus == "find" then
		if key.name == "enter" then
			pane.focus = nil
		elseif not edit(pane.find, key) then
			return false
		end
	elseif focus == "command" and device then
		if key.name == "enter" then
			submit_command(pane, device)
		elseif key.name == "up" or key.name == "down" then
			-- Earlier commands, newest first; down past the newest is an empty line again.
			local at = (pane.sent_at or #pane.sent + 1) + (if key.name == "up" then -1 else 1)
			if at < 1 or #pane.sent == 0 then
				return false
			elseif at > #pane.sent then
				pane.sent_at = nil
				Line.set(pane.command, "")
			else
				pane.sent_at = at
				Line.set(pane.command, pane.sent[at])
			end
		elseif not edit(pane.command, key) then
			return false
		end
	elseif focus == "draft" and device then
		local draft = Model.draft(pane, device.id)
		if key.name == "enter" and key.shift then
			Line.insert(draft, "\n")
		elseif key.name == "enter" then
			send_chat(pane, device)
		elseif not edit(draft, key) then
			-- Up on the first line and down on the last pick the box, as outside the field.
			if key.name == "up" or key.name == "down" then
				move_box(pane, if key.name == "up" then -1 else 1)
			else
				return false
			end
		end
	else
		pane.focus = nil
		return true
	end
	return true
end

local function key_in_form(pane: Pane, f: Model.Form, key: Key): boolean?
	if key.name == "escape" then
		close_layers(pane)
	elseif key.name == "enter" then
		submit_form(pane)
	elseif key.name == "tab" or key.name == "down" or key.name == "up" then
		local by = if key.name == "up" or (key.name == "tab" and key.shift) then -1 else 1
		f.at = (f.at - 1 + by) % #f.fields + 1
	else
		local field = f.fields[f.at]
		if not field or not edit(field.line, key) then
			return false
		end
	end
	return true
end

local VIEW_KEYS: { [string]: { [string]: string } } = {
	status = { s = "read-status", u = "update", x = "cancel-update", e = "more-events" },
	chat = { g = "bot-pane", x = "bot-stop", b = "bot-open", y = "copy-install" },
	control = { s = "read-status", p = "ping", d = "display", space = "pause" },
	protocols = { o = "open-card" },
	work = { o = "open-work", b = "bot-activity" },
	files = { o = "open-folder", t = "terminal", y = "copy-path" },
}

local function key(pane: Pane, key: Key, _cx: BlockCx): boolean?
	if pane.secret then
		if key.name == "enter" then
			copy_secret(pane)
			return true
		end
		return false
	elseif pane.form then
		return key_in_form(pane, pane.form, key)
	end
	local name = key.name
	local plain = not (key.ctrl or key.alt or key.meta)
	if pane.pick then
		local pick = pane.pick
		if name == "escape" then
			close_layers(pane)
		elseif name == "enter" then
			choose(pane)
		elseif name == "up" or name == "k" then
			pick.at = math.max(1, pick.at - 1)
		elseif name == "down" or name == "j" then
			pick.at = math.min(math.max(1, #pick.items), pick.at + 1)
		else
			return false
		end
		return true
	elseif pane.confirm then
		if name == "escape" then
			close_layers(pane)
		elseif name == "enter" then
			go(pane)
		else
			return false
		end
		return true
	elseif pane.menu then
		local rows = menu_rows(pane)
		local at = table.find(rows, pane.menu.active or "") or 1
		if name == "escape" then
			pane.menu = nil
		elseif name == "enter" then
			local row = rows[at]
			pane.menu = nil
			if row then
				start(pane, string.match(row, "^do=(.+)$") or row)
			end
		elseif name == "up" or name == "k" then
			pane.menu.active = rows[math.max(1, at - 1)]
		elseif name == "down" or name == "j" then
			pane.menu.active = rows[math.min(#rows, at + 1)]
		else
			return false
		end
		return true
	elseif pane.focus then
		return key_in_field(pane, key)
	end
	if not plain or name == "paste" then
		return false
	end
	local k = key.text or name
	local device = device_of(pane.selected)
	if name == "escape" then
		return back(pane)
	elseif name == "tab" then
		step_view(pane, if key.shift then -1 else 1)
	elseif k == "[" or k == "]" then
		step_view(pane, if k == "[" then -1 else 1)
	elseif k == "r" then
		refresh(pane)
	elseif k == "a" and state then
		open_menu(pane, "add")
	elseif not device then
		-- No box yet: the empty state's own keys.
		if state and #state.devices == 0 and (k == "i" or k == "n" or k == "k") then
			start(pane, if k == "i" then "add-import" elseif k == "n" then "add-new" else "add-known")
		else
			return false
		end
	elseif name == "up" or name == "down" then
		move_box(pane, if name == "up" then -1 else 1)
	elseif k == "j" or k == "k" then
		return move_in_view(pane, if k == "j" then 1 else -1)
	elseif k == "/" then
		if pane.view == "control" then
			pane.focus = "find"
		elseif pane.cx.cols >= WIDE_COLS and not pane.alone then
			pane.focus = "filter"
		else
			return false
		end
	elseif k == "m" then
		open_menu(pane, "more")
	elseif k == "v" and not pane.alone then
		start(pane, "beside")
	elseif k == "n" then
		start(pane, "rename")
	elseif name == "delete" then
		start(pane, "remove")
	elseif name == "enter" then
		return open_in_view(pane)
	elseif pane.view == "control" and k == "c" then
		pane.focus = "command"
	elseif pane.view == "control" and k == "w" then
		open_menu(pane, "actions")
	elseif pane.view == "work" and (name == "left" or name == "right") then
		local shown = Model.work_shown(data_of(device.id).home.value)
		local at = table.find(shown, pane.work) or 1
		pane.work = shown[math.clamp(at + (if name == "left" then -1 else 1), 1, #shown)]
	elseif pane.view == "files" and (name == "left" or name == "right") then
		pane.photo = math.clamp(pane.photo + (if name == "left" then -1 else 1), 0, PHOTOS_SHOWN - 1)
	elseif pane.view == "chat" and k == "u" and crew.there then
		-- With a bot: its menu (another bot, or letting a picked one go). Without: the bots to pick from.
		if bot_of(device) then
			open_menu(pane, "bot")
		else
			start(pane, "bot-use")
		end
	elseif pane.view == "chat" and tonumber(k) and tonumber(k) :: number >= 1 then
		-- The choices of the bot's open question.
		answer_choice(pane, device, tonumber(k) :: number)
	else
		local act = VIEW_KEYS[pane.view] and VIEW_KEYS[pane.view][if name == "space" then "space" else k]
		if not act then
			return false
		end
		start(pane, act)
	end
	return true
end

---------------------------------------------------------------------------
-- Events

-- The last part of a node id: its key among its siblings.
local function leaf(id: any): string
	return if type(id) == "string" then string.match(id, "([^%.]+)$") or id else ""
end

local function event(pane: Pane, ev: UiEvent, _cx: BlockCx)
	if type(ev.window) == "string" then
		pane.window = ev.window
	end
	local id = if type(ev.id) == "string" then ev.id else ""
	local name = leaf(id)
	local device = device_of(pane.selected)
	if ev.ev == "select" or ev.ev == "activate" then
		local item = if type(ev.item) == "string" then ev.item else ""
		if name == "nav" then
			set_view(pane, item)
		elseif name == "boxes" then
			select_box(pane, leaf(item))
		elseif name == "which" and table.find(Model.WORK, item) then
			pane.work = item
		elseif name == "cards" and device then
			pane.card[device.id] = leaf(item)
			if ev.ev == "activate" then
				start(pane, "open-card")
			end
		elseif name == "days" and device then
			pane.day[device.id] = leaf(item)
		elseif name == "items" and pane.pick then
			for i, choice in pane.pick.items do
				if choice.id == leaf(item) then
					pane.pick.at = i
				end
			end
			if ev.ev == "activate" then
				choose(pane)
			end
		elseif (name == "ideas" or name == "choices") and device and ev.ev == "activate" then
			local text = Bot.SUGGESTIONS[tonumber(item) or 0]
			if name == "choices" then
				answer_choice(pane, device, tonumber(item) or 0)
			elseif text and bot_of(device) then
				Line.set(Model.draft(pane, device.id), text)
				pane.focus = "draft"
			end
		end
	elseif ev.ev == "change" then
		if name == "pick" and type(ev.value) == "string" then
			select_box(pane, ev.value)
		elseif name == "day" and device and type(ev.value) == "string" then
			pane.day[device.id] = ev.value
		elseif name == "shots" and type(ev.value) == "number" then
			pane.photo = ev.value
		end
	elseif ev.ev == "toggle" then
		if name == "tree" and device and type(ev.key) == "string" then
			pane.folders[device.id .. "/" .. ev.key] = ev.collapsed ~= true
		elseif name == "add" or name == "more" or name == "actions" or name == "bot" then
			-- A menu the pointer opened or closed: the keys follow it.
			if ev.open == true then
				open_menu(pane, name)
			elseif pane.menu and pane.menu.id == name then
				pane.menu = nil
			end
		end
	elseif ev.ev == "focus" then
		-- A click in a field: it gets the keys.
		if pane.form then
			for i, field in pane.form.fields do
				if string.find(id, "." .. field.id .. ".in", 1, true) then
					pane.form.at = i
				end
			end
		elseif name == "filter" then
			pane.focus = "filter"
		elseif name == "find" then
			pane.focus = "find"
		elseif name == "line" then
			pane.focus = "command"
		elseif name == "draft" then
			pane.focus = "draft"
		end
	elseif ev.ev == "action" then
		local act, value = ev.act, ev.value
		-- A menu's row arrives as its whole id.
		if type(act) == "string" and value == nil then
			local a, v = string.match(act, "^([^=]+)=(.+)$")
			if a then
				act, value = a, v
			end
		end
		if act == "do" and type(value) == "string" then
			start(pane, value)
		elseif act == "refresh" then
			refresh(pane)
		elseif act == "back" then
			close_layers(pane)
		elseif act == "dismiss" then
			pane.notice = nil
		elseif act == "confirm-go" then
			go(pane)
		elseif act == "form-go" then
			submit_form(pane)
		elseif act == "pick-go" then
			choose(pane)
		elseif act == "secret-copy" then
			copy_secret(pane)
		elseif act == "secret-close" then
			pane.secret = nil
		elseif act == "clear" then
			if name == "filter" then
				Line.set(pane.filter, "")
				settle_selection(pane)
			elseif name == "find" then
				Line.set(pane.find, "")
			end
		elseif act == "send" and device then
			send_chat(pane, device)
		elseif act == "unsend" and type(value) == "string" then
			unsend(pane, value)
		elseif act == "send-command" and device then
			submit_command(pane, device)
		end
	end
end

---------------------------------------------------------------------------
-- The block

tern.block.define("panel", {
	font = "sans",

	init = function(cx: BlockCx, args: { string }, saved: any): Pane
		-- `args` (a box, and `only` for that box alone beside the other panes) arrive again on every restart:
		-- what the person selected since then wins over them.
		local kept: { [string]: any } = if type(saved) == "table" then saved else {}
		local selected: string? = if type(kept.selected) == "string" then kept.selected else nil
		local pane: Pane = {
			cx = cx,
			selected = selected,
			want = if selected then nil else args[1],
			alone = if (if selected then kept.alone == true else args[2] == "only") then true else nil,
			view = if type(kept.view) == "string" and Model.VIEW_TITLES[kept.view]
				then kept.view
				elseif args[3] and Model.VIEW_TITLES[args[3]] then args[3]
				else "status",
			filter = Line.new(),
			drafts = {},
			command = Line.new(),
			sent = {},
			find = Line.new(),
			card = {},
			work = if type(kept.work) == "string" and Model.WORK_TITLES[kept.work] then kept.work else Model.WORK[1],
			day = {},
			folders = {},
			file = {},
			photo = 0,
		}
		panes[cx.pane] = pane
		settle_selection(pane)
		if not ticking then
			ticking = true
			tern.timer(TICK_MS, function()
				tick()
			end)
		end
		return pane
	end,

	unmount = function(pane: Pane, _cx: BlockCx)
		if panes[pane.cx.pane] == pane then
			panes[pane.cx.pane] = nil
		end
	end,

	title = function(_pane: Pane): string?
		return View.status(state, client.problem).text
	end,

	view = view,
	key = key,
	event = event,

	save = function(pane: Pane): any
		return { selected = pane.selected, view = pane.view, work = pane.work, alone = pane.alone }
	end,
})

---------------------------------------------------------------------------
-- The window half asks through `cx.hosts:send`

local function summary(): { [string]: any }
	local status = View.status(state, client.problem)
	-- The panes that show one box alone, so the window knows which one a link or a command means.
	local alone = {}
	for id, pane in panes do
		if pane.alone and pane.selected then
			table.insert(alone, { pane = id, box = pane.selected })
		end
	end
	return {
		ok = true,
		alone = tern.json.array(alone),
		text = status.text,
		tone = status.tone,
		context = View.context(state, client.problem, os.time()),
		problem = client.problem,
		homes = if state then state.homesDir else nil,
		releases = if state then state.releasesDir else nil,
		signingKey = if state then state.signingKey else nil,
	}
end

tern.on("message", function(ev: HostMessage, _cx: EffectCx): any
	local data = ev.data
	if type(data) ~= "table" then
		return { ok = false, error = "The message has no operation." }
	end
	if data.op == "summary" then
		return summary()
	elseif data.op == "rpc" and type(data.name) == "string" then
		client.rpc(data.name, if type(data.args) == "table" then data.args else nil, function(result, err)
			ev:reply(if err then { ok = false, error = err } else { ok = true, data = result })
		end, if type(data.timeout_ms) == "number" then data.timeout_ms else nil)
		return nil
	elseif data.op == "restart" then
		client.restart(function(err)
			ev:reply(if err then { ok = false, error = err } else { ok = true })
		end)
		return nil
	elseif data.op == "select" and type(data.pane) == "number" then
		-- The window names the pane it focused. A remote host's window packs its host tag above 2^44.
		local pane = panes[data.pane % 2 ^ 44]
		if not pane then
			return { ok = false, error = "That pane is not a Boxes pane on this host." }
		end
		pane.want = if type(data.box) == "string" then data.box else nil
		settle_selection(pane)
		pane.cx:render()
		return { ok = true }
	end
	return { ok = false, error = `The host half does not know "{tostring(data.op)}".` }
end)

client.start()
