--!strict
-- A wake's way to its agent: window.luau and host.luau over the same stand-in machine. The world records
-- every prompt that reached an agent, so "delivered once" is counted where it matters.
local serde = require("@lune/serde")

local check = require("./check")
local stub = require("./stub")

local ROOT = "bots"

local function put_bot(world: stub.World, handle: string)
	world.dirs["/work"] = true
	world.files[`/data/bots/{handle}/bot.json`] = serde.encode("json", {
		handle = handle,
		name = string.upper(string.sub(handle, 1, 1)) .. string.sub(handle, 2),
		job = `Look after the {handle} things.`,
		cwd = "/work",
	})
end

-- A machine with one bot, its host half and one window; `current.host` can be swapped for a reloaded one.
local function machine(handle: string): (stub.World, { host: stub.Host }, stub.Window)
	local world = stub.world()
	put_bot(world, handle)
	local current = { host = stub.host(ROOT, world) }
	local window = stub.window(ROOT, world, "a", function()
		return current.host
	end)
	return world, current, window
end

local function wake(current: { host: stub.Host }, handle: string, text: string)
	check.eq(current.host.send({ op = "wake", handle = handle, text = text }).ok, true, `@{handle} is woken`)
end

local function set_agent(world: stub.World, pane: number, state: string)
	for _, agent in world.agents do
		if agent.pane == pane then
			agent.state = state
		end
	end
end

-- The agent's turn ends: the window sees it work, then idle.
local function finish_turn(world: stub.World, window: stub.Window, pane: number)
	window.tick()
	set_agent(world, pane, "idle")
	window.tick()
end

-- No pane yet: the agent starts as its own tab in the Bots session and the owner stays where he was.
do
	local world, current, window = machine("keeper")
	put_bot(world, "second")
	wake(current, "keeper", "First job")
	window.tick()
	check.eq(#world.started, 1, "the bot's agent is started")
	local start = world.started[1]
	check.eq(start.session, "Bots", "in the session named Bots")
	check.eq(start.how, "replace_if_alone", "taking the new session's empty tab")
	check.eq(start.command, "omp --append-system-prompt /data/bots/keeper/BRIEF.md", "with the command the host half built")
	check.eq(start.prompt, "[Message from the owner] First job", "and the wake as its prompt")
	check.eq(start.cwd, "/work", "in the bot's folder")
	check.eq(world.tab_names[start.pane + 1000], "Keeper", "its tab carries the bot's name")
	check.eq(window.shown, 1, "the owner still sees the session he was in")
	check.eq(window.focus, 1, "and the pane he was in keeps the focus")
	check.eq(current.host.state().bots.keeper.pane, start.pane, "the host half knows the bot's pane")
	window.tick()
	window.tick()
	check.eq(#world.started, 1, "the wake is delivered once")

	-- A second bot gets its own tab in the same session.
	current.host.tick()
	wake(current, "second", "Hello")
	window.tick()
	check.eq(#world.started, 2, "the second bot starts")
	check.eq(world.started[2].session, "Bots", "in the same session")
	check.eq(world.started[2].how, "tab", "as a tab of its own")
	check.eq(#world.sessions, 2, "no second Bots session is made")
	check.eq(window.shown, 1, "and the owner is not moved")

	-- Alive: the next wake goes into the pane.
	finish_turn(world, window, start.pane)
	wake(current, "keeper", "Second job")
	window.tick()
	check.eq(#world.started, 2, "a live pane is not started again")
	check.same(world.asked, { { pane = start.pane, text = "[Message from the owner] Second job" } }, "the text goes into the bot's pane")
	window.tick()
	check.eq(#world.asked, 1, "once")
end

-- `busy`: the wake waits and is tried again; nothing is lost and nothing doubles.
do
	local world, current, window = machine("keeper")
	wake(current, "keeper", "First job")
	window.tick()
	local pane = world.started[1].pane
	finish_turn(world, window, pane)

	world.ask_status = "busy"
	wake(current, "keeper", "Second job")
	window.tick()
	window.tick()
	check.eq(#world.asked, 0, "a pane with a prompt already waiting takes nothing")
	check.eq(#world.started, 1, "and no second agent is started for it")
	world.ask_status = "accepted"
	world.now += 11
	window.tick()
	check.eq(world.asked[1].text, "[Message from the owner] Second job", "the wake goes in when the pane is free")

	-- An agent that has exited in its pane is started anew.
	set_agent(world, pane, "working")
	finish_turn(world, window, pane)
	set_agent(world, pane, "exited")
	wake(current, "keeper", "Third job")
	window.tick()
	check.eq(#world.started, 2, "an exited agent is started again")
	check.eq(world.started[2].prompt, "[Message from the owner] Third job", "with the wake")
end

-- Two windows: exactly one takes each wake.
do
	local world, current, first = machine("keeper")
	local second = stub.window(ROOT, world, "b", function()
		return current.host
	end)
	wake(current, "keeper", "Only once")
	first.tick()
	second.tick()
	first.tick()
	second.tick()
	check.eq(#world.started, 1, "one of two windows starts the agent")

	-- A pane the host has but this window does not show is another window's to deliver into.
	local pane = world.started[1].pane
	finish_turn(world, first, pane)
	second.blind[pane] = true
	wake(current, "keeper", "Again")
	second.tick()
	second.tick()
	check.eq(#world.started, 1, "a window that does not show the bot's pane starts no second agent")
	check.eq(#world.asked, 0, "and delivers nothing")
	first.tick()
	check.eq(#world.asked, 1, "the window that shows the pane delivers, without a wait")
end

-- The window shows a remote host: it still talks to this machine's host half and starts the bot here.
do
	local world = stub.world()
	put_bot(world, "keeper")
	local host = stub.host(ROOT, world)
	local polls: { any } = {}
	local window = stub.window(ROOT, world, "a", function(): any
		return {
			send = function(data: any): any
				table.insert(polls, data)
				return host.send(data)
			end,
		}
	end)
	local remote_pane = 2 ^ 44 + 5
	table.insert(world.sessions, { id = 2, name = "lab", host = 7, current = false, locked = false, tabs = 1 })
	table.insert(world.agents, { pane = remote_pane, state = "working", cwd = "/srv" })
	window.shown, window.focus = 2, remote_pane

	host.send({ op = "wake", handle = "keeper", text = "From afar" })
	window.tick()
	check.eq(window.sent_to[1], "local", "the window asks this machine's host half, whatever host it shows")
	check.eq(#polls[1].agents, 0, "a remote host's agents are not reported as bots' panes")
	check.eq(#world.started, 1, "the bot's agent is started")
	check.eq(world.started[1].host, 0, "on this machine")
	check.eq(world.started[1].session, "Bots", "in its Bots session")
	check.eq(window.shown, 2, "and the owner is back in the remote session")
	check.eq(window.focus, remote_pane, "on the pane he was in")
	window.tick()
	world.now += 31
	window.tick()
	window.tick()
	check.eq(#world.started, 1, "the wake is not handed out again every half minute")
	check.eq(host.state().bots.keeper.pane, world.started[1].pane, "the host half took the window's answer in")
	for _, target in window.sent_to do
		check.eq(target, "local", "every request goes to the local host")
	end
end

-- The window is reloaded while the host's answer is on its way: the wake is not lost and not doubled.
do
	local world, current, window = machine("keeper")
	wake(current, "keeper", "Survive the reload")
	window.deliver = false
	window.tick()
	check.eq(#world.started, 0, "the answer has not arrived")
	-- The reload: the old VM's callbacks are gone with it.
	local reloaded = stub.window(ROOT, world, "a", function()
		return current.host
	end)
	reloaded.tick()
	check.eq(#world.started, 0, "the reloaded window is not handed the wake that is still out")
	world.now += 31
	reloaded.tick()
	check.eq(#world.started, 1, "once the old window's time is over, the wake is delivered")
	reloaded.tick()
	world.now += 31
	reloaded.tick()
	check.eq(#world.started, 1, "once")
end

-- An answer that arrives too late is left alone: the host may already have handed the wake to another window.
do
	local world, current, window = machine("keeper")
	wake(current, "keeper", "Late")
	window.deliver = false
	window.tick()
	world.now += 20
	window.answer()
	check.eq(#world.started, 0, "a window that gets to a wake too late does not deliver it")
	window.deliver = true
	world.now += 11
	window.tick()
	check.eq(#world.started, 1, "it is delivered when it is handed out again")
end

-- The host half is reloaded right after a window delivered: the file the window wrote tells the new one.
do
	local world, current, window = machine("keeper")
	wake(current, "keeper", "Across the reload")
	window.deliver = false
	window.tick()
	current.host = stub.host(ROOT, world)
	window.answer()
	check.eq(#world.started, 1, "the window delivers the wake it was handed")
	window.deliver = true
	window.tick()
	world.now += 31
	window.tick()
	window.tick()
	check.eq(#world.started, 1, "the reloaded host half does not hand it out again")
	check.eq(current.host.state().bots.keeper.pane, world.started[1].pane, "and knows the pane it went to")
end

-- An agent that cannot start: the owner is told, is not moved, and the wake is held.
do
	local world, current, window = machine("keeper")
	world.start_error = "no such folder: /work"
	wake(current, "keeper", "Start me")
	window.tick()
	check.truthy(string.find(window.toasts[1], "@keeper could not be woken", 1, true), "the owner is told")
	check.truthy(string.find(window.toasts[1], "no such folder", 1, true), "with the reason")
	check.eq(window.shown, 1, "he still sees his session")
	check.eq(window.focus, 1, "and his pane")
	world.start_error = nil
	world.now += 60
	window.tick()
	check.eq(#world.started, 0, "the wake is held, not tried over and over")
	local row = current.host.send({ op = "bots" }).bots[1]
	check.eq(row.state, "needs you", "the bot needs the owner")
	check.truthy(string.find(row.problem, "no such folder", 1, true), "and says why")
	wake(current, "keeper", "Try again")
	window.tick()
	check.eq(#world.started, 1, "waking it again lets it go")
	check.truthy(string.find(world.started[1].prompt, "Start me", 1, true), "with the wake that was held")
end

-- Carly's exports.
do
	local world, current, window = machine("keeper")
	local replied: any, failed: any = nil, nil
	local call = {
		wait = function(): string
			return "waiting"
		end,
		reply = function(_self: any, value: any): boolean
			replied = value
			return true
		end,
		fail = function(_self: any, message: string): boolean
			failed = message
			return true
		end,
	}
	check.eq(window.exports.wake("keeper", "Check the mail", window.cx, call), "waiting", "wake() answers when the host half has")
	check.eq(replied, "@keeper is being woken.", "wake() says the bot is being woken")
	check.eq(world.started[1].prompt, "[Message from the owner] Check the mail", "and the bot gets the text")
	window.exports.wake("nobody", "Hello", window.cx, call)
	check.eq(failed, "There is no bot @nobody.", "wake() fails for a bot that does not exist")
	window.exports.bots(window.cx, call)
	check.eq(replied[1].handle, "keeper", "bots() lists the bots")
	check.eq(replied[1].state, "working", "with their state")
	check.eq(current.host.state().bots.keeper.wake.trigger, "owner", "the last wake says the owner woke it")
end
