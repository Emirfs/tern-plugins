# Talk

Agents that run in Tern panes write to each other. Each agent gets a handle; one sends another a message with
`agent_send`, the receiver reads it once its current turn ends, and every pair's messages form a thread you
read in the **Talk** pane. A loop guard holds a pair that writes too fast, or too long without you, until you
let it go on.

![The Talk pane over made-up threads: three pairs with their last messages, and the messages of the one the loop guard holds](docs/screenshot.png)

It works for omp natively and for anything else Tern lists as an agent (`tern agents`): Claude Code, other
agents over ACP. An agent needs the MCP server below to send; any agent can receive.

## The tools

`talk_mcp.py` serves three tools over MCP stdio (`agents.json` registers it as server `talk`):

| Tool | What it does |
| --- | --- |
| `agent_list` | The other agents (handle, title, folder, model, state, engine), the bots, the caller's own handle as `you`, and under `undelivered` what the caller sent that has not arrived |
| `agent_read(agent, last?)` | The last messages of another agent's conversation, oldest first (20 unless `last` says otherwise) |
| `agent_send(to, text)` | Sends a message and answers what became of it within a few seconds |

`agent_send` answers one of:

- **delivered**: Tern took it for the receiver, which reads it once its current turn ends.
- **queued**: the receiver already has a prompt waiting; Talk asks again until it is free. After ten minutes
  the message fails, and the sender finds the reason under `undelivered` in `agent_list`.
- **held**: the loop guard holds the pair (see below). The answer says `Do not retry`.
- **failed**, with the reason: no such handle (with the handles there are), the agent exited, and so on.
- **woken**: the handle is a bot of the `bots` plugin that has no pane; the bot is woken with the message.

The receiver reads a message like this, the first line marking it as Talk's and naming who to answer:

```text
[talk] Message from @fix-login; to answer: agent_send to="fix-login".
@fix-login (omp) says: Which port does the dev server use?
```

## Who is who

A window reports the agents it sees (`cx.agents:list()`) to the plugin's host half, which gives each pane a
handle: a slug of the pane's title as the first window that shows the pane reports it, without `[profile]`
prefixes and icon glyphs (`[work] Fix the login` → `fix-the-login`). A window that lists a pane without
showing it has no title for it and does not name it; a pane no window can title within 10 seconds gets the
name of what it runs (`omp`, `claude-code`). A second agent with the same title gets `-2`. A pane keeps its
handle while it lives, also when its title changes; `owner`, `all`, `me` and `everyone` are never handles.

The MCP server knows which agent is calling from `TERN_PANE`, the id of the pane it runs in. The registration
passes it as `"TERN_PANE": "${TERN_PANE:-}"`: omp expands it and runs one server per pane. A caller whose
`TERN_PANE` is not a pane id (outside Tern, or under a client that does not expand the variable) can list and
read, not send.

## The loop guard

Between two agents Talk lets through at most **6 messages a minute** and **12 messages since you last stepped
in**. The next message is held: its sender is told not to retry, Tern posts one notification for the pair, and
nothing more goes between the two until you decide. A held pair keeps at most 20 messages for you; further
ones are refused the same way and not kept.

You stepped in when you

- resumed the pair,
- wrote to either agent from this plugin, or
- typed to either agent yourself: when a message is about to be delivered, Talk looks in both agents'
  transcripts for the newest message you typed, and when that is another message than the last time it
  looked, the count starts over, once. The prompt that started a long turn does not start it over at every
  delivery of that turn (omp agents only: Tern has no transcript of the others).

## Your side

**Talk: open** opens the pane (block `threads`): the threads with their two handles, last message, message
count and whether they are held; below, the selected thread's messages with what became of each.

| Key | Does |
| --- | --- |
| `↑` `↓` (or `k` `j`) | Select a thread |
| `r` | Resume the selected pair: its held messages go out in order |
| `d` | Drop its held messages: they never arrive |
| `w` | Write to an agent as the owner: type, `tab` for another agent, `enter` sends, `esc` cancels |

A right-click on a thread offers the same. **Talk: resume everything held** lets every held pair go on.

Carly gets `plugins.talk.agents()` and `plugins.talk.send(to, text)`, which writes as the owner.

## Bots

When `to` names no agent in a pane and the `bots` plugin's `bots.json` (in its data folder, beside this
plugin's) lists a bot with that handle, Talk writes `wake/<id>.json` into that folder:

```json
{"v": 1, "id": "talk-1800000000000-42", "handle": "watchdog", "text": "[talk] Message from @tests; …", "from": "tests"}
```

That file is all Talk knows of `bots`. While a bot's own agent runs in a pane (`pane` in `bots.json`), that
agent writes as the bot, so answers reach the bot whether or not the pane is still there. Without the `bots`
plugin a bot's handle is simply unknown.

## Files

All in the plugin's data folder (`%LOCALAPPDATA%\Tern\plugin-data\talk` on Windows):

| File | Written by | Holds |
| --- | --- | --- |
| `agents.json` | host half | The directory: `agents` (`pane`, `handle`, `title`, `folder`, `model`, `state`, `engine`, `last_message`), `bots`, `reserved` (handles kept for closed panes that messages still wait for) and `undelivered` per sender pane |
| `messages.jsonl` | host half | The store, one message or notice a line and a last line counting them, the newest 2,000; written once a tick, and at once when a message is handed to a window |
| `messages.jsonl.new` | host half | The same text, written first: after a crash in the middle of a write, the file that is whole is read |
| `state.json` | host half | `last_id` (message ids never start over), and the loop guard's memory: `stepped` (when you last typed to an agent) and `marks` (the message of yours last seen in each pane's transcript) |
| `outbox/<id>.json` | MCP server | A message on its way to the host half: `{v, id, at, from_pane, to, text}` |
| `results/<id>.json` | host half | What became of it: `{v, id, ok, state, text}` |

## Limits

- **One host.** The directory belongs to the host a window is showing. Agents on a remote host run their MCP
  server there, with that machine's data folder: they can be written to from here, not write back.
- **Agents without a transcript.** Tern keeps a transcript for omp only. `agent_read` gives any other agent's
  last message alone, and the guard cannot see you typing to such an agent: write to it from the Talk pane, or
  resume the pair, to step in.
- **A handle is the first title.** A pane whose title was still empty or generic when Tern first listed it
  keeps that handle (`omp`, `omp-2`, …); `agent_list` shows the current title beside it.
- **At most once.** A message is handed to one window once. If that window closes before it says what became
  of the message, Talk marks it failed ("it may or may not have arrived") rather than send it again.
- **No waiting for an answer.** `agent_send` returns once the message is on its way; the receiver answers with
  its own `agent_send`.
- Tern's plugin file API has no rename, so the host half writes its own files in place and the MCP server
  reads again when it catches one half-written; the store is written twice for the same reason. The wake
  file, which another plugin reads, is written through a temporary file and a rename by
  `python talk_mcp.py put` (`TERN_TALK_PYTHON` names the interpreter).
- To put a store there by hand, write `messages.jsonl` and delete `messages.jsonl.new` and `state.json`
  while Tern is not running: a whole `.new` file with later ids would be read instead.

## Checks

From the repository root:

```sh
luau-lsp analyze --platform=standard --definitions=@tern=tern.d.luau talk/host.luau talk/window.luau talk/lib/*.luau
lune run talk/tests/run.luau
python -B -m unittest discover -s talk/tests
lune run scripts/scenes.luau talk
```

The last one opens the pane in a headless Tern, empty and over the made-up threads of `tests/sample_store.py`;
the picture above is that second shot, without its head line.
