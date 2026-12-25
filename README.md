# tern-plugins

Plugins for [Tern](https://docs.stencil.so/tern/), Stencil's terminal, and for the agents that run in it. Each
plugin is its own folder: install only the ones you want.

![One Tern tab with three panes side by side: a box updating its firmware, a bot that asks a question, and the conversation with another bot](boxes/docs/beside.png)

*A box and two bots side by side in one tab. Every picture on this page is over made-up data.*

| Plugin | In one line |
| --- | --- |
| [boxes](#boxes) | ESP boards over MQTT: each box's status, its bot to talk to, the wire and commands, the protocols worked out on it, its home folder; and the same boards as tools for agents |
| [bots](#bots) | Teammates with a name and a job: you write to them, they ask when they need you, and what they start by themselves is a list of routines |
| [talk](#talk) | Agents in Tern panes write to each other, with a loop guard and a pane of their threads |
| [todo-jira](#todo-jira) | The Jira issues assigned to you as Jira's own board, Jira tools for agents, every write logged with an undo |
| [hafiza](#hafiza) | A shared memory vault of Markdown notes: search, the inbox of what agents propose, and the vault's tools for agents |
| [omp-usage](#omp-usage) | Remaining usage limits of every account across all omp profiles, in one pane |

## Install

```sh
tern plugin install github.com/Emirfs/tern-plugins/<plugin>
```

To work on a clone in place, link a folder instead: `tern plugin link <clone>/<plugin>`; Tern reloads a linked
plugin when its files change.

Five of the plugins give agents tools over MCP. From a clone, one command writes them into omp's and Claude
Code's configuration, and takes out what no plugin offers any more:

```sh
lune run scripts/agents.luau
```

| Server | Tools | Needs |
| --- | --- | --- |
| `boxes` | `device_list`, `device_status`, `device_command`, `device_display`, `device_wifi`, `device_firmware`, `device_camera`, `device_notes`, `protocol_card` and eight more | bun 1.2.21+ |
| `bots` | `tell`, `ask`, `routine`, `lesson`, `skill_save`, `skill_used` | Python 3.10+ |
| `talk` | `agent_list`, `agent_send`, `agent_read` | Python 3.10+ |
| `jira` | `jira_issue`, `jira_comment`, `jira_transition`, `jira_assign`, `jira_edit` | Python 3.10+ |
| `hafiza` | `memory_search`, `memory_read`, `memory_write` | Python 3.10+, the vault |

A tool call that arrives runs: whether an agent may change something is decided by the agent's own approval
settings.

The versions the plugins were last checked against are in `scripts/tested.json`.

---

## boxes

**Your ESP boards in one pane**: the boxes on the left, the selected one on the right, with a view for each
thing you do with it.

![The Boxes pane over made-up boxes: the Status view of a box that is updating its firmware](boxes/docs/screenshot.png)

- **Status**: the board drawn, its signal, uptime, firmware and last word, each active fault with where to
  look, a firmware update with its progress, and the newest events with repeats folded into one line.
- **Chat**: the box's bot, a bot of the [bots](#bots) plugin: the one you picked for the box, else the one
  that works in the box's home folder. It is the same conversation the Bots pane shows; you write to it and
  answer its questions here, and a box without a bot gets one with one key. Boxes starts no agent itself.
- **Open beside** (`v`) puts the box alone in a pane of its own, next to other boxes and bots.
- **Control**: the live wire (MQTT events and replies, the serial port's lines), a command line, and the
  frequent actions. Nothing changes a board without a question that shows exactly what will be sent.
- **Protocols**, **Work**, **Files**: the protocol cards worked out on the box, what its bot did with the
  box's notebook beside it, and its home folder.
- A small Bun helper holds the one MQTT link, records every event in the box's home folder and keeps running
  when Tern closes. Keys live in the operating system's credential store.
- `bun helper/cli.ts news --cursor <name>` prints what happened since that cursor last asked and nothing when
  there is no news: a wake check for a bot. A box that repeats the same trouble is reported once, then held.
- Agents get the boards as `device_*` tools.

| Control: the live wire and a command line | Protocols: what was worked out on the box |
| --- | --- |
| ![The Control view: events and serial lines as they arrive, with a command line under them](boxes/docs/control.png) | ![The Protocols view: two protocol cards, the selected one shown as its report](boxes/docs/protocols.png) |

[Details](boxes/README.md)

## bots

**A bot is a teammate with a name and a job**, in the manner of Grok Bot, Claude Duet and OpenAI's dots: an
agent that Tern wakes when there is something to do. Between wakes nothing runs and no model is called.

![The Bots pane over made-up bots: what needs you, the bots, and the conversation with one of them](bots/docs/screenshot.png)

- **You write to it** in one kept conversation in the pane; it answers there, and its questions wait under
  **Needs you** with their choices until you answer. What other bots wrote to it stands there under their names.
- **Open beside** (`v`) puts a bot alone in a pane of its own: two or three of them, or boxes, share a tab evenly.
- **Routines** are what it starts by itself, each a sentence: "Weekdays at 09:00: write the morning brief",
  "When `gh pr checks 128` reports something (looked at every 15 minutes): fix the build". A check that prints
  nothing starts nothing; it can also only tell you what it found. You make one in a form, or by asking the bot.
- **Memory** and **Skills**: the lessons you taught it and the recipes of what worked, with how often each did.
- **Activity**: every wake, why, how long, and what it said at the end.
- A new bot is a form (a personal assistant with a morning brief, a watcher, or a blank one); nobody has to
  edit its `bot.json`, though it stays one readable file.
- A wake goes into the bot's pane, or starts its agent in a session named `Bots`; an omp bot resumes its last
  conversation. At most two bots work at once on their own initiative.
- Every agent is a bot. Another plugin that needs one shows that bot and writes to it through documented
  files in the bots' data folder: a box's chat in [boxes](#boxes) is its bot, and [talk](#talk) delivers
  agents' messages the same way.

| Routines: what it starts by itself | Activity: what it did, and why |
| --- | --- |
| ![The Routines view: four routines as sentences, with when each comes next and how it last ended](bots/docs/routines.png) | ![The Activity view: wakes, turns, questions, lessons and recipes, newest first](bots/docs/activity.png) |

[Details](bots/README.md)

## talk

**Agents write to each other.** Each agent in a Tern pane gets a handle; `agent_send` delivers a message once
the receiver's turn ends, `agent_read` reads another agent's last messages, and the **Talk** pane shows every
pair's thread.

![The Talk pane over made-up threads: three pairs, and the messages of one that the loop guard holds](talk/docs/screenshot.png)

- A loop guard holds a pair after 6 messages in a minute or 12 since you last stepped in, until you resume it.
- A message to a bot that has no pane wakes the bot (with the `bots` plugin).

[Details](talk/README.md)

## todo-jira

**The Jira issues assigned to you, laid out as Jira's own board**: the project's columns, the running sprint's
issues as cards, the backlog folded under them, and nothing that is not yours.

![The Jira pane over sample issues: a sprint's cards in four columns](todo-jira/docs/screenshot.png)

- Drag a card to another column (or press `<` and `>`) and the issue moves through a transition Jira offers.
- A card opens the issue beside the board: status, details, description, and its comments with a field to add
  one.
- The same issues are kept on Tern's own `~/TODO.md` board; edits there (title, due date, lane) go back to
  Jira only through **Changes**, one field at a time.
- **Hand to agent** (`h`) starts a Tern agent on the card, in a folder of yours or in a GitHub project it clones
  first, with a brief built from the card and a line of your own.
- Agents read and write Jira through five tools, only on cards assigned to you. `agent_writes: "refuse"`
  turns their writes off.
- Every write, yours and the agents', is logged with how to take it back; **Undo** on a row does it, once.
- Each card keeps a note in the memory vault (`jira/<KEY>.md`); a filled **Jira draft** section is offered as
  the card's next comment.

| An issue beside the board | Hand to agent: where it works |
| --- | --- |
| ![An issue's sheet: status, details, description and comments](todo-jira/docs/issue.png) | ![The picker of Hand to agent: folders on this computer, GitHub projects to clone, any other place](todo-jira/docs/hand.png) |

The Jira API token is read from a file and never shown or passed on a command line. [Details](todo-jira/README.md)

## hafiza

**A shared memory vault**, a git repository of Markdown notes that several agents write to (cards, projects,
devices, daily notes).

![The Memory pane over a sample vault: three suggestions, the selected one with Accept and Reject, and today's note](hafiza/docs/screenshot.png)

- **Inbox**: what agents propose (summaries, decisions, lessons, rule ideas) waits until you **Accept** (`a`,
  applied to the target note and committed) or **Reject** (`x`). The pane never writes to the vault itself.
- **Search** (`/`): every word must start a word of a note's path, title or text; case, accents and the
  Turkish dotted and dotless i are folded.
- Agents get the vault's own `memory_search`, `memory_read` and `memory_write`.

![Search in the Memory pane: five notes that match "ota", each with its path, title and summary](hafiza/docs/search.png)

[Details](hafiza/README.md)

## omp-usage

**Shows how much of every AI subscription you have left**, across all of your omp profiles (`default` and
`~/.omp/profiles/*`), in one pane. An account signed in to several profiles is counted once.

![omp-usage pane with two Claude accounts, Codex and Antigravity](omp-usage/docs/screenshot.png)

- Each limit window (5 hours, 7 days, …) shows the percent left, a bar and the time until it resets; a
  provider with several accounts shows the total.
- Yellow below 20% left, red when exhausted; `+N resets` marks limit resets you can still redeem.
- Open it from the command palette: **Open omp usage (all accounts)**. `r` refreshes.

[Details](omp-usage/README.md)

---

## Upkeep

Tern, omp, bun and Python all move. After an update, one command says what changed since the plugins were
last checked and what that broke: the versions, the parts of Tern's plugin API the plugins use that read
differently now, whether Tern loads each plugin, every type check and test suite, each plugin's pane opened in
a headless Tern, and the agents' MCP configuration.

```sh
lune run scripts/upkeep.luau            # the report
lune run scripts/upkeep.luau --accept   # record today's versions and API as the tested ones
lune run scripts/check.luau [plugin]    # types and tests only
lune run scripts/scenes.luau [plugin]   # the plugin loaded in a headless Tern, its pane opened and read
```

The tools are pinned in `rokit.toml` (`rokit install`), or take
[luau-lsp](https://github.com/JohnnyMorganz/luau-lsp/releases) and
[lune](https://github.com/lune-org/lune/releases) releases; `bun install` at the root brings the TypeScript
compiler for the helper's type check. [MAINTENANCE.md](MAINTENANCE.md) has the rest: what each part of the
report means, the rules that keep the plugins independent, where data lives, how to add or remove a plugin.

## License

MIT. The `boxes` helper and the rules of `bots` and `talk` are ported from Vidar (Apache-2.0, same author).
