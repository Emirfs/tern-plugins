# tern-plugins

Plugins for [Tern](https://docs.stencil.so/tern/), Stencil's terminal, and for the agents that run in it. Each
plugin is its own folder: install only the ones you want.

| Plugin | In one line |
| --- | --- |
| [boxes](#boxes) | ESP boards over MQTT: who is online, faults and events, commands and firmware, and the same boards as tools for agents |
| [bots](#bots) | Named agents that Tern wakes when a check command prints news, a schedule fires or someone writes to them |
| [talk](#talk) | Agents in Tern panes write to each other, with a loop guard and a pane of their threads |
| [todo-jira](#todo-jira) | Your assigned Jira cards on Tern's TODO board, Jira tools for agents, every write logged with an undo |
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
| `bots` | `lesson`, `skill_save`, `skill_used` | Python 3.10+ |
| `talk` | `agent_list`, `agent_send`, `agent_read` | Python 3.10+ |
| `jira` | `jira_issue`, `jira_comment`, `jira_transition`, `jira_assign`, `jira_edit` | Python 3.10+ |
| `hafiza` | `memory_search`, `memory_read`, `memory_write` | Python 3.10+, the vault |

A tool call that arrives runs: whether an agent may change something is decided by the agent's own approval
settings.

The versions the plugins were last checked against are in `scripts/tested.json`.

---

## boxes

**Your ESP boards in one pane**: which are online, their active faults and newest events, and what you do to
one from a desk: read its status, send a command line, put text on its display, look at its Wi-Fi, take a
photo, update its firmware. Nothing changes a board without a question that shows exactly what will be sent.

- A small Bun helper holds the one MQTT link, records every event in the box's home folder and keeps running
  when Tern closes. Keys live in the operating system's credential store.
- `bun helper/cli.ts news --cursor <name>` prints what happened since that cursor last asked and nothing when
  there is no news: a wake check for a bot. A box that repeats the same trouble is reported once, then held.
- Agents get the boards as `device_*` tools.

[Details](boxes/README.md)

## bots

**A bot is a named agent with a job**, defined in one JSON file: its folder, its checks, its schedules, its
hours. Between wakes nothing runs and no model is called.

- A check is a command. It prints nothing (or what matches its `quiet` pattern): nothing starts. It prints
  news: the bot is woken with it. It fails: the bot is woken with the failure, once.
- A schedule (`every 15 minutes`, `weekdays 09:00`, a cron line) wakes it with a prompt.
- A wake goes into the bot's pane, or starts its agent in a session named `Bots`; an omp bot resumes its last
  conversation. At most two bots work at once on their own initiative.
- Bots keep lessons you taught them and recipes of what worked, and start each conversation from them.

[Details](bots/README.md)

## talk

**Agents write to each other.** Each agent in a Tern pane gets a handle; `agent_send` delivers a message once
the receiver's turn ends, `agent_read` reads another agent's last messages, and the **Talk** pane shows every
pair's thread.

- A loop guard holds a pair after 6 messages in a minute or 12 since you last stepped in, until you resume it.
- A message to a bot that has no pane wakes the bot (with the `bots` plugin).

[Details](talk/README.md)

## todo-jira

**Your assigned Jira cards on Tern's own `~/TODO.md` board**, kept in sync, plus a **Jira pane** with every
comment of every card.

![The Jira pane with sample cards, the selected card's note and comments](todo-jira/docs/screenshot.webp)

- Edits on the board (title, due date, lane) go back to Jira only through **Changes**, one field at a time,
  with Jira's allowed transitions.
- **Hand to agent** starts a Tern agent in a folder you pick, with a brief built from the card.
- Agents read and write Jira through five tools, only on cards assigned to you. `agent_writes: "refuse"`
  turns their writes off.
- Every write, yours and the agents', is logged with how to take it back; **Undo** on a row does it, once.
- Each card keeps a note in the memory vault (`jira/<KEY>.md`); a filled **Jira draft** section is offered as
  the card's next comment.

The Jira API token is read from a file and never shown or passed on a command line. [Details](todo-jira/README.md)

## hafiza

**A shared memory vault**, a git repository of Markdown notes that several agents write to (cards, projects,
devices, daily notes).

![The Memory vault pane with sample suggestions and today's note](hafiza/docs/screenshot.webp)

- **Search** (`/`): every word must start a word of a note's path, title or text; case, accents and the
  Turkish dotted and dotless i are folded.
- **Inbox**: what agents propose (summaries, decisions, lessons, rule ideas) waits until you **Accept** (`a`,
  applied to the target note and committed) or **Reject** (`x`). The pane never writes to the vault itself.
- Agents get the vault's own `memory_search`, `memory_read` and `memory_write`.

[Details](hafiza/README.md)

## omp-usage

**Shows how much of every AI subscription you have left**, across all of your omp profiles (`default` and
`~/.omp/profiles/*`), in one pane. An account signed in to several profiles is counted once.

![omp-usage pane with two Claude accounts, Codex and Antigravity](omp-usage/docs/screenshot.webp)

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
