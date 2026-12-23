--!strict
-- The only code that talks to the helper (`boxd`, see helper/): it finds bun, runs
-- `bun helper/cli.ts ensure`, reads the daemon's port from the health JSON that prints, follows
-- `/state` by long poll and sends `/rpc` calls.
--
-- When the helper stops answering, `ensure` runs again after a pause that starts at 1 s and doubles to
-- 60 s; a state that arrives resets it. `problem` is then one line that says what is wrong.
--
-- An `/rpc` call is never sent twice: a call that fails is reported to its caller, who decides.
--
-- No `tern` here: what it needs comes in as `Deps`, so lune runs it against fakes.

local Client = {}

export type RunResult = { status: number, stdout: string, stderr: string, timed_out: boolean }
export type FetchResult = { status: number, body: string, error: string?, timed_out: boolean }
export type FetchOptions = { method: string?, headers: { [string]: string }?, body: string?, timeout_ms: number? }

export type Deps = {
	-- Starts a program; raises when it cannot be started (not found).
	run: (argv: { string }, opts: { cwd: string?, timeout_ms: number? }, cb: (RunResult) -> ()) -> (),
	fetch: (url: string, opts: FetchOptions, cb: (FetchResult) -> ()) -> (),
	timer: (ms: number, fn: () -> ()) -> (),
	exists: (path: string) -> boolean,
	-- A small file's text, nil when it cannot be read.
	read: (path: string) -> string?,
	getenv: (name: string) -> string?,
	encode: (value: any) -> string,
	decode: (text: string) -> any,
	-- Milliseconds on a clock that only moves forward.
	now: () -> number,
	-- The plugin's folder and its data folder.
	dir: string,
	data: string,
	windows: boolean,
	-- A new state arrived (its `rev` differs from the last one).
	on_state: (state: any) -> (),
	-- `problem`, `health` or `retry_at` changed.
	on_change: () -> (),
}

export type Client = {
	-- Why the helper does not answer, in one line; nil while it does.
	problem: string?,
	-- When the next `ensure` runs (on `Deps.now`'s clock), while one is waiting.
	retry_at: number?,
	-- The daemon's last `/health` answer.
	health: any?,
	start: () -> (),
	-- `cb(data, nil)` with the helper's `data`, or `cb(nil, error)` with one sentence.
	rpc: (op: string, args: { [string]: any }?, cb: (data: any, err: string?) -> (), timeout_ms: number?) -> (),
	-- Stops the daemon and starts it again; `cb(nil)` once it is healthy, else why not.
	restart: (cb: (err: string?) -> ()) -> (),
	-- Runs `ensure` now instead of waiting for the pause to end.
	retry: () -> (),
}

Client.BACKOFF_MIN_MS = 1000
Client.BACKOFF_MAX_MS = 60000
Client.ENSURE_TIMEOUT_MS = 45000
Client.RPC_TIMEOUT_MS = 30000
-- The daemon answers a long poll after at most 25 s.
Client.POLL_WAIT_MS = 25000
Client.POLL_TIMEOUT_MS = 40000

local function last_line(text: string): string?
	local last: string? = nil
	for line in string.gmatch(text, "[^\r\n]+") do
		local trimmed = string.match(line, "^%s*(.-)%s*$")
		if trimmed and trimmed ~= "" then
			last = trimmed
		end
	end
	return last
end

function Client.new(deps: Deps): Client
	local sep = if deps.windows then "\\" else "/"
	local function join(...: string): string
		return table.concat({ ... }, sep)
	end
	-- `BOXES_HELPER` names another program to run in the helper's place (a path, relative to the plugin's
	-- folder unless absolute): the fake daemon of the tests.
	local cli = join(deps.dir, "helper", "cli.ts")
	local other = deps.getenv("BOXES_HELPER")
	if other and other ~= "" then
		cli = if string.find(other, "^%a:[/\\]") or string.find(other, "^[/\\]") then other else join(deps.dir, other)
	end

	local self = {} :: Client
	-- The daemon's address once `ensure` said it is healthy.
	local base: string? = nil
	local port: number? = nil
	local rev: number? = nil
	local backoff = Client.BACKOFF_MIN_MS
	-- Everything started before a restart belongs to an older generation and is ignored when it ends.
	local gen = 0
	local ensuring = false
	local polling = false
	-- `stop` runs; `ensure` follows.
	local stopping = false
	-- Calls that arrived while `ensure` ran, and who waits for its outcome.
	local queue: { () -> () } = {}
	local waiting: { (err: string?) -> () } = {}

	local ensure: () -> ()
	local poll: () -> ()

	-- Where bun may be: config.json's `bun`, the name on PATH, bun's own install folder.
	local function bun_candidates(): { string }
		local list: { string } = {}
		local text = deps.read(join(deps.data, "config.json"))
		if text then
			local ok, config = pcall(deps.decode, text)
			if ok and type(config) == "table" and type(config.bun) == "string" and config.bun ~= "" then
				table.insert(list, config.bun)
			end
		end
		table.insert(list, "bun")
		local home = deps.getenv("USERPROFILE") or deps.getenv("HOME")
		if home then
			local installed = join(home, ".bun", "bin", if deps.windows then "bun.exe" else "bun")
			if deps.exists(installed) then
				table.insert(list, installed)
			end
		end
		return list
	end

	-- Runs `bun helper/cli.ts <args>`; false when no bun could be started.
	local function run_cli(args: { string }, timeout_ms: number, cb: (RunResult) -> ()): boolean
		for _, bun in bun_candidates() do
			local argv = { bun, cli }
			for _, arg in args do
				table.insert(argv, arg)
			end
			if pcall(deps.run, argv, { cwd = deps.dir, timeout_ms = timeout_ms }, cb) then
				return true
			end
		end
		return false
	end

	local function settle(err: string?)
		local calls, waiters = queue, waiting
		queue, waiting = {}, {}
		for _, call in calls do
			call()
		end
		for _, waiter in waiters do
			waiter(err)
		end
	end

	-- The helper does not answer: say why, and run `ensure` again after the pause.
	local function down(why: string)
		if not base and self.retry_at then
			return -- Already waiting for the next try.
		end
		base = nil
		self.problem = why
		local delay = backoff
		backoff = math.min(backoff * 2, Client.BACKOFF_MAX_MS)
		self.retry_at = deps.now() + delay
		local mine = gen
		deps.timer(delay, function()
			if mine == gen then
				ensure()
			end
		end)
		settle(why)
		deps.on_change()
	end

	local function not_boxd(): string
		return `Port {port or "?"} answers but it is not boxd: another program has the port (set "port" in {join(deps.data, "config.json")}).`
	end

	ensure = function()
		if ensuring then
			return
		end
		ensuring = true
		self.retry_at = nil
		local mine = gen
		local started = run_cli({ "ensure" }, Client.ENSURE_TIMEOUT_MS, function(result)
			if mine ~= gen then
				return
			end
			ensuring = false
			if result.timed_out then
				return down(`The helper did not start: "ensure" gave no answer in {Client.ENSURE_TIMEOUT_MS // 1000} s.`)
			elseif result.status ~= 0 then
				local line = last_line(result.stderr) or last_line(result.stdout) or `exit status {result.status}`
				return down("The helper did not start: " .. line)
			end
			local ok, health = pcall(deps.decode, result.stdout)
			if not ok then
				-- Anything printed before the answer: the answer is the last line.
				ok, health = pcall(deps.decode, last_line(result.stdout) or "")
			end
			if not ok or type(health) ~= "table" then
				return down("The helper did not start: \"ensure\" printed no health answer.")
			end
			port = if type(health.port) == "number" then health.port else nil
			if health.name ~= "boxd" or not port then
				return down(not_boxd())
			end
			base = `http://127.0.0.1:{string.format("%d", port)}`
			self.health = health
			self.problem = nil
			settle(nil)
			deps.on_change()
			poll()
		end)
		if not started then
			ensuring = false
			down(`Bun was not found: install Bun 1.2.21 or newer, or set "bun" in {join(deps.data, "config.json")}.`)
		end
	end

	poll = function()
		local at = base
		if polling or not at then
			return
		end
		polling = true
		local mine = gen
		local asked = deps.now()
		local known = rev
		local url = at .. "/state"
		if known then
			url ..= string.format("?wait=%d&timeout=%d", known, Client.POLL_WAIT_MS)
		end
		deps.fetch(url, { timeout_ms = Client.POLL_TIMEOUT_MS }, function(result)
			if mine ~= gen then
				return
			end
			polling = false
			if result.error then
				return down("The helper stopped answering: " .. result.error)
			end
			local ok, state = pcall(deps.decode, result.body)
			if result.status ~= 200 or not ok or type(state) ~= "table" or type(state.rev) ~= "number" or type(state.devices) ~= "table" then
				return down(not_boxd())
			end
			backoff = Client.BACKOFF_MIN_MS
			if state.rev ~= known then
				rev = state.rev
				deps.on_state(state)
				poll()
			elseif deps.now() - asked < 1000 then
				-- An unchanged state at once is not a long poll: do not spin.
				deps.timer(1000, function()
					if mine == gen then
						poll()
					end
				end)
			else
				poll()
			end
		end)
	end

	function self.start()
		ensure()
	end

	-- Sends a call asked at `asked` with `limit` ms to be answered in: time spent waiting for `ensure`
	-- or a restart counts, so a call never outlives the deadline its caller was given.
	local function send(op: string, args: { [string]: any }?, cb: (data: any, err: string?) -> (), limit: number, asked: number)
		local at = base
		if not at then
			if ensuring or stopping then
				table.insert(queue, function()
					send(op, args, cb, limit, asked)
				end)
			else
				cb(nil, self.problem or "The helper is not running.")
			end
			return
		end
		local left = limit - (deps.now() - asked)
		if left <= 0 then
			return cb(nil, "The helper gave no answer in time; nothing was sent.")
		end
		local body: { [string]: any } = { op = op }
		local extra: { [string]: any } = args or {}
		for k, v in extra do
			body[k] = v
		end
		local mine = gen
		deps.fetch(at .. "/rpc", {
			method = "POST",
			headers = { ["Content-Type"] = "application/json" },
			body = deps.encode(body),
			timeout_ms = left,
		}, function(result)
			if result.timed_out then
				-- A slow board is not a dead helper: the long poll notices a dead one.
				return cb(nil, `The helper gave no answer to "{op}" in {limit // 1000} s.`)
			end
			if result.error then
				local why = "The helper stopped answering: " .. result.error
				if mine == gen and base == at then
					down(why)
				end
				return cb(nil, why)
			end
			local ok, answer = pcall(deps.decode, result.body)
			if result.status ~= 200 or not ok or type(answer) ~= "table" or type(answer.ok) ~= "boolean" then
				local why = not_boxd()
				if mine == gen and base == at then
					down(why)
				end
				return cb(nil, why)
			end
			if answer.ok then
				cb(answer.data, nil)
			else
				cb(nil, if type(answer.error) == "string" and answer.error ~= "" then answer.error else `The helper refused "{op}" without saying why.`)
			end
		end)
	end

	function self.rpc(op, args, cb, timeout_ms)
		send(op, args, cb, timeout_ms or Client.RPC_TIMEOUT_MS, deps.now())
	end

	-- Forgets everything in flight and runs `ensure` from a clean slate.
	local function again()
		gen += 1
		ensuring, polling, stopping = false, false, false
		base, rev = nil, nil
		backoff = Client.BACKOFF_MIN_MS
		ensure()
	end

	function self.restart(cb)
		table.insert(waiting, cb)
		gen += 1
		ensuring, polling, stopping = false, false, true
		base = nil
		local mine = gen
		-- Whatever `stop` says, `ensure` decides whether the helper runs.
		local started = run_cli({ "stop" }, Client.ENSURE_TIMEOUT_MS, function()
			if mine == gen then
				again()
			end
		end)
		if not started then
			again()
		end
	end

	function self.retry()
		if self.problem and not ensuring then
			again()
		end
	end

	return self
end

return Client
