--!strict
-- A stand-in for Tern to run host.luau and window.luau without it. One `World` is the machine: its files,
-- its clock, its panes and agents. Any number of host and window halves load over it, so a test can open two
-- windows, or reload a half (load it again) and see what the files alone carry over. Paths are Unix style;
-- local time is UTC plus `world.offset` seconds.

local fs = require("@lune/fs")
local luau = require("@lune/luau")
local serde = require("@lune/serde")

local stub = {}

export type Agent = { pane: number, state: string, omp_session_file: string?, cwd: string }
export type Session = { id: number, name: string, host: number, current: boolean, locked: boolean, tabs: number }

export type World = {
	files: { [string]: string },
	dirs: { [string]: boolean },
	now: number,
	offset: number,
	-- Panes the host still has, and the agent blocks windows see.
	panes: { [number]: boolean },
	agents: { Agent },
	next_pane: number,
	sessions: { Session },
	-- Every prompt that reached an agent: through try_ask (`pane`) or as a start (`command`).
	asked: { { pane: number, text: string } },
	started: { { pane: number, prompt: string, cwd: string, command: string, how: string, session: string, host: number } },
	-- What try_ask answers, and what makes starting an agent fail.
	ask_status: string,
	start_error: string?,
	tab_names: { [number]: string },
	-- Environment variables the halves see, beside HOME.
	env: { [string]: string },
}

export type Proc = { argv: { string }, opts: any, done: (any) -> () }

export type Host = {
	world: World,
	blocks: { [string]: any },
	hooks: { [string]: (...any) -> ...any },
	procs: { Proc },
	opened: { string },
	toasts: { string },
	-- Every op the block sent with cx:frame.
	frames: { any },
	cx: any,
	-- Fires the timer: one tick of the scheduler.
	tick: () -> (),
	-- A window half's message; the answer as it would arrive (through JSON).
	send: (data: any) -> any,
	-- Ends a check process with check.py's answer.
	finish: (proc: Proc, answer: any) -> (),
	state: () -> any,
}

export type Window = {
	world: World,
	key: string,
	hooks: { [string]: (...any) -> ...any },
	commands: { [string]: any },
	exports: { [string]: (...any) -> ...any },
	toasts: { string },
	-- The session shown and the pane focused in this window.
	shown: number,
	focus: number?,
	-- Answers that have not come back yet; `deliver = false` keeps them here until `answer()`.
	pending: { () -> () },
	deliver: boolean,
	-- Panes of the host this window does not show.
	blind: { [number]: boolean },
	-- The host each `cx.hosts:send` named.
	sent_to: { any },
	-- The panes of the session as `cx.session:panes()` lists them, and every block `cx:new_block` opened.
	block_panes: { { pane: number, block: string?, parked: boolean? } },
	new_blocks: { { kind: string, args: { string }?, pane: number, opts: any } },
	-- The tabs `cx.layout:even` was asked for.
	evened: { number },
	-- A click on a link: what the half's `tern.route.link` handler decided.
	link: (url: string) -> any,
	cx: any,
	tick: () -> (),
	answer: () -> (),
}

function stub.world(): World
	return {
		files = {},
		dirs = {},
		now = 1767607200, -- 2026-01-05 10:00:00 UTC, a Monday
		offset = 0,
		panes = {},
		agents = {},
		next_pane = 100,
		sessions = { { id = 1, name = "main", host = 0, current = true, locked = false, tabs = 1 } },
		asked = {},
		started = {},
		ask_status = "accepted",
		tab_names = {},
		env = {},
	}
end

--- The instant of a local wall-clock time in `world`.
function stub.at(world: World, year: number, month: number, day: number, hour: number, min: number): number
	return os.time({ year = year, month = month, day = day, hour = hour, min = min, sec = 0 }) - world.offset
end

local function json(value: any): any
	return serde.decode("json", serde.encode("json", value))
end

local function file_system(world: World): any
	local function inside(path: string, dir: string): string?
		if string.sub(path, 1, #dir + 1) == dir .. "/" then
			return string.match(string.sub(path, #dir + 2), "^[^/]+")
		end
		return nil
	end
	local function is_dir(path: string): boolean
		if world.dirs[path] then
			return true
		end
		for file in world.files do
			if inside(file, path) then
				return true
			end
		end
		for dir in world.dirs do
			if inside(dir, path) then
				return true
			end
		end
		return false
	end
	return {
		read = function(path: string, max: number?): string
			local text = world.files[path]
			if text == nil then
				error(`tern.fs.read {path}: No such file or directory (os error 2)`)
			elseif max and #text > max then
				error(`tern.fs.read {path}: larger than {max} bytes`)
			end
			return text
		end,
		write = function(path: string, text: string)
			world.files[path] = text
		end,
		exists = function(path: string): boolean
			return world.files[path] ~= nil or is_dir(path)
		end,
		list = function(path: string): { string }
			if not is_dir(path) then
				error(`tern.fs.list {path}: No such file or directory (os error 2)`)
			end
			local names: { [string]: boolean } = {}
			for file in world.files do
				local name = inside(file, path)
				if name then
					names[name] = true
				end
			end
			for dir in world.dirs do
				local name = inside(dir, path)
				if name then
					names[name] = true
				end
			end
			local out: { string } = {}
			for name in names do
				table.insert(out, name)
			end
			table.sort(out)
			return out
		end,
		mkdir = function(path: string)
			world.dirs[path] = true
		end,
		remove = function(path: string)
			world.files[path] = nil
			world.dirs[path] = nil
			for file in table.clone(world.files) do
				if inside(file, path) then
					world.files[file] = nil
				end
			end
			for dir in table.clone(world.dirs) do
				if inside(dir, path) then
					world.dirs[dir] = nil
				end
			end
		end,
	}
end

-- `os` as Tern has it: `os.time(table)` reads local time, here UTC plus the world's offset.
local function clock(world: World): any
	return {
		clock = os.clock,
		time = function(fields: any?): number
			if fields == nil then
				return world.now
			end
			return os.time(fields) - world.offset
		end,
		date = function(format: string, at: number?): any
			local t = at or world.now
			if string.sub(format, 1, 1) == "!" then
				return os.date(format, t)
			end
			return os.date("!" .. format, t + world.offset)
		end,
	}
end

local function nodes(): any
	local ui: { [string]: any } = {}
	for _, kind in { "text", "col", "row", "rule", "table", "list", "card", "section", "kv", "badge", "button", "overflow", "md", "code" } do
		ui[kind] = function(...: any): any
			return { k = kind, a = { ... } }
		end
	end
	ui.node = function(kind: string, props: any, children: any): any
		return { k = kind, p = props, c = children }
	end
	ui.span = function(t: string, s: string?): any
		return { t = t, s = s }
	end
	return ui
end

--- The node with id `id` in a region (`main`, `dock` or `layer`) of a view: ids follow the keys, as Tern's do.
function stub.find(view: any, id: string): any
	local node: any = nil
	for part in string.gmatch(id, "[^%.]+") do
		if node == nil then
			node = view[part]
		else
			local found: any = nil
			for i, child in node.c or {} do
				local key = if child.p and child.p.key ~= nil then tostring(child.p.key) else tostring(i - 1)
				if key == part then
					found = child
				end
			end
			node = found
		end
		if node == nil then
			return nil
		end
	end
	return node
end

--- All text in a view, line by line.
function stub.text(node: any): string
	local out: { string } = {}
	local function walk(n: any)
		if type(n) == "string" then
			table.insert(out, n)
		elseif type(n) == "table" then
			if type(n.t) == "string" then
				table.insert(out, n.t)
			end
			for k, v in n do
				if k ~= "t" and k ~= "s" then
					walk(v)
				end
			end
		end
	end
	walk(node)
	return table.concat(out, "\n")
end

-- Runs `root/entry` with the stand-in `tern`; `require("./x")` resolves relative to the requiring file.
local function load(root: string, entry: string, tern: any, world: World)
	local cache: { [string]: any } = {}
	local function run(path: string): any
		if cache[path] ~= nil then
			return cache[path]
		end
		local dir = string.match(path, "^(.*)/[^/]+$") or "."
		local function req(rel: string): any
			local target = string.gsub(rel, "^%./", dir .. "/")
			return run(target .. ".luau")
		end
		local chunk = luau.load(luau.compile(fs.readFile(path)), {
			debugName = path,
			environment = { tern = tern, require = req, os = clock(world) },
		})
		local value = chunk()
		cache[path] = if value == nil then true else value
		return cache[path]
	end
	run(root .. "/" .. entry)
end

local function base(world: World, timers: { () -> () }, hooks: { [string]: (...any) -> ...any }): any
	return {
		ui = nodes(),
		runtime = { os = "linux" },
		plugin = { id = "bots", name = "Bots", dir = "/plugin", data = "/data" },
		getenv = function(name: string): string?
			return world.env[name] or (if name == "HOME" then "/home/owner" else nil)
		end,
		json = {
			encode = function(value: any, pretty: boolean?): string
				return serde.encode("json", value, pretty)
			end,
			decode = function(text: string): any
				return serde.decode("json", text)
			end,
			array = function(t: any?): any
				return t or {}
			end,
			null = serde.decode("json", "null"),
		},
		log = { warn = function() end, info = function() end, error = function() end, debug = function() end },
		fs = file_system(world),
		timer = function(_ms: number, fn: () -> ()): any
			table.insert(timers, fn)
			return { cancel = function() end }
		end,
		on = function(name: string, fn: (...any) -> ...any)
			hooks[name] = fn
		end,
	}
end

--- Loads host.luau under `root` over `world`. Loading again over the same world is a reload.
function stub.host(root: string, world: World): Host
	local timers: { () -> () } = {}
	local h: Host = {
		world = world,
		blocks = {},
		hooks = {},
		procs = {},
		opened = {},
		toasts = {},
		frames = {},
		cx = nil,
		tick = function() end,
		send = function(): any
			return nil
		end,
		finish = function() end,
		state = function(): any
			return serde.decode("json", world.files["/data/state.json"])
		end,
	}
	local tern = base(world, timers, h.hooks)
	tern.process = {
		run = function(argv: { string }, opts: any, cb: (any) -> ())
			table.insert(h.procs, { argv = argv, opts = opts, done = cb })
		end,
	}
	tern.pane = {
		list = function(): { any }
			local out = { { pane = 1 } }
			for pane in world.panes do
				table.insert(out, { pane = pane })
			end
			return out
		end,
	}
	tern.block = {
		define = function(id: string, def: any)
			h.blocks[id] = def
		end,
	}
	h.cx = {
		pane = 1,
		cols = 240,
		rows = 60,
		cwd = "/work",
		render = function() end,
		frame = function(_self: any, ops: { any })
			for _, op in ops do
				table.insert(h.frames, op)
			end
		end,
		open = function(_self: any, target: string)
			table.insert(h.opened, target)
		end,
		toast = function(_self: any, _level: string, text: string, sub: string?)
			table.insert(h.toasts, text .. (if sub then ": " .. sub else ""))
		end,
	}
	h.tick = function()
		local fn = table.remove(timers)
		table.clear(timers)
		assert(fn, "the host armed no timer")()
	end
	h.send = function(data: any): any
		local answer = h.hooks.message({ data = json(data), reply = function() end }, nil)
		return if answer == nil then nil else json(answer)
	end
	h.finish = function(proc: Proc, answer: any)
		local request = serde.decode("json", proc.opts.stdin)
		answer.tag = request.tag
		proc.done({ status = 0, stdout = serde.encode("json", answer) .. "\n", stderr = "", timed_out = false })
	end
	load(root, "host.luau", tern, world)
	return h
end

--- Loads window.luau under `root` over `world`; its `cx.hosts:send` reaches `host` (a function, so a test can
--- swap the host half under a window).
function stub.window(root: string, world: World, key: string, host: () -> Host): Window
	local timers: { () -> () } = {}
	local w: Window
	w = {
		world = world,
		key = key,
		hooks = {},
		commands = {},
		exports = {},
		toasts = {},
		shown = 1,
		focus = 1,
		pending = {},
		deliver = true,
		blind = {},
		sent_to = {},
		block_panes = {},
		new_blocks = {},
		evened = {},
		link = function(): any
			return nil
		end,
		cx = nil,
		tick = function() end,
		answer = function() end,
	}
	local cx: any = {}
	cx.window_key = function(): string
		return key
	end
	cx.toast = function(_self: any, _level: string, text: string, sub: string?)
		table.insert(w.toasts, text .. (if sub then ": " .. sub else ""))
	end
	cx.hosts = {
		-- Host 0 is this machine, host 7 a remote one.
		list = function(): { any }
			return { { id = 0, name = "here", kind = "local" }, { id = 7, name = "lab", kind = "remote" } }
		end,
		switch = function(_self: any, host: any)
			assert(host == "local", "the stand-in only switches to the local host")
			for _, s in world.sessions do
				if s.host == 0 then
					w.shown = s.id
					return
				end
			end
		end,
		send = function(_self: any, target: any, data: any): any
			table.insert(w.sent_to, target)
			return {
				next = function(_awaitable: any, fn: (any, string?, any) -> ())
					-- The host half answers now; the answer reaches this VM now or when the test lets it.
					local answer = host().send(data)
					local function come()
						fn(answer, nil, cx)
					end
					if w.deliver then
						come()
					else
						table.insert(w.pending, come)
					end
				end,
			}
		end,
	}
	cx.agents = {
		list = function(): { Agent }
			local seen: { Agent } = {}
			for _, agent in world.agents do
				if not w.blind[agent.pane] then
					table.insert(seen, agent)
				end
			end
			return seen
		end,
		try_ask = function(_self: any, pane: number, text: string): any
			for _, agent in world.agents do
				if agent.pane == pane and agent.state ~= "exited" then
					if world.ask_status == "accepted" then
						table.insert(world.asked, { pane = pane, text = text })
					end
					return { status = world.ask_status }
				end
			end
			return { status = "exited" }
		end,
		-- As Tern does: the new tab is shown and takes the focus.
		start = function(_self: any, opts: any): number
			if world.start_error then
				error(world.start_error)
			end
			world.next_pane += 1
			local pane = world.next_pane
			world.panes[pane] = true
			table.insert(world.agents, { pane = pane, state = "working", cwd = opts.cwd })
			local session, on_host = "", 0
			for _, s in world.sessions do
				if s.id == w.shown then
					session, on_host = s.name, s.host
				end
			end
			table.insert(world.started, {
				pane = pane,
				prompt = opts.prompt,
				cwd = opts.cwd,
				command = opts.command,
				how = opts.how,
				session = session,
				host = on_host,
			})
			w.focus = pane
			return pane
		end,
	}
	cx.sessions = {
		list = function(): { Session }
			return world.sessions
		end,
		current = function(): Session
			for _, s in world.sessions do
				if s.id == w.shown then
					return s
				end
			end
			error("no session is shown")
		end,
		-- As Tern does: on the host of the session that is shown.
		create = function(_self: any, opts: any): Session
			local on_host = 0
			for _, s in world.sessions do
				if s.id == w.shown then
					on_host = s.host
				end
			end
			local session = { id = #world.sessions + 1, name = opts.name, host = on_host, current = true, locked = false, tabs = 1 }
			table.insert(world.sessions, session)
			w.shown = session.id
			w.focus = nil
			return session
		end,
		switch = function(_self: any, id: number)
			w.shown = id
		end,
	}
	cx.new_block = function(_self: any, kind: string, args: { string }?, _where: string?, opts: any): number?
		world.next_pane += 1
		local pane = world.next_pane
		table.insert(w.new_blocks, { kind = kind, args = args, pane = pane, opts = opts })
		table.insert(w.block_panes, { pane = pane, block = kind })
		w.focus = pane
		return pane
	end
	cx.session = {
		panes = function(): { any }
			return w.block_panes
		end,
		focused = function(): number?
			return w.focus
		end,
		tab_of = function(_self: any, pane: number): number
			return pane + 1000
		end,
		-- Every block pane in one row, in the order they opened.
		layout = function(_self: any, tab: number): any
			local root: any = nil
			for _, pane in w.block_panes do
				root = if root then { split = "right", root, { pane = pane.pane } } else { pane = pane.pane }
			end
			return if root then { tab = tab, root = root } else nil
		end,
		pane = function(_self: any, pane: number): any
			return if (world.panes[pane] or pane == 1) and not w.blind[pane] then { pane = pane, title = "" } else nil
		end,
	}
	cx.layout = {
		name_tab = function(_self: any, tab: number, name: string)
			world.tab_names[tab] = name
		end,
		focus = function(_self: any, pane: number)
			w.focus = pane
		end,
		even = function(_self: any, tab: number)
			table.insert(w.evened, tab)
		end,
	}
	w.cx = cx

	local tern = base(world, timers, w.hooks)
	tern.chrome = { status = function() end, refresh = function() end }
	tern.route = {
		link = function(handler: (any, any) -> any)
			w.link = function(url: string): any
				return handler({ url = url }, cx)
			end
		end,
	}
	tern.command = function(def: any)
		w.commands[def.id] = def
	end
	tern.carly = {
		export = function(name: string, _spec: any, fn: (...any) -> ...any)
			w.exports[name] = fn
		end,
	}
	w.tick = function()
		local fn: any = table.remove(timers)
		table.clear(timers)
		assert(fn, "the window armed no timer")(cx)
	end
	w.answer = function()
		local waiting = w.pending
		w.pending = {}
		for _, come in waiting do
			come()
		end
	end
	load(root, "window.luau", tern, world)
	return w
end

return stub
