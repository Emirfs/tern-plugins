--!strict
-- A runtime stand-in to run host.luau without Tern: nodes are plain tables, backend processes are kept until the
-- test answers them, and what the pane asks of the window (toasts, opens) is recorded.

local fs = require("@lune/fs")
local luau = require("@lune/luau")
local serde = require("@lune/serde")

local stub = {}

-- Stands for `tern.json.null`.
local NULL = table.freeze({})

export type Proc = { request: any, done: (any) -> () }

export type Harness = {
	blocks: { [string]: any },
	hooks: { [string]: (...any) -> any },
	-- Backend runs not answered yet, oldest first.
	procs: { Proc },
	toasts: { { level: string, text: string, sub: string? } },
	-- What was opened: `from` says through which cx ("pane": the one the block keeps, "sender": the one an event
	-- or key came with, which acts in the window that sent it), `window` the window key it named, if any.
	opened: { { target: string, from: string, window: string? } },
	copied: { string },
	-- The node that was last given the caret with a `focus` frame op; nil once it was taken away.
	focused: string?,
	-- The plugin's key-value store.
	kv: { [string]: any },
	renders: number,
	-- The cx of pane 1, as `init` gets it, and the cx to hand to its `event` and `key`.
	cx: any,
	sender: any,
	-- The cx of another pane.
	pane: (id: number) -> any,
	-- How many runs of `op` wait for an answer.
	pending: (op: string) -> number,
	-- Answers the oldest waiting run of `op` as backend.py would: `{data = …}` or `{error = …}`.
	answer: (op: string, reply: { data: any?, error: string? }) -> any,
}

local function nodes(): any
	local ui: { [string]: any } = {}
	for _, kind in { "text", "col", "row", "table", "card", "section", "md", "progress", "button", "badge", "kv" } do
		ui[kind] = function(...: any): any
			return { k = kind, a = { ... } }
		end
	end
	ui.span = function(t: string, s: string?): any
		return { t = t, s = s }
	end
	ui.node = function(kind: string, props: any, children: any): any
		return { k = kind, p = props, c = children }
	end
	return ui
end

--- All text in a view or a node, line by line.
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
				if k ~= "t" and k ~= "s" and k ~= "dot" then
					walk(v)
				end
			end
		end
	end
	walk(node)
	return table.concat(out, "\n")
end

--- Every node in a view that `want` accepts, in drawing order. A node made by `ui.node` has its kind in `k`, its
--- props in `p` and its children in `c`.
function stub.all(node: any, want: (any) -> boolean): { any }
	local out: { any } = {}
	local function walk(n: any)
		if type(n) ~= "table" then
			return
		end
		if type(n.k) == "string" and want(n) then
			table.insert(out, n)
		end
		for _, v in n do
			walk(v)
		end
	end
	walk(node)
	return out
end

--- The nodes with a role, and the first node with a key.
function stub.role(node: any, role: string): { any }
	return stub.all(node, function(n)
		return type(n.p) == "table" and n.p.role == role
	end)
end

function stub.keyed(node: any, key: string): any
	return stub.all(node, function(n)
		return type(n.p) == "table" and n.p.key == key
	end)[1]
end

--- The rows of the first table in a view: `{id, menu, text}` in drawing order.
function stub.rows(node: any): { { id: string, menu: { string }, text: string } }
	local found: { any }? = nil
	local function walk(n: any)
		if found or type(n) ~= "table" then
			return
		end
		if n.k == "table" then
			found = n.a[2]
			return
		end
		for _, v in n do
			walk(v)
		end
	end
	walk(node)
	local out = {}
	for _, row in found or {} do
		table.insert(out, { id = row.id, menu = row.menu or {}, text = stub.text(row.cells) })
	end
	return out
end

--- Loads the host.luau under `root` with the stub.
function stub.host(root: string): Harness
	local h: Harness
	h = {
		blocks = {},
		hooks = {},
		procs = {},
		toasts = {},
		opened = {},
		copied = {},
		focused = nil,
		kv = {},
		renders = 0,
		cx = nil,
		sender = nil,
		pane = function(_id: number): any
			return nil
		end,
		pending = function(op: string): number
			local n = 0
			for _, proc in h.procs do
				if proc.request.op == op then
					n += 1
				end
			end
			return n
		end,
		answer = function(op: string, reply): any
			for i, proc in h.procs do
				if proc.request.op == op then
					table.remove(h.procs, i)
					proc.done({ status = 0, stdout = serde.encode("json", reply), stderr = "" })
					return proc.request
				end
			end
			error(`no backend run of "{op}" is waiting`)
		end,
	}

	local tern = {
		ui = nodes(),
		plugin = { dir = root, data = root .. "/no-such-data" },
		getenv = function(_name: string): string?
			return nil
		end,
		json = {
			null = NULL,
			decode = function(text: string): any
				return serde.decode("json", text)
			end,
			encode = function(value: any): string
				return serde.encode("json", value)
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
		fs = {
			exists = function(_path: string): boolean
				return false
			end,
		},
		process = {
			run = function(_argv: { string }, opts: any, cb: (any, any) -> ())
				table.insert(h.procs, {
					request = serde.decode("json", opts.stdin),
					done = function(result: any)
						cb(result, nil)
					end,
				})
			end,
		},
		timer = function(_ms: number, _fn: () -> ()): any
			return { cancel = function() end }
		end,
		on = function(name: string, fn: (...any) -> any)
			h.hooks[name] = fn
		end,
		block = {
			define = function(id: string, def: any)
				h.blocks[id] = def
			end,
		},
	}

	local function cx(pane: number, from: string): any
		return {
			pane = pane,
			cols = 120,
			rows = 40,
			render = function()
				h.renders += 1
			end,
			toast = function(_self: any, level: string, text: string, sub: string?)
				table.insert(h.toasts, { level = level, text = text, sub = sub })
			end,
			open = function(_self: any, target: string, opts: any)
				table.insert(h.opened, { target = target, from = from, window = opts and opts.window })
			end,
			copy = function(_self: any, text: string)
				table.insert(h.copied, text)
			end,
			frame = function(_self: any, ops: { any })
				for _, op in ops do
					if op[1] == "focus" then
						h.focused = if op[2] == NULL then nil else op[2]
					end
				end
			end,
		}
	end
	h.cx = cx(1, "pane")
	h.sender = cx(1, "sender")
	h.pane = function(id: number): any
		return cx(id, "pane")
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
