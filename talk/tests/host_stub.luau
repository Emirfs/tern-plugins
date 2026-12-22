--!strict
-- Runs host.luau without Tern: a disk in memory that outlives a "reload" (a second host on the same disk),
-- timers fired on demand, recorded processes, a clock the test moves, and `h.send` for a window's message.
-- Behaves like Windows (data in `C:\data\talk`, the bots plugin's in `C:\data\bots`).

local fs = require("@lune/fs")
local luau = require("@lune/luau")
local serde = require("@lune/serde")

local stub = {}

export type Disk = {
	files: { [string]: string },
	dirs: { [string]: boolean },
	--- Writing a path that contains this fails (a full disk, a locked file).
	refuse: string?,
	--- The names of the files written, in order.
	written: { string },
}

stub.DATA = "C:\\data\\talk"
stub.BOTS = "C:\\data\\bots"

local function parent(path: string): string
	return string.match(path, "^(.*)\\[^\\]+$") or ""
end

function stub.disk(): Disk
	return { files = {}, dirs = { ["C:\\data"] = true, [stub.DATA] = true }, refuse = nil, written = {} }
end

local function roundtrip(value: any): any
	if value == nil then
		return nil
	end
	return serde.decode("json", serde.encode("json", value))
end

--- All text in a view, line by line.
function stub.text(node: any): string
	local out: { string } = {}
	local function walk(n: any)
		if type(n) == "string" then
			table.insert(out, n)
		elseif type(n) == "table" then
			for _, v in n do
				walk(v)
			end
		end
	end
	walk(node)
	return table.concat(out, "\n")
end

function stub.key(name: string, text: string?): any
	return { name = name, text = text, ctrl = false, alt = false, meta = false, shift = false }
end

--- Loads the host.luau under `root` on `disk`, at wall-clock second `now`.
function stub.host(root: string, disk: Disk, now: number): any
	local h: any = {
		disk = disk,
		now = now,
		blocks = {},
		handlers = {},
		timers = {},
		procs = {},
		renders = 0,
	}

	local ui = setmetatable({}, {
		__index = function(_, kind: string)
			return function(...: any): any
				return { k = kind, a = { ... } }
			end
		end,
	})

	local tern: any = {
		ui = ui,
		context = "host",
		plugin = { id = "talk", name = "Talk", dir = "C:\\plugins\\talk", data = stub.DATA },
		runtime = { os = "windows", jit = false },
		getenv = function(_name: string): string?
			return nil
		end,
		log = { debug = function() end, info = function() end, warn = function() end, error = function() end },
		json = {
			encode = function(value: any): string
				return serde.encode("json", value)
			end,
			decode = function(text: string): any
				return serde.decode("json", text)
			end,
			array = function(t: any?): any
				return t or {}
			end,
		},
		fs = {
			read = function(path: string, max: number?): string
				local text = disk.files[path]
				if text == nil then
					error(`tern.fs.read {path}: not found`)
				elseif max and #text > max then
					error(`tern.fs.read {path}: too large`)
				end
				return text
			end,
			write = function(path: string, text: string)
				if disk.refuse and string.find(path, disk.refuse, 1, true) then
					error(`tern.fs.write {path}: disk full`)
				elseif not disk.dirs[parent(path)] then
					error(`tern.fs.write {path}: no such directory`)
				end
				disk.files[path] = text
				table.insert(disk.written, string.match(path, "([^\\]+)$") :: string)
			end,
			list = function(path: string): { string }
				if not disk.dirs[path] then
					error(`tern.fs.list {path}: not found`)
				end
				local out: { string } = {}
				for p in disk.files do
					if parent(p) == path then
						table.insert(out, string.match(p, "([^\\]+)$") :: string)
					end
				end
				table.sort(out)
				return out
			end,
			exists = function(path: string): boolean
				return disk.files[path] ~= nil or disk.dirs[path] == true
			end,
			mkdir = function(path: string)
				local p = path
				while p ~= "" and not disk.dirs[p] do
					disk.dirs[p] = true
					p = parent(p)
				end
			end,
			remove = function(path: string)
				if disk.files[path] == nil then
					error(`tern.fs.remove {path}: not found`)
				end
				disk.files[path] = nil
			end,
		},
		process = {
			run = function(argv: { string }, opts: any, cb: any)
				table.insert(h.procs, { argv = argv, opts = opts, done = cb })
			end,
		},
		timer = function(_ms: number, fn: () -> ()): any
			table.insert(h.timers, fn)
			return { cancel = function() end }
		end,
		on = function(name: string, fn: any)
			h.handlers[name] = fn
		end,
		block = {
			define = function(id: string, def: any)
				h.blocks[id] = def
			end,
		},
	}

	--- A block's cx for pane `pane`.
	h.cx = function(pane: number): any
		return {
			pane = pane,
			cols = 120,
			rows = 40,
			render = function()
				h.renders += 1
			end,
		}
	end

	--- Lets `seconds` pass and runs every pending timer once (they re-arm themselves).
	h.tick = function(seconds: number?)
		h.now += seconds or 0
		local due = h.timers
		h.timers = {}
		for _, fn in due do
			fn()
		end
	end

	--- A window half's `cx.hosts:send`: the answer, through JSON both ways as in Tern.
	h.send = function(data: any): any
		return roundtrip(h.handlers.message({ data = roundtrip(data), window = nil, reply = function() end }, {}))
	end

	--- A file of the data folder decoded (`nil` when missing); `.jsonl` gives its rows.
	h.read = function(name: string): any
		local text = disk.files[stub.DATA .. "\\" .. name]
		if text == nil then
			return nil
		elseif string.find(name, ".jsonl", 1, true) then
			local rows = {}
			for line in string.gmatch(text, "[^\n]+") do
				local row = serde.decode("json", line)
				if row.id then
					table.insert(rows, row)
				end
			end
			return rows
		end
		return serde.decode("json", text)
	end

	--- What an agent's MCP server leaves in the outbox; the request's id.
	h.request = function(from_pane: number, to: string, text: string): string
		h.requests = (h.requests or 0) + 1
		local id = string.format("%d-%04d", h.now * 1000, h.requests)
		disk.files[`{stub.DATA}\\outbox\\{id}.json`] = serde.encode("json", {
			v = 1,
			id = id,
			at = h.now * 1000,
			from_pane = string.format("%.0f", from_pane),
			to = to,
			text = text,
		})
		return id
	end

	local cache: { [string]: any } = {}
	local function load(path: string): any
		if cache[path] ~= nil then
			return cache[path]
		end
		local dir = string.match(path, "^(.*)/[^/]+$") or "."
		local function req(rel: string): any
			local target = string.gsub(rel, "^%./", dir .. "/")
			return load(target .. ".luau")
		end
		local clock = table.clone(os) :: any
		clock.time = function(): number
			return h.now
		end
		local chunk = luau.load(luau.compile(fs.readFile(path)), { environment = { tern = tern, require = req, os = clock } })
		local value = chunk()
		cache[path] = if value == nil then true else value
		return cache[path]
	end
	load(root .. "/host.luau")
	return h
end

return stub
