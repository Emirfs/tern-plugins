--!strict
-- Runs window.luau without Tern: timers fired on demand, a clock the test moves, captured commands, exports
-- and event handlers, and a fake window `cx` whose agents, `try_ask` answers and transcripts the test sets.
-- `cx.hosts:send` is recorded; the test answers it as the host half would.

local fs = require("@lune/fs")
local luau = require("@lune/luau")

local stub = {}

function stub.new(root: string): any
	local h: any = {
		now = 0,
		timers = {},
		commands = {},
		exports = {},
		handlers = {},
		-- The fake window.
		key = "",
		agents = {},
		-- Pane → what try_ask answers (a status, or `error` to raise).
		status = {},
		transcripts = {},
		-- Panes this window lists as agents but does not show: it has no title for them.
		unseen = {},
		asked = {},
		sent = {},
		toasts = {},
		notified = {},
		removed = {},
		in_front = false,
		blocks = {},
	}

	local cx: any = {}
	function cx.window_key(_self: any): string
		return h.key
	end
	function cx.toast(_self: any, level: string, text: string, sub: string?)
		table.insert(h.toasts, { level = level, text = text, sub = sub })
	end
	function cx.notify(_self: any, opts: any): boolean
		if h.in_front then
			return false
		end
		table.insert(h.notified, opts)
		return true
	end
	function cx.remove_notification(_self: any, id: string?)
		table.insert(h.removed, id)
	end
	function cx.new_block(_self: any, kind: string): number?
		table.insert(h.blocks, kind)
		return 77
	end
	cx.agents = {
		list = function(_self: any): { any }
			return h.agents
		end,
		try_ask = function(_self: any, pane: number, text: string): any
			table.insert(h.asked, { pane = pane, text = text })
			local status = h.status[pane] or "accepted"
			if status == "error" then
				error("that pane runs no agent")
			end
			return { status = status }
		end,
		transcript = function(_self: any, pane: number, _opts: any): { any }
			return h.transcripts[pane] or {}
		end,
	}
	cx.session = {
		pane = function(_self: any, pane: number): any
			return if h.unseen[pane] then nil else { pane = pane, title = `pane {pane}` }
		end,
		panes = function(_self: any): { any }
			return {}
		end,
	}
	cx.layout = { focus = function() end }
	cx.hosts = {
		send = function(_self: any, host: any, data: any, _opts: any): any
			local entry: any = { host = host, data = data, fn = nil }
			table.insert(h.sent, entry)
			return {
				next = function(_awaitable: any, fn: any)
					entry.fn = fn
				end,
			}
		end,
	}
	h.cx = cx

	local tern: any = {
		context = "window",
		plugin = { id = "talk", name = "Talk", dir = "C:\\plugins\\talk", data = "C:\\data\\talk" },
		now = function(): number
			return h.now
		end,
		-- Not SHA-256: equal texts give equal strings, different ones different, which is all that is asked.
		sha256 = function(data: string): string
			return "hash of " .. data
		end,
		json = {
			array = function(t: any?): any
				return t or {}
			end,
		},
		timer = function(_ms: number, fn: any): any
			table.insert(h.timers, fn)
			return { cancel = function() end }
		end,
		on = function(name: string, fn: any)
			h.handlers[name] = fn
		end,
		command = function(def: any)
			h.commands[def.id] = def
		end,
		carly = {
			export = function(name: string, spec: any, fn: any)
				h.exports[name] = { spec = spec, fn = fn }
			end,
		},
	}

	--- Lets `ms` pass and fires the pending timers once.
	h.tick = function(ms: number?)
		h.now += ms or 1000
		local due = h.timers
		h.timers = {}
		for _, fn in due do
			fn(cx)
		end
	end

	--- The oldest message to the host half not answered yet, taken off the list.
	h.next = function(): any
		for i, entry in h.sent do
			if entry.fn then
				table.remove(h.sent, i)
				return entry
			end
		end
		return nil
	end

	--- Answers `entry` as the host half would (`problem`: the call failed instead).
	h.answer = function(entry: any, answer: any, problem: string?)
		entry.fn(answer, problem, cx)
	end

	--- Calls export `name` as Carly does: its arguments, then a fresh cx and the call.
	h.call = function(name: string, ...: any): any
		local call: any = { replied = nil, failed = nil }
		function call.reply(self: any, value: any): boolean
			self.replied = value
			return true
		end
		function call.fail(self: any, message: string): boolean
			self.failed = message
			return true
		end
		function call.wait(_self: any, _ms: number?): any
			return "wait"
		end
		local args = table.pack(...)
		args[args.n + 1] = cx
		args[args.n + 2] = call
		h.exports[name].fn(table.unpack(args, 1, args.n + 2))
		return call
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
		local chunk = luau.load(luau.compile(fs.readFile(path)), { environment = { tern = tern, require = req } })
		local value = chunk()
		cache[path] = if value == nil then true else value
		return cache[path]
	end
	load(root .. "/window.luau")
	return h
end

return stub
