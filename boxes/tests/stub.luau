--!strict
-- A runtime stand-in to run host.luau and window.luau without Tern. Nodes are plain tables in the
-- builders' own shapes; processes, HTTP requests and timers are kept until the test ends them; the
-- clocks only move when the test moves them. Behaves like Windows (home directory `C:\home`).

local fs = require("@lune/fs")
local luau = require("@lune/luau")
local serde = require("@lune/serde")

local stub = {}

export type Proc = { argv: { string }, opts: any, cb: (any) -> (), done: boolean }
export type Fetch = { url: string, opts: any, cb: (any) -> (), done: boolean }
export type Timer = { ms: number, at: number, fn: (any) -> (), done: boolean }
export type Asked = { opts: any, cb: ((any, any, any) -> ())?, done: boolean }
export type Sent = { data: any, opts: any, cb: ((any, any, any) -> ())?, done: boolean }

stub.HOME = "C:\\home"
stub.DIR = "C:\\plugins\\boxes"
stub.DATA = "C:\\data\\boxes"
stub.PORT = 7431
stub.NULL = {}

---------------------------------------------------------------------------
-- JSON as Tern does it

local NULL_MARK = "\u{F8FF}null"

local function plain(value: any): any
	if value == stub.NULL then
		return NULL_MARK
	elseif type(value) ~= "table" then
		return value
	end
	local out = {}
	for k, v in value do
		out[k] = plain(v)
	end
	return out
end

function stub.encode(value: any): string
	local text = serde.encode("json", plain(value))
	return (string.gsub(text, '"' .. NULL_MARK .. '"', "null"))
end

function stub.decode(text: string): any
	return serde.decode("json", text)
end

---------------------------------------------------------------------------
-- Views

local function merged(base: { [string]: any }, props: any): { [string]: any }
	for k, v in props or {} do
		base[k] = v
	end
	return base
end

local function builders(): any
	local ui: { [string]: any } = {}
	ui.span = function(t: string, s: string?): any
		return { t = t, s = s }
	end
	ui.link = function(t: string, href: string, s: string?): any
		return { t = t, s = s, href = href }
	end
	ui.el = function(tag: string, props: any, children: any): any
		return { k = "el", p = merged({ tag = tag }, props), c = children }
	end
	ui.text = function(spans: any): any
		return { k = "text", p = { spans = spans } }
	end
	for _, kind in { "col", "lines", "row" } do
		ui[kind] = function(children: any): any
			return { k = if kind == "lines" then "col" else kind, p = { gap = "sm" }, c = children }
		end
	end
	ui.card = function(head: any, children: any, props: any): any
		return { k = "card", p = merged({ head = head }, props), c = children }
	end
	ui.section = function(head: any, children: any): any
		return { k = "section", p = { head = head }, c = children }
	end
	ui.rule = function(label: any): any
		return { k = "rule", p = { label = label } }
	end
	ui.badge = function(t: string, tone: string?): any
		return { k = "badge", p = { text = t, tone = tone } }
	end
	ui.button = function(text: string?, props: any): any
		return { k = "button", p = merged({ text = text }, props) }
	end
	ui.kv = function(items: any): any
		return { k = "kv", p = { items = items } }
	end
	ui.progress = function(value: number?, label: any): any
		return { k = "progress", p = { value = value, label = label } }
	end
	ui.table = function(cols: any, rows: any, opts: any): any
		return { k = "table", p = merged({ cols = cols, rows = rows }, opts) }
	end
	ui.list = function(items: { any }): any
		local children = {}
		for _, item in items do
			table.insert(children, { k = "item", p = table.clone(item) })
		end
		return { k = "list", c = children }
	end
	ui.code = function(text: string): any
		return { k = "code", p = { text = text } }
	end
	ui.node = function(kind: string, props: any, children: any): any
		return { k = kind, p = props, c = children }
	end
	return ui
end

-- Props that hold what a person reads; strings under other names (keys, tones, actions) are not text.
local TEXT = {
	text = true,
	head = true,
	label = true,
	detail = true,
	value = true,
	title = true,
	empty = true,
	meta = true,
	placeholder = true,
	sub = true,
	hint = true,
	time = true,
	author = true,
	status = true,
	badge = true,
}
local SKIP = { actions = true, menu = true, keys = true, cols = true }

--- Everything a person reads in a view (or any part of one), line by line.
function stub.text(node: any): string
	local out: { string } = {}
	local function walk(n: any)
		if type(n) ~= "table" then
			return
		end
		if type(n.t) == "string" then
			table.insert(out, n.t)
			return
		end
		for k, v in n do
			if SKIP[k] then
				continue
			elseif type(v) == "string" then
				if type(k) == "number" or TEXT[k] then
					table.insert(out, v)
				end
			else
				walk(v)
			end
		end
	end
	walk(node)
	return table.concat(out, "\n")
end

--- The first node keyed `key` in a view.
function stub.node(node: any, key: string): any
	if type(node) ~= "table" then
		return nil
	end
	if type(node.p) == "table" and node.p.key == key and type(node.k) == "string" then
		return node
	end
	for _, v in node do
		local found = stub.node(v, key)
		if found then
			return found
		end
	end
	return nil
end

function stub.has(text: string, part: string): boolean
	return string.find(text, part, 1, true) ~= nil
end

---------------------------------------------------------------------------
-- Loading a half

-- `require("./x")` resolves relative to the requiring file's folder.
local function loader(env: { [string]: any }): (path: string) -> any
	local cache: { [string]: any } = {}
	local function load(path: string): any
		if cache[path] ~= nil then
			return cache[path]
		end
		local dir = string.match(path, "^(.*)/[^/]+$") or "."
		local scope = table.clone(env)
		scope.require = function(rel: string): any
			local from = dir
			local rest = rel
			while true do
				if string.sub(rest, 1, 2) == "./" then
					rest = string.sub(rest, 3)
				elseif string.sub(rest, 1, 3) == "../" then
					rest = string.sub(rest, 4)
					from = string.match(from, "^(.*)/[^/]+$") or "."
				else
					break
				end
			end
			return load(from .. "/" .. rest .. ".luau")
		end
		local chunk = luau.load(luau.compile(fs.readFile(path)), { debugName = path, environment = scope })
		local value = chunk()
		cache[path] = if value == nil then true else value
		return cache[path]
	end
	return load
end

---------------------------------------------------------------------------
-- The host half

export type Host = {
	blocks: { [string]: any },
	handlers: { [string]: (...any) -> ...any },
	procs: { Proc },
	fetches: { Fetch },
	timers: { Timer },
	-- Files `tern.fs` sees: path → text.
	files: { [string]: string },
	-- Starting these programs throws (as if not installed).
	missing: { [string]: boolean },
	-- Pane ids `tern.pane.list` reports.
	live: { number },
	-- Seconds since 1970 (`os.time`) and the monotonic clock in ms (`tern.now`); `advance` moves both.
	clock: number,
	now: number,
	cx: any,
	renders: number,
	frames: { any },
	opened: { string },
	copied: { string },
	toasts: { string },
	-- What `tern.kv` holds.
	kv: { [string]: any },
	-- Ends a process: `data` is printed as JSON on stdout.
	finish: (proc: Proc, result: { data: any?, status: number?, stdout: string?, stderr: string?, timed_out: boolean? }) -> (),
	-- Answers a request with JSON `data`, or fails it.
	answer: (fetch: Fetch, result: { data: any?, status: number?, body: string?, error: string?, timed_out: boolean? }) -> (),
	-- Moves the clocks and fires the timers that come due, in order.
	advance: (ms: number) -> (),
	-- Requests not answered yet whose URL contains `part`.
	pending: (part: string) -> { Fetch },
	-- The `/rpc` bodies sent so far for operation `op` (all of them without one).
	rpcs: (op: string?) -> { any },
}

--- Loads the host.luau under `root` with the stub.
function stub.host(root: string): Host
	local h = {
		blocks = {},
		handlers = {},
		procs = {},
		fetches = {},
		timers = {},
		files = {},
		missing = {},
		live = { 1 },
		clock = 1_800_000_000,
		now = 0,
		renders = 0,
		frames = {},
		opened = {},
		copied = {},
		toasts = {},
		kv = {},
	} :: Host

	local tern = {
		ui = builders(),
		runtime = { os = "windows" },
		plugin = { id = "boxes", name = "Boxes", dir = stub.DIR, data = stub.DATA },
		getenv = function(name: string): string?
			return if name == "USERPROFILE" then stub.HOME else nil
		end,
		now = function(): number
			return h.now
		end,
		json = {
			encode = stub.encode,
			decode = stub.decode,
			null = stub.NULL,
			array = function(t: any): any
				return t or {}
			end,
		},
		fs = {
			exists = function(path: string): boolean
				return h.files[path] ~= nil
			end,
			read = function(path: string): string
				return h.files[path] or error("no such file: " .. path)
			end,
		},
		kv = {
			get = function(key: string): any
				return h.kv[key]
			end,
			set = function(key: string, value: any)
				h.kv[key] = value
			end,
		},
		process = {
			run = function(argv: { string }, opts: any, cb: (any) -> ())
				if h.missing[argv[1]] then
					error("program not found: " .. argv[1])
				end
				table.insert(h.procs, { argv = argv, opts = opts, cb = cb, done = false })
			end,
		},
		fetch = function(url: string, opts: any, cb: (any) -> ())
			table.insert(h.fetches, { url = url, opts = opts, cb = cb, done = false })
		end,
		timer = function(ms: number, fn: (any) -> ()): any
			local timer: Timer = { ms = ms, at = h.now + ms, fn = fn, done = false }
			table.insert(h.timers, timer)
			return {
				cancel = function()
					timer.done = true
				end,
			}
		end,
		pane = {
			list = function(): { any }
				local list = {}
				for _, id in h.live do
					table.insert(list, { pane = id })
				end
				return list
			end,
		},
		block = {
			define = function(id: string, def: any)
				h.blocks[id] = def
			end,
		},
		on = function(name: string, fn: (...any) -> ...any)
			h.handlers[name] = fn
		end,
		log = { warn = function() end, info = function() end },
	}

	h.cx = {
		pane = 1,
		cols = 120,
		rows = 60,
		render = function()
			h.renders += 1
		end,
		frame = function(_self: any, ops: any)
			table.insert(h.frames, ops)
		end,
		open = function(_self: any, target: string)
			table.insert(h.opened, target)
		end,
		copy = function(_self: any, text: string)
			table.insert(h.copied, text)
		end,
		toast = function(_self: any, _level: string, text: string)
			table.insert(h.toasts, text)
		end,
		blob = function(_self: any, bytes: string): string
			return "blob:" .. #bytes
		end,
	}

	h.finish = function(proc, result)
		assert(not proc.done, "the process already ended")
		proc.done = true
		proc.cb({
			status = result.status or 0,
			stdout = if result.data ~= nil then stub.encode(result.data) else result.stdout or "",
			stderr = result.stderr or "",
			timed_out = result.timed_out == true,
		})
	end

	h.answer = function(fetch, result)
		assert(not fetch.done, "the request was already answered")
		fetch.done = true
		fetch.cb({
			status = if result.error then 0 else result.status or 200,
			headers = {},
			body = if result.data ~= nil then stub.encode(result.data) else result.body or "",
			error = result.error,
			timed_out = result.timed_out == true,
		})
	end

	h.advance = function(ms)
		local target = h.now + ms
		while true do
			local due: Timer? = nil
			for _, timer in h.timers do
				if not timer.done and timer.at <= target and (not due or timer.at < due.at) then
					due = timer
				end
			end
			if not due then
				break
			end
			due.done = true
			h.clock += (due.at - h.now) / 1000
			h.now = due.at
			due.fn(nil)
		end
		h.clock += (target - h.now) / 1000
		h.now = target
	end

	h.pending = function(part)
		local out: { Fetch } = {}
		for _, fetch in h.fetches do
			if not fetch.done and string.find(fetch.url, part, 1, true) then
				table.insert(out, fetch)
			end
		end
		return out
	end

	h.rpcs = function(op)
		local out = {}
		for _, fetch in h.fetches do
			if string.find(fetch.url, "/rpc", 1, true) then
				local body = stub.decode(fetch.opts.body)
				if not op or body.op == op then
					table.insert(out, body)
				end
			end
		end
		return out
	end

	local clock = {
		time = function(): number
			return math.floor(h.clock)
		end,
		date = os.date,
		clock = os.clock,
	}
	loader({ tern = tern, os = clock })(root .. "/host.luau")
	return h
end

--- Brings a freshly loaded host half to a working helper showing `state`: `ensure` prints a healthy
--- answer and the first `/state` request gets `state`. Returns the long poll that then waits.
function stub.boot(h: Host, state: any): Fetch
	assert(#h.procs == 1 and h.procs[1].argv[3] == "ensure", "the host half starts with `ensure`")
	h.finish(h.procs[1], { data = stub.health() })
	local first = h.pending("/state")[1]
	assert(first, "a healthy helper is asked for its state")
	h.answer(first, { data = state })
	local poll = h.pending("/state")[1]
	assert(poll, "the state is followed by a long poll")
	return poll
end

function stub.health(): any
	return {
		ok = true,
		name = "boxd",
		version = "0.1.0",
		build = "test",
		pid = 4242,
		startedAt = "2027-01-15T08:00:00.000Z",
		data = stub.DATA,
		port = stub.PORT,
		problems = {},
	}
end

function stub.key(name: string, text: string?): any
	return { name = name, text = if text == nil and #name == 1 then name else text, ctrl = false, alt = false, meta = false, shift = false }
end

---------------------------------------------------------------------------
-- The window half

export type Window = {
	commands: { [string]: any },
	handlers: { [string]: (any, any) -> () },
	exports: { [string]: (...any) -> ...any },
	context: ((any) -> string?)?,
	status: ((any) -> any)?,
	refreshes: number,
	timers: { Timer },
	-- Panes `cx.session:panes()` reports, and what `cx:new_block` returns.
	panes: { any },
	new_block: number?,
	sent: { Sent },
	picks: { Asked },
	prompts: { Asked },
	toasts: { { level: string, text: string, sub: string? } },
	copied: { string },
	focused: { number },
	opened: { { kind: string, args: any } },
	-- The agents `cx.agents:list()` reports, their conversations by pane, and what `try_ask` answers.
	agents: { any },
	transcripts: { [number]: { any } },
	ask_status: string,
	asked: { { pane: number, text: string } },
	started: { any },
	interrupted: { number },
	terminals: { any },
	-- The sessions of the window, the one shown, and the tabs that were named.
	sessions: { any },
	shown: number,
	tab_names: { [number]: string },
	-- A fresh window `cx`.
	cx: () -> any,
	-- Fires the timers that are due after `ms`.
	advance: (ms: number) -> (),
	-- Answers a message to the host half, a pick or a prompt.
	reply: (sent: Sent, answer: any, err: string?) -> (),
	choose: (asked: Asked, answer: any) -> (),
	-- A Carly call: what the export returned, what it replied or failed with later, and its handle (set
	-- `call.cancelled` to end the call as a timeout does).
	call: (name: string, ...any) -> { returned: any, replied: { any }, failed: { string }, call: any },
}

--- Loads the window.luau under `root`; `env` is what `tern.getenv` knows and `files` what `tern.fs.read` finds.
function stub.window(root: string, env: { [string]: string }?, files: { [string]: string }?): Window
	local w = {
		commands = {},
		handlers = {},
		exports = {},
		refreshes = 0,
		timers = {},
		panes = {},
		sent = {},
		picks = {},
		prompts = {},
		toasts = {},
		copied = {},
		focused = {},
		opened = {},
		agents = {},
		transcripts = {},
		ask_status = "accepted",
		asked = {},
		started = {},
		interrupted = {},
		terminals = {},
		sessions = { { id = 1, name = "main", host = 0 } },
		shown = 1,
		tab_names = {},
	} :: Window
	local now = 0

	local function awaitable(record: any): any
		return {
			next = function(_self: any, fn: (any, any, any) -> ())
				record.cb = fn
			end,
		}
	end

	w.cx = function(): any
		return {
			hosts = {
				send = function(_self: any, _host: any, data: any, opts: any): any
					-- Through JSON, as between the two halves.
					local record: Sent = { data = stub.decode(stub.encode(data)), opts = opts, done = false }
					table.insert(w.sent, record)
					return awaitable(record)
				end,
				list = function(): { any }
					return { { id = 0, kind = "local" } }
				end,
				switch = function() end,
				terminal = function(_self: any, host: any, opts: any): number
					table.insert(w.terminals, { host = host, cwd = opts.cwd })
					return 77
				end,
			},
			window_key = function(): string
				return "w1"
			end,
			agents = {
				list = function(): { any }
					return w.agents
				end,
				transcript = function(_self: any, pane: number, _opts: any): { any }
					return w.transcripts[pane] or error("no agent in pane " .. pane)
				end,
				try_ask = function(_self: any, pane: number, text: string): any
					table.insert(w.asked, { pane = pane, text = text })
					return { status = w.ask_status }
				end,
				start = function(_self: any, opts: any): number
					table.insert(w.started, opts)
					return 40 + #w.started
				end,
				interrupt = function(_self: any, pane: number)
					table.insert(w.interrupted, pane)
				end,
				stop = function() end,
			},
			sessions = {
				current = function(): any
					for _, session in w.sessions do
						if session.id == w.shown then
							return session
						end
					end
					return nil
				end,
				list = function(): { any }
					return w.sessions
				end,
				create = function(_self: any, opts: any): any
					local session = { id = #w.sessions + 1, name = opts.name, host = 0, cwd = opts.cwd }
					table.insert(w.sessions, session)
					w.shown = session.id
					return session
				end,
				switch = function(_self: any, id: number)
					w.shown = id
				end,
			},
			session = {
				panes = function(): { any }
					return w.panes
				end,
				focused = function(): number?
					return 3
				end,
				tab_of = function(_self: any, pane: number): number?
					return pane + 100
				end,
			},
			layout = {
				focus = function(_self: any, pane: number)
					table.insert(w.focused, pane)
				end,
				name_tab = function(_self: any, tab: number, name: string)
					w.tab_names[tab] = name
				end,
			},
			new_block = function(_self: any, kind: string, args: any): number?
				table.insert(w.opened, { kind = kind, args = args })
				return w.new_block
			end,
			pick = function(_self: any, opts: any): any
				local record: Asked = { opts = opts, done = false }
				table.insert(w.picks, record)
				return awaitable(record)
			end,
			prompt = function(_self: any, opts: any): any
				local record: Asked = { opts = opts, done = false }
				table.insert(w.prompts, record)
				return awaitable(record)
			end,
			toast = function(_self: any, level: string, text: string, sub: string?)
				table.insert(w.toasts, { level = level, text = text, sub = sub })
			end,
			copy = function(_self: any, text: string)
				table.insert(w.copied, text)
			end,
		}
	end

	local tern = {
		runtime = { os = "windows" },
		plugin = { id = "boxes", name = "Boxes", dir = stub.DIR, data = stub.DATA },
		getenv = function(name: string): string?
			return if env then env[name] else nil
		end,
		fs = {
			read = function(path: string): string
				return (files and files[path]) or error("no such file: " .. path)
			end,
		},
		log = { warn = function() end },
		json = {
			encode = stub.encode,
			decode = stub.decode,
			null = stub.NULL,
			array = function(t: any): any
				return t or {}
			end,
		},
		timer = function(ms: number, fn: (any) -> ()): any
			table.insert(w.timers, { ms = ms, at = now + ms, fn = fn, done = false })
			return { cancel = function() end }
		end,
		command = function(def: any)
			w.commands[def.id] = def
		end,
		chrome = {
			status = function(fn: (any) -> any)
				w.status = fn
			end,
			refresh = function()
				w.refreshes += 1
			end,
		},
		carly = {
			export = function(name: string, spec: any, fn: (...any) -> ...any)
				assert(type(spec.sig) == "string" and type(spec.doc) == "string", name .. " needs sig and doc")
				w.exports[name] = fn
			end,
			context = function(fn: (any) -> string?)
				w.context = fn
			end,
		},
		on = function(name: string, fn: (any, any) -> ())
			w.handlers[name] = fn
		end,
	}

	w.advance = function(ms)
		local target = now + ms
		while true do
			local due: Timer? = nil
			for _, timer in w.timers do
				if not timer.done and timer.at <= target and (not due or timer.at < due.at) then
					due = timer
				end
			end
			if not due then
				break
			end
			due.done = true
			now = due.at
			due.fn(w.cx())
		end
		now = target
	end

	w.reply = function(sent, answer, err)
		assert(not sent.done and sent.cb, "nobody waits for this answer")
		sent.done = true;
		(sent.cb :: any)(answer, err, w.cx())
	end

	w.choose = function(asked, answer)
		assert(not asked.done and asked.cb, "nobody waits for this choice")
		asked.done = true;
		(asked.cb :: any)(answer, nil, w.cx())
	end

	w.call = function(name, ...)
		local out = { returned = nil :: any, replied = {} :: { any }, failed = {} :: { string }, call = nil :: any }
		local call = {
			cancelled = false,
			reply = function(_self: any, value: any): boolean
				table.insert(out.replied, value)
				return true
			end,
			fail = function(_self: any, message: string): boolean
				table.insert(out.failed, message)
				return true
			end,
			wait = function(): any
				return "wait"
			end,
		}
		out.call = call
		local args = table.pack(...)
		args[args.n + 1] = w.cx()
		args[args.n + 2] = call
		out.returned = w.exports[name](table.unpack(args, 1, args.n + 2))
		return out
	end

	loader({ tern = tern })(root .. "/window.luau")
	return w
end

return stub
