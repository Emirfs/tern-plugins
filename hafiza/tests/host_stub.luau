--!strict
-- A runtime stand-in to run host.luau without Tern: nodes are plain tables, processes are kept and the test
-- finishes them, the file system is the given set of paths and files, `cx` records what the block asked for.

local fs = require("@lune/fs")
local luau = require("@lune/luau")
local serde = require("@lune/serde")

local stub = {}

export type Proc = { argv: { string }, opts: any, done: (any) -> () }

export type Harness = {
	blocks: { [string]: any },
	-- `tern.on` handlers by event name.
	hooks: { [string]: (any, any) -> any },
	procs: { Proc },
	env: { [string]: string },
	-- Folders that exist.
	dirs: { [string]: boolean },
	-- File contents by path.
	files: { [string]: string },
	renders: number,
	-- Paths given to `cx:open`.
	opened: { string },
	-- Toasts as `level: text`.
	toasts: { string },
	-- Raw frame ops, in order.
	ops: { any },
	cx: any,
	-- Finishes a pending process with this stdout.
	finish: (proc: Proc, result: { stdout: string?, data: any?, status: number?, stderr: string?, timed_out: boolean? }) -> (),
	-- A new block (init), with its launch args.
	start: (args: { string }?, saved: any?) -> any,
	-- The view's text, line by line, after sending the focus ops the view owes.
	text: (state: any) -> string,
}

stub.DATA = "D:/data/hafiza"
stub.NULL = { null = true }

local function nodes(): any
	local ui: { [string]: any } = {}
	for _, kind in { "text", "col", "row", "table", "card", "section", "md", "kv", "button" } do
		ui[kind] = function(...: any): any
			return { k = kind, a = { ... } }
		end
	end
	ui.span = function(t: string, s: string?): any
		return { t = t, s = s }
	end
	ui.node = function(kind: string, props: any, children: any): any
		return { k = kind, p = props, a = { children } }
	end
	return ui
end

--- All text in a view, line by line (keys and other props are left out, except an input's text and a table's
--- empty state).
function stub.text(node: any): string
	local out: { string } = {}
	local function walk(n: any)
		if type(n) == "string" then
			table.insert(out, n)
		elseif type(n) == "table" then
			if type(n.t) == "string" then
				table.insert(out, n.t)
				return
			end
			if n.k == "input" then
				table.insert(out, "[" .. n.p.text .. "]")
				return
			end
			for k, v in n do
				if k ~= "k" and k ~= "p" and k ~= "id" and k ~= "key" and k ~= "selected" and k ~= "menu" and k ~= "head" then
					walk(v)
				end
			end
		end
	end
	walk(node)
	return table.concat(out, "\n")
end

--- Loads the host.luau under `root` with the stub.
function stub.host(root: string): Harness
	local h: Harness = {
		blocks = {}, hooks = {}, procs = {}, env = {}, dirs = {}, files = {}, renders = 0, opened = {}, toasts = {},
		ops = {}, cx = nil, finish = function() end, start = function() return nil end, text = function() return "" end,
	}

	local tern = {
		ui = nodes(),
		plugin = { id = "hafiza", data = stub.DATA },
		getenv = function(name: string): string?
			return h.env[name]
		end,
		json = {
			null = stub.NULL,
			decode = function(text: string): any
				return serde.decode("json", text)
			end,
			encode = function(value: any): string
				return serde.encode("json", value)
			end,
		},
		fs = {
			exists = function(path: string): boolean
				return h.dirs[path] == true or h.files[path] ~= nil
			end,
			read = function(path: string, _max: number?): string
				local text = h.files[path]
				if text == nil then
					error("no such file: " .. path)
				end
				return text
			end,
		},
		process = {
			run = function(argv: { string }, opts: any, cb: (any, any) -> ())
				table.insert(h.procs, {
					argv = argv,
					opts = opts,
					done = function(result: any)
						cb(result, nil)
					end,
				})
			end,
		},
		timer = function(_ms: number, _fn: () -> ()): any
			return { cancel = function() end }
		end,
		block = {
			define = function(id: string, def: any)
				h.blocks[id] = def
			end,
		},
		on = function(name: string, fn: (any, any) -> any)
			h.hooks[name] = fn
		end,
	}

	h.cx = {
		pane = 7,
		cols = 120,
		rows = 40,
		render = function()
			h.renders += 1
		end,
		open = function(_self: any, path: string)
			table.insert(h.opened, path)
		end,
		toast = function(_self: any, level: string, text: string, _sub: string?)
			table.insert(h.toasts, level .. ": " .. text)
		end,
		frame = function(_self: any, ops: { any })
			for _, op in ops do
				table.insert(h.ops, op)
			end
		end,
	}

	h.finish = function(proc: Proc, result)
		proc.done({
			status = result.status or 0,
			stdout = if result.stdout ~= nil then result.stdout elseif result.data ~= nil then serde.encode("json", result.data) else "",
			stderr = result.stderr or "",
			timed_out = result.timed_out == true,
		})
	end

	h.start = function(args: { string }?, saved: any?): any
		return h.blocks.panel.init(h.cx, args or {}, saved)
	end

	h.text = function(state: any): string
		return stub.text(h.blocks.panel.view(state, h.cx).main)
	end

	-- `require("./x")` resolves relative to the requiring file's folder.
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
		local chunk = luau.load(luau.compile(fs.readFile(path)), { environment = { tern = tern, require = req } })
		local value = chunk()
		cache[path] = if value == nil then true else value
		return cache[path]
	end
	load(root .. "/host.luau")
	return h
end

return stub
