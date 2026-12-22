--!strict
-- The window half under a stub Tern: what it reports and when, how it delivers, and what it tells the host.
local check = require("./check")
local stub = require("./window_stub")

local ROOT = "talk"
local QUIET = { deliveries = {}, notices = {}, want = false }

local function agent(pane: number, state: string?, last: string?): any
	return { pane = pane, cwd = "C:/work/app", model = "sonnet", state = state or "idle", omp_session_file = "C:/s.jsonl", last_message = last }
end

-- One tick, and the message it sent to the host half (nil when it sent none).
local function tick(h: any, ms: number?): any
	h.tick(ms)
	return h.next()
end

-- Agents are reported when they changed, and at least every 30 s
do
	local h = stub.new(ROOT)
	h.key = "2"
	-- Pane 7 runs an agent this window lists but does not show (it is in another window): no title here.
	h.unseen[7] = true
	h.agents = { agent(5, "working", "Looking."), { pane = 6, title = "Review", cwd = "C:/work/app", state = "idle", command = "claude" }, agent(7) }
	local first = tick(h)
	check.eq(first.host, nil, "it talks to the current host's half")
	check.eq(first.data.op, "sync", "a sync")
	check.eq(first.data.window, "2", "that names its window")
	check.same(
		first.data.agents,
		{
			{ pane = 5, title = "pane 5", cwd = "C:/work/app", model = "sonnet", state = "working", omp = true, last_message = "Looking." },
			{ pane = 6, title = "Review", cwd = "C:/work/app", state = "idle", command = "claude", omp = false },
			{ pane = 7, cwd = "C:/work/app", model = "sonnet", state = "idle", omp = true },
		},
		"with every agent: pane, title, folder, model, state, what it runs, its last message; no title for a pane it cannot see"
	)
	h.answer(first, QUIET)
	h.agents[1].last_message = "Still looking, a little further."
	check.eq(tick(h).data.agents, nil, "unchanged agents are not sent again (a growing last message is no change)")
end

do
	local h = stub.new(ROOT)
	h.agents = { agent(5) }
	h.answer(tick(h), QUIET)
	local quiet = tick(h)
	check.eq(quiet.data.agents, nil, "nothing changed: no report")
	h.answer(quiet, QUIET)
	h.agents = { agent(5, "working") }
	local changed = tick(h)
	check.eq(#changed.data.agents, 1, "a changed state is reported")
	h.answer(changed, QUIET)
	local later = tick(h, 31000)
	check.eq(#later.data.agents, 1, "and after 30 s they are reported whatever happened")
	h.answer(later, QUIET)
	-- The host half was reloaded and knows nothing of this window.
	local unaware = tick(h)
	check.eq(unaware.data.agents, nil, "nothing changed for the window")
	h.answer(unaware, { deliveries = {}, notices = {}, want = true })
	local again = h.next()
	check.truthy(again and #again.data.agents == 1, "a host that asks gets the agents at once")
	h.answer(again, QUIET)
	local failed = tick(h)
	h.answer(failed, nil, "no plugin talk on that host")
	check.eq(#tick(h).data.agents, 1, "after a failed call everything is sent again")
end

-- A delivery is asked of Tern once and reported until the host has heard it
do
	local h = stub.new(ROOT)
	h.agents = { agent(5), agent(6) }
	h.transcripts[5] = { { role = "user", text = "[talk] Message from @b; …" }, { role = "assistant", text = "Done." } }
	h.transcripts[6] = { { role = "user", text = "[talk] Message from the owner, …" }, { role = "assistant", text = "Ok." } }
	local first = tick(h)
	h.answer(first, { deliveries = { { id = 41, attempt = 3, pane = 5, text = "[talk] Message from @b; …\n@b (omp) says: Hi", check = true, from_pane = 6 } }, notices = {}, want = false })
	check.same(h.asked, { { pane = 5, text = "[talk] Message from @b; …\n@b (omp) says: Hi" } }, "the text goes to the receiver's pane as it came")
	local report = h.next()
	check.truthy(report, "the outcome is reported at once, not at the next tick")
	local outcome = { id = 41, attempt = 3, status = "accepted", seen = { { pane = 5, at = 0, hash = "" }, { pane = 6, at = 0, hash = "" } } }
	check.same(report.data.results, { outcome }, "accepted, for the attempt it was handed, and nobody but Talk wrote to either agent")
	-- The report is lost (the host half reloads): it is sent again, the agent is not asked again.
	h.answer(report, nil, "timed out")
	local resent = tick(h)
	check.same(resent.data.results, { outcome }, "an unconfirmed outcome is sent again")
	check.eq(#h.asked, 1, "without asking the agent twice")
	h.answer(resent, QUIET)
	check.eq(tick(h).data.results, nil, "once the host heard it, it is not sent again")
end

-- busy, exited and a pane Tern refuses are reported as they are; what the owner typed last is told by place and text
do
	local h = stub.new(ROOT)
	h.agents = { agent(5), agent(6), agent(7), agent(8), agent(9) }
	h.status = { [5] = "busy", [6] = "exited", [7] = "error", [8] = "queued" }
	h.transcripts[8] = { { role = "user", text = "[talk] Message from @a; …" }, { role = "assistant", text = "Ok." } }
	h.transcripts[5] = {
		{ role = "user", text = "Start on the build" },
		{ role = "user", text = "Please check the build yourself" },
		{ role = "assistant", text = "On it." },
		{ role = "user", text = "[talk] Message from @b; …" },
		{ role = "assistant", text = "Answered." },
	}
	-- A transcript longer than what is read: where a message is in it cannot be said.
	h.transcripts[9] = {}
	for i = 1, 200 do
		h.transcripts[9][i] = { role = if i == 150 then "user" else "assistant", text = if i == 150 then "Keep going" else "…" }
	end
	h.answer(tick(h), {
		deliveries = {
			{ id = 1, attempt = 1, pane = 5, text = "[talk] one", check = false },
			{ id = 2, attempt = 1, pane = 6, text = "[talk] two", check = true },
			{ id = 3, attempt = 2, pane = 7, text = "[talk] three", check = true },
			{ id = 4, attempt = 1, pane = 8, text = "[talk] four", check = true, from_pane = 5 },
			{ id = 5, attempt = 1, pane = 9, text = "[talk] five", check = true },
		},
		notices = {},
		want = false,
	})
	local results: { [number]: any } = {}
	for _, result in h.next().data.results do
		results[result.id] = result
	end
	check.same(results[1], { id = 1, attempt = 1, status = "busy" }, "busy is reported; the owner's own message needs no look at the transcripts")
	check.same(results[2], { id = 2, attempt = 1, status = "exited" }, "exited is reported; an agent without a transcript says nothing of the owner")
	check.eq(results[3].status, "error", "a refusal by Tern is an error")
	check.eq(results[3].attempt, 2, "for the attempt that was handed out")
	check.truthy(string.find(results[3].error, "runs no agent", 1, true), "with Tern's reason")
	check.same(
		results[4],
		{ id = 4, attempt = 1, status = "queued", seen = { { pane = 8, at = 0, hash = "" }, { pane = 5, at = 2, hash = "hash of Please check the build yourself" } } },
		"the newest message the owner typed, past Talk's own: its place and its text's hash, for both agents"
	)
	check.same(results[5].seen, { { pane = 9, at = 0, hash = "hash of Keep going" } }, "in a transcript read in part, only the text says which message it is")
end

-- A held pair raises one notification; with Tern in front it is a toast
do
	local h = stub.new(ROOT)
	local notice = { id = "held:pane:1|pane:2", title = "@a and @b were held", body = "More than 6 messages in a minute." }
	h.answer(tick(h), { deliveries = {}, notices = { notice }, want = false })
	check.eq(#h.notified, 1, "a notification is posted")
	check.eq(h.notified[1].id, "held:pane:1|pane:2", "under the pair's id, so a later one replaces it")
	h.in_front = true
	h.answer(tick(h), { deliveries = {}, notices = { notice }, want = false })
	check.eq(#h.notified, 1, "nothing posts while Tern is in front")
	check.eq(h.toasts[1].text, "@a and @b were held", "a toast says it instead")
	h.answer(tick(h), { deliveries = {}, notices = { { id = "held:pane:1|pane:2", clear = true } }, want = false })
	check.same(h.removed, { "held:pane:1|pane:2" }, "resuming takes the notification back")
end

-- Commands and Carly's exports
do
	local h = stub.new(ROOT)
	h.commands.open.run(h.cx)
	check.same(h.blocks, { "talk.threads" }, "Talk: open opens the pane")

	h.commands["resume-all"].run(h.cx)
	local resume = h.next()
	check.eq(resume.data.op, "resume_all", "resume everything asks the host half")
	h.answer(resume, { count = 2 })
	check.eq(h.toasts[1].text, "Talk let 2 conversations go on", "and says how many went on")

	local listing = h.call("agents")
	h.answer(h.next(), { agents = { { handle = "docs" } }, bots = {} })
	check.same(listing.replied, { agents = { { handle = "docs" } }, bots = {} }, "agents() answers the directory")

	local sent = h.call("send", "docs", "Wrap it up.")
	local message = h.next()
	check.same(message.data, { op = "owner_send", to = "docs", text = "Wrap it up." }, "send(to, text) writes as the owner")
	h.answer(message, { ok = true, text = "Queued for @docs." })
	check.eq(sent.replied, "Queued for @docs.", "and answers what became of it")

	local refused = h.call("send", "nobody", "Hello")
	h.answer(h.next(), { ok = false, text = 'No agent called "nobody". Agents: docs (Docs).' })
	check.eq(refused.failed, 'No agent called "nobody". Agents: docs (Docs).', "a refusal fails the call with the reason")
end
