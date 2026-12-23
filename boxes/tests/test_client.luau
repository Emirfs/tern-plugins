--!strict
-- lib/client against a fake helper: finding bun, `ensure`, the long poll, the backoff, `/rpc`.
local check = require("./check")
local stub = require("./stub")
local Client = require("../lib/client")

type Proc = { argv: { string }, cb: (any) -> (), done: boolean }
type Fetch = { url: string, opts: any, cb: (any) -> (), done: boolean }
type Timer = { ms: number, fn: () -> (), done: boolean }

local CONFIG = stub.DATA .. "\\config.json"
local INSTALLED = stub.HOME .. "\\.bun\\bin\\bun.exe"

local function harness()
	local h = {
		procs = {} :: { Proc },
		fetches = {} :: { Fetch },
		timers = {} :: { Timer },
		files = {} :: { [string]: string },
		missing = {} :: { [string]: boolean },
		now = 0,
		states = {} :: { any },
		changes = 0,
	}
	local client = Client.new({
		run = function(argv, _opts, cb)
			if h.missing[argv[1]] then
				error("program not found: " .. argv[1])
			end
			table.insert(h.procs, { argv = argv, cb = cb, done = false })
		end,
		fetch = function(url, opts, cb)
			table.insert(h.fetches, { url = url, opts = opts, cb = cb, done = false })
		end,
		timer = function(ms, fn)
			table.insert(h.timers, { ms = ms, fn = fn, done = false })
		end,
		exists = function(path)
			return h.files[path] ~= nil
		end,
		read = function(path)
			return h.files[path]
		end,
		getenv = function(name)
			return if name == "USERPROFILE" then stub.HOME else nil
		end,
		encode = stub.encode,
		decode = stub.decode,
		now = function()
			return h.now
		end,
		dir = stub.DIR,
		data = stub.DATA,
		windows = true,
		on_state = function(state)
			table.insert(h.states, state)
		end,
		on_change = function()
			h.changes += 1
		end,
	})

	local function last<T>(list: { T }): T
		return list[#list]
	end
	-- Ends the newest process.
	local function finish(result: { data: any?, status: number?, stderr: string?, timed_out: boolean? })
		local proc = last(h.procs)
		assert(not proc.done, "no process is running")
		proc.done = true
		proc.cb({
			status = result.status or 0,
			stdout = if result.data ~= nil then stub.encode(result.data) else "",
			stderr = result.stderr or "",
			timed_out = result.timed_out == true,
		})
	end
	-- Answers the newest request.
	local function answer(result: { data: any?, status: number?, body: string?, error: string?, timed_out: boolean? })
		local fetch = last(h.fetches)
		assert(not fetch.done, "no request waits")
		fetch.done = true
		fetch.cb({
			status = if result.error then 0 else result.status or 200,
			body = if result.data ~= nil then stub.encode(result.data) else result.body or "",
			error = result.error,
			timed_out = result.timed_out == true,
		})
	end
	-- Fires the newest timer after its delay.
	local function fire(): number
		local timer = last(h.timers)
		assert(not timer.done, "no timer waits")
		timer.done = true
		h.now += timer.ms
		timer.fn()
		return timer.ms
	end
	-- A healthy helper that has sent its first state.
	local function up(rev: number)
		client.start()
		finish({ data = stub.health() })
		answer({ data = { rev = rev, devices = {}, brokers = {} } })
	end
	return h, client, { finish = finish, answer = answer, fire = fire, up = up }
end

-- Start: `bun helper/cli.ts ensure`, the port from its health answer, then the state and a long poll
do
	local h, client, t = harness()
	client.start()
	check.same(h.procs[1].argv, { "bun", stub.DIR .. "\\helper\\cli.ts", "ensure" }, "ensure runs with bun from PATH")
	check.eq(#h.fetches, 0, "nothing is asked before the helper is healthy")
	t.finish({ data = stub.health() })
	check.eq(h.fetches[1].url, "http://127.0.0.1:7431/state", "the first state comes at once, from the port ensure reported")
	t.answer({ data = { rev = 1800000001, devices = {}, brokers = {} } })
	check.eq(#h.states, 1, "the state reaches the pane")
	check.eq(h.fetches[2].url, "http://127.0.0.1:7431/state?wait=1800000001&timeout=25000", "then a long poll on that revision")
	check.eq(client.problem, nil, "no problem")

	h.now += 25000
	t.answer({ data = { rev = 1800000001, devices = {}, brokers = {} } })
	check.eq(#h.states, 1, "an unchanged state after the wait is not a new state")
	check.eq(#h.fetches, 3, "and the poll goes on")
	t.answer({ data = { rev = 1800000002, devices = {}, brokers = {} } })
	check.eq(#h.states, 2, "a new revision is a new state")
end

-- Bun: config.json's path first, then PATH, then bun's own install folder
do
	local h, client = harness()
	h.files[CONFIG] = '{"bun": "D:\\\\tools\\\\bun.exe", "port": 7431}'
	client.start()
	check.eq(h.procs[1].argv[1], "D:\\tools\\bun.exe", "config.json's bun wins")

	local h2, client2 = harness()
	h2.missing.bun = true
	h2.files[INSTALLED] = ""
	client2.start()
	check.eq(h2.procs[1].argv[1], INSTALLED, "bun's install folder when PATH has none")

	local h3, client3 = harness()
	h3.missing.bun = true
	client3.start()
	check.eq(#h3.procs, 0, "nothing to run")
	check.truthy(stub.has(client3.problem or "", "Bun was not found"), "says bun is missing: " .. tostring(client3.problem))
	check.truthy(stub.has(client3.problem or "", CONFIG), "and where to point at it")
end

-- The daemon will not start: the last line of its error, then ensure again with a growing pause
do
	local h, client, t = harness()
	client.start()
	t.finish({ status = 1, stderr = "boxd: starting\nboxd: the credential store is locked\n" })
	check.eq(client.problem, "The helper did not start: boxd: the credential store is locked", "one line that says what is wrong")
	check.eq(client.retry_at, 1000, "the next try is a second away")

	local waits: { number } = {}
	for _ = 1, 8 do
		table.insert(waits, t.fire())
		check.eq(h.procs[#h.procs].argv[3], "ensure", "each try is an ensure")
		t.finish({ status = 1, stderr = "boxd: the credential store is locked" })
	end
	check.same(waits, { 1000, 2000, 4000, 8000, 16000, 32000, 60000, 60000 }, "1 s doubling to 60 s")

	-- It comes back: the pause starts over once a state arrived.
	t.fire()
	t.finish({ data = stub.health() })
	check.eq(client.problem, nil, "a healthy helper clears the problem")
	t.answer({ data = { rev = 5, devices = {}, brokers = {} } })
	t.answer({ error = "connection refused" })
	check.eq(h.timers[#h.timers].ms, 1000, "the next failure waits a second again")
end

-- The port answers but it is not boxd
do
	local _, client, t = harness()
	client.start()
	t.finish({ data = { ok = true, name = "something-else", port = 7431 } })
	check.truthy(stub.has(client.problem or "", "Port 7431 answers but it is not boxd"), "another program has the port: " .. tostring(client.problem))

	local _, client2, t2 = harness()
	client2.start()
	t2.finish({ data = stub.health() })
	t2.answer({ status = 200, body = "<html>hello</html>" })
	check.truthy(stub.has(client2.problem or "", "answers but it is not boxd"), "a stranger answering /state: " .. tostring(client2.problem))

	local _, client3, t3 = harness()
	client3.start()
	t3.finish({ status = 0, timed_out = true })
	check.truthy(stub.has(client3.problem or "", "gave no answer in 45 s"), "ensure that hangs: " .. tostring(client3.problem))
end

-- A failed poll: the problem, a pause, ensure, and the state is followed again
do
	local h, client, t = harness()
	t.up(7)
	t.answer({ error = "io: connection refused" })
	check.eq(client.problem, "The helper stopped answering: io: connection refused", "the poll's failure is the problem")
	check.eq(#h.procs, 1, "ensure waits for the pause")
	check.eq(t.fire(), 1000, "one second")
	check.eq(#h.procs, 2, "then ensure runs")
	t.finish({ data = stub.health() })
	check.eq(client.problem, nil, "healthy again")
	check.eq(h.fetches[#h.fetches].url, "http://127.0.0.1:7431/state?wait=7&timeout=25000", "the poll goes on from the revision it had")
	t.answer({ data = { rev = 1900000000, devices = {}, brokers = {} } })
	check.eq(#h.states, 2, "the new daemon's state arrives")
end

-- A helper that answers at once without a change is not polled in a spin
do
	local h, _, t = harness()
	t.up(7)
	t.answer({ data = { rev = 7, devices = {}, brokers = {} } })
	check.eq(#h.fetches, 2, "no request follows at once")
	check.eq(t.fire(), 1000, "it waits a second")
	check.eq(#h.fetches, 3, "then polls")
end

-- /rpc: data, the helper's refusal, and never a second send
do
	local h, client, t = harness()
	t.up(7)
	local got: { any } = {}
	local function keep(data: any, err: string?)
		table.insert(got, { data = data, err = err })
	end

	client.rpc("command", { box = "fa-0000aaaa", cmd = "STATUS" }, keep)
	local sent = h.fetches[#h.fetches]
	check.eq(sent.url, "http://127.0.0.1:7431/rpc", "rpc goes to /rpc")
	check.eq(sent.opts.method, "POST", "as a POST")
	check.eq(sent.opts.headers.Origin, nil, "without an Origin header (the helper refuses those)")
	check.same(stub.decode(sent.opts.body), { op = "command", box = "fa-0000aaaa", cmd = "STATUS" }, "the operation and its arguments in one object")
	t.answer({ data = { ok = true, data = { fw = "0.8.2" } } })
	check.same(got[1], { data = { fw = "0.8.2" } }, "the helper's data")

	client.rpc("command", { box = "fa-0000aaaa", cmd = "GPIO WRITE 4 1" }, keep)
	t.answer({ data = { ok = false, error = "The board did not answer in 15 s." } })
	check.same(got[2], { err = "The board did not answer in 15 s." }, "the helper's own sentence")

	-- A call that times out is reported, not repeated, and does not declare the helper dead.
	local before = #h.fetches
	client.rpc("camera", { box = "fa-0000aaaa" }, keep, 180000)
	check.eq(h.fetches[#h.fetches].opts.timeout_ms, 180000, "a slow call gets its own time")
	t.answer({ error = "timeout: global", timed_out = true })
	check.truthy(stub.has(got[3].err, "gave no answer to \"camera\" in 180 s"), "says what gave no answer: " .. tostring(got[3].err))
	check.eq(#h.fetches, before + 1, "not sent again")
	check.eq(client.problem, nil, "a slow board is not a dead helper")

	-- A call that cannot reach the helper is reported, not repeated; ensure follows after the pause.
	client.rpc("command", { box = "fa-0000aaaa", cmd = "GPIO WRITE 4 1" }, keep)
	before = #h.fetches
	t.answer({ error = "io: connection refused" })
	check.truthy(stub.has(got[4].err, "stopped answering"), "the caller hears it")
	check.eq(#h.fetches, before, "the command is not sent a second time")
	check.truthy(client.problem ~= nil, "the helper is down")

	-- While it is down a call fails at once with the reason.
	client.rpc("list", nil, keep)
	check.eq(got[5].err, client.problem, "no request while the helper is down")
	check.eq(#h.fetches, before, "nothing was sent")
end

-- A call made while ensure runs waits for it
do
	local h, client, t = harness()
	local got: { any } = {}
	client.start()
	client.rpc("list", nil, function(data, err)
		table.insert(got, { data = data, err = err })
	end)
	check.eq(#h.fetches, 0, "held until the helper is healthy")
	t.finish({ data = stub.health() })
	local rpc: Fetch? = nil
	for _, fetch in h.fetches do
		if stub.has(fetch.url, "/rpc") then
			rpc = fetch
		end
	end
	check.truthy(rpc, "then sent")
	check.eq(#got, 0, "and not answered before the helper answers")
end

-- A call that waited for ensure keeps the deadline it was asked with
do
	local h, client, t = harness()
	local got: { any } = {}
	local function keep(data: any, err: string?)
		table.insert(got, { data = data, err = err })
	end
	client.start()
	client.rpc("command", { box = "fa-0000aaaa", cmd = "GPIO WRITE 4 1" }, keep, 30000)
	client.rpc("camera", { box = "fa-0000aaaa" }, keep, 180000)
	h.now += 31000
	t.finish({ data = stub.health() })

	local sent: { Fetch } = {}
	for _, fetch in h.fetches do
		if stub.has(fetch.url, "/rpc") then
			table.insert(sent, fetch)
		end
	end
	check.same(got, { { err = "The helper gave no answer in time; nothing was sent." } }, "a call whose time ran out while it waited fails")
	check.eq(#sent, 1, "and is not sent late")
	check.eq(stub.decode(sent[1].opts.body).op, "camera", "the call with time left goes out")
	check.eq(sent[1].opts.timeout_ms, 149000, "with what is left of its limit, not a fresh one")
end

-- The same through a restart
do
	local h, client, t = harness()
	t.up(7)
	local got: { any } = {}
	client.restart(function() end)
	client.rpc("status", { box = "fa-0000aaaa" }, function(data, err)
		table.insert(got, { data = data, err = err })
	end, 60000)
	h.now += 20000
	t.finish({ status = 0 })
	h.now += 15000
	t.finish({ data = stub.health() })
	local sent: Fetch? = nil
	for _, fetch in h.fetches do
		if stub.has(fetch.url, "/rpc") then
			sent = fetch
		end
	end
	check.eq((sent :: Fetch).opts.timeout_ms, 25000, "a call held through stop and ensure has that much less time")
	check.eq(#got, 0, "and waits for its answer")
end

-- Restart: stop, then ensure; the caller hears when it is healthy
do
	local h, client, t = harness()
	t.up(7)
	local outcome: { any } = {}
	client.restart(function(err)
		table.insert(outcome, err or "ok")
	end)
	check.eq(h.procs[#h.procs].argv[3], "stop", "stop first")
	t.finish({ status = 0 })
	check.eq(h.procs[#h.procs].argv[3], "ensure", "then ensure")
	check.eq(#outcome, 0, "not done before the helper is healthy")
	t.finish({ data = stub.health() })
	check.same(outcome, { "ok" }, "done")
	check.eq(h.fetches[#h.fetches].url, "http://127.0.0.1:7431/state", "the state is read afresh")
end

-- BOXES_HELPER names another program to run in the helper's place: the tests' fake daemon
do
	local function cli_with(helper: string?): string
		local ran: { string } = {}
		local client = Client.new({
			run = function(argv, _opts, _cb)
				ran = argv
			end,
			fetch = function() end,
			timer = function() end,
			exists = function()
				return false
			end,
			read = function()
				return nil
			end,
			getenv = function(name)
				return if name == "BOXES_HELPER" then helper else nil
			end,
			encode = stub.encode,
			decode = stub.decode,
			now = function()
				return 0
			end,
			dir = stub.DIR,
			data = stub.DATA,
			windows = true,
			on_state = function() end,
			on_change = function() end,
		})
		client.start()
		check.eq(ran[3], "ensure", "the program is run with ensure")
		return ran[2]
	end
	check.eq(cli_with(nil), stub.DIR .. "\\helper\\cli.ts", "the helper's own command line by default")
	check.eq(cli_with(""), stub.DIR .. "\\helper\\cli.ts", "an empty name is none")
	check.eq(cli_with("tests/fake_boxd.ts"), stub.DIR .. "\\tests/fake_boxd.ts", "a relative path is in the plugin's folder")
	check.eq(cli_with("D:\\fakes\\boxd.ts"), "D:\\fakes\\boxd.ts", "an absolute path is taken as it is")
end
