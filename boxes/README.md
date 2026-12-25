# boxes

Your ESP boards ("boxes") in one Tern pane: the boxes on the left, the selected one on the right, with a
view for each thing you do with it. **Status** says how it is doing, **Chat** talks to the box's bot,
**Control** sends it commands and shows the wire, **Protocols** has the protocol cards worked out on it,
**Work** is what its bot did, **Files** is its home folder. The boards sit anywhere on the
internet and talk through public MQTT brokers in end-to-end encrypted envelopes; nothing but this plugin and
its helper is needed on your computer.

![The Boxes pane over made-up boxes: the Status view of a box that is updating its firmware, with its board, signal, uptime, firmware and newest events](docs/screenshot.png)

Agents get the same boards as tools, and a script or a wake check can ask what happened since it last looked.

## What it needs

- Tern 1.0 or later.
- [Bun](https://bun.sh) 1.2.21 or later on the machine that runs your panes (the helper keeps the boxes' keys
  in the operating system's credential store through `Bun.secrets`). `bun` is looked up in `config.json`
  (`"bun": "<path>"`), then on `PATH`, then at `~/.bun/bin/bun` (`bun.exe` on Windows).

No other program, no `npm install`, no account.

The **Chat** view and the Activity part of **Work** show the box's bot, which the
[bots](../bots/README.md) plugin owns (`tern plugin install github.com/Emirfs/tern-plugins/bots`). Without
it the Chat view says what is missing, and everything else works.

## Install and the first box

```sh
tern plugin install github.com/Emirfs/tern-plugins/boxes
```

Then, from the command palette (`Ctrl+Shift+P`):

1. **Boxes: open** opens the pane beside the focused one. The first time it starts the helper; if it cannot,
   the pane says why in one line (bun not found, the helper's own error, another program on its port).
2. **Boxes: add a box**, one of:
   - *A box that has its id and key*: type its name, its id (as flashed into the board) and its key (64
     hexadecimal characters).
   - *A new box*: type its name; the helper makes an id and a key and shows the key **once** (Enter copies
     it). Flash both into the board.
   - Many at once: **Boxes: import devices.json** takes the path of a `devices.json` (ids, labels and keys).
   The pane's **Add box** menu (`a`) offers the same three.
3. The box shows as online as soon as its first authenticated message arrives, and as offline 150 seconds
   after its last one.

**Boxes: settings** sets the folder the boxes' home folders live in (default `~/Documents/Boxes`), the folder
of signed firmware releases (none by default: firmware is offered only once it is set) and the firmware
signing key (the path of its PEM file; the key itself goes to the credential store).

## The pane

The head names the pane, counts the boxes (`2 of 3 online · 1 fault`) and shows the brokers as badges; **Add
box** and **Refresh** sit at its end.

In a wide pane (170 columns or more) the boxes are a list on the left, with a filter over it: each row has
the board's mark, the box's name and one line in plain words (`Online · 0.8.2 · strong signal`, `Offline for
2 h`, `Updating esp 0.9.0 · upload 42%`), and the code of its fault. In a narrower pane the list folds into a
select at the end of the box's header, so half a screen still shows the whole box.

**Two or three boxes at once**: **Open beside** (`v`) opens the selected box alone in a pane of its own, on its
chat, right of the others; select the next one and press `v` again. A tab that holds only boxes and bots shares
its width evenly. Such a pane has no list and no head: the select picks another box, and its **More** menu has
**Show every box here**.

![Three panes side by side in one tab: a box on its Status view and two bots of the Bots plugin](docs/beside.png)

The selected box has a header (name, status in words, the path of its home folder, a **More** menu) and six
views as tabs:

| View | Shows | Does |
| --- | --- | --- |
| **Status** | The board drawn as its two chips with the link between them, signal, uptime, firmware and last seen as numbers, each active fault as a card with what the board said and where to look, the firmware with the newer releases, the signal over the last 6 hours, the last status read, the newest events (repeats folded into one row with a count) | Read status, update the firmware or cancel a running update, read earlier events |
| **Chat** | Your conversation with the box's bot as the Bots plugin keeps it: what you wrote, what it said, its questions with their choices, what other bots wrote to it under their own names; a message that a routine brought says so beside its time; its name, `@handle`, role, where it works when that is not the box's home, and its state in words (Working since …, Waiting on you, Idle, Paused, Off, Needs fixing with what is wrong) | Write to it, answer its open question (a choice, or by writing), stop its turn, open its pane, open it in Bots, pick another bot for the box |
| **Control** | The wire: every request, reply and event over MQTT and what the board prints on its linked serial port, newest at the end | Read status, ping, text for the display, a command line with history, Wi-Fi (list, scan, switch, add, forget), a photo (the arm box), restart through USB; pause and filter the wire |
| **Protocols** | The protocol cards in the box's home, each with how much of it is verified, and the selected card as its report | Open the report or the sheet; ask the agent for a card when there is none |
| **Work** | **Activity**: what the box's bot did, newest first (when, what, in words). **Notebook**: `NOTES.md`. **Journal**: only for a home that has journal days, the record from before the box had a bot; nothing writes it any more | Open the bot's whole record in Bots, open the notebook or a day's file, pick a day |
| **Files** | The home folder as a tree, the newest photos of its `camera` folder | Open a file in Tern, copy the path, open the folder, open a terminal there |

### The box's bot

Boxes has no agent of its own. Every agent is a **bot** of the Bots plugin: a named teammate with a job, a
kept conversation, lessons, recipes and routines. A box's bot is

1. the bot you picked for the box in the pane (**Use one of my bots** in a box without one, **Bot > Use
   another bot…** in the Chat head; **Let it go** undoes the pick), and without a pick
2. the bot whose folder is the box's home folder (compared without regard to `/` and `\`, a separator at the
   end and, on Windows, letter case).

A pick is for a bot that looks after a box from another folder; the Chat head then says "works in …, not in
this box's home". A pick whose bot is no longer listed counts as no pick, and is kept in case it comes back.

A box without a bot offers **Give it a bot**: Boxes asks the Bots plugin to make one, named after the box,
working in the box's home, with a job and instructions that say which box it looks after, to read the
notebook and the protocol cards first, which tools reach the board and to ask before changing it. What the
Bots plugin answers is shown in place, also when it says no.

Everything else about a bot (its routines, memory, skills, setup, starting and stopping it) is in the Bots
pane: **Open in Bots** goes there. Boxes only reads what Bots writes and writes what Bots takes from other
programs, in the folder `bots` beside its own data folder:

| Boxes | File | When |
| --- | --- | --- |
| reads | `bots.json` | every second while a pane shows a box |
| reads | `bots/<handle>/chat.jsonl` | while that bot's Chat view shows |
| reads | `bots/<handle>/activity.jsonl` | while that bot's Activity shows |
| writes | `wake/boxes-<id>.json`: `{"v":1,"id","handle","text","owner":true}`, with `"ask":"<question id>"` while a question of the bot's is open | when you send a message or answer |
| writes | `requests/boxes-<id>.json`: `{"v":1,"op":"create","by":"Boxes","name","role","job","instructions","cwd"}`, and reads then removes `answers/boxes-<id>.json` | when you press Give it a bot |

A message shows as "sending…" until its file is gone, which is how Bots says it took it. A file that is
still there after 10 seconds turns the bubble into "Not taken: the Bots plugin may be off or not installed";
**Take it back** removes the file and puts the text back in the composer. A bot that is paused or off keeps
the message until it is resumed; the line over the composer says so. **Stop**, **Open its pane** and **Open
in Bots** are links the Bots plugin's window half follows (`tern-bots:stop/<pane>`, `tern-bots:pane/<pane>`,
`tern-bots:bot/<handle>`).

### Keys

| Key | Does |
| --- | --- |
| `Tab` / `Shift+Tab` (or `]` / `[`) | Next / previous view |
| `↑` `↓` | Select a box |
| `/` | Filter the boxes (in Control: the wire) |
| `j` `k` | Move in the view's own list: a card, a day, a file |
| `Enter` | Open what is selected; send what is typed; say yes to a question |
| `Esc` | Back out one layer: a question or a form, a menu, a field, a filter, the last notice |
| `r` | Read everything again; try the helper again while it is not answering |
| `a` / `m` | The **Add box** menu / the box's **More** menu (rename, other names, board type, serial port, open beside, copy id, open home folder, remove) |
| `v` | Open the box alone in a pane beside this one |
| `n` / `Delete` | Rename the box / remove it (its key is deleted, its home folder is kept) |
| Status: `s` `u` `x` `e` | Read status / update firmware / cancel the update / earlier events |
| Chat: `Enter` `Shift+Enter` | Send or answer / new line |
| Chat, outside the field: `1`…`9` `x` `g` `b` `u` | Answer the open question with that choice / stop its turn / open its pane / open it in Bots / the bot's menu (without a bot: `Enter` gives it one, `u` picks one of yours) |
| Control: `c` `s` `p` `d` `w` `Space` | Command line (`↑` `↓` bring back what was sent) / read status / ping / display text / the Wi-Fi menu / pause the wire |
| Protocols: `o` | Open the card's report |
| Work: `←` `→` `o` `b` | Activity, notebook, journal / open the file / all of the activity in Bots |
| Files: `o` `t` `y` `←` `→` | Open the folder / a terminal there / copy the path / the photos |

The keys of the view on screen are also listed at the pane's foot, and every action is a button or a menu
row with its key on it.

**Nothing changes a board without a question.** A command line that does more than read (the helper knows
the firmware's command list), text for the display, a Wi-Fi change, a restart, a firmware update or its
cancelling are shown first in a strip at the pane's foot, exactly as they will be sent; `Enter` sends, `Esc`
does not. Removing a box asks the same way. A Wi-Fi password is typed as dots and never shown in the
question or the wire. Reads go out at once and their replies show in the wire. For an offline box the
buttons that need the board are off and say since when it is offline; its wire, cards, journal and files
still read. What the helper or the board refuses is shown in the helper's own words.

A new box's key is shown once, in a sheet that stays until you copy it or close it on purpose.

Forms, questions and menus are part of the pane itself, so they work wherever the pane shows: a second
window, the web client, the phone. The links into the Bots plugin and **Terminal here** are followed by a
desktop window of Tern.

## Commands

| Command | Does |
| --- | --- |
| **Boxes: open** | Focuses the open pane, or opens one beside the focused pane |
| **Boxes: add a box** | Adds a box by id and key, or generates a new id and key |
| **Boxes: import devices.json** | Adds every box of a `devices.json` |
| **Boxes: restart helper** | Stops the helper and starts it again |
| **Boxes: settings** | Homes folder, releases folder, firmware signing key |

The **Plugin segments** widget of the widget bar shows `Boxes 2/4 · 1 fault` (online of all, and the active
faults); a click opens the pane.

Carly gets `plugins.boxes.list()`, `status(box)`, `events(box, limit?)`, `command(box, line)`, `news(cursor)`
and `open(box?)`, and a line in her context naming the boxes that are offline or have faults. A `command`
that changes a board is shown to you first, as in the pane.

## The command line

For scripts and wake checks, from the plugin's folder (a box is named by its id, name or alias):

```sh
bun helper/cli.ts list                        # one line per box
bun helper/cli.ts status "Bench"              # read its status now
bun helper/cli.ts events "Bench" --limit 20   # its newest events
bun helper/cli.ts cmd "Bench" STM RF STATUS   # one command line
bun helper/cli.ts news --cursor morning       # what happened since this cursor last asked
```

`--json` prints the raw data. The exit status is 0, or 1 with one line on stderr.

`news` is made for a wake check: it prints one line per event since the named cursor last asked
(`Bench: … (14:03)`), oldest first, and **prints nothing when there is no news**. A cursor's first call
reports nothing and starts from now. A box that keeps repeating the same trouble (offline, online, one fault)
is reported once, then held for 1 hour, then 2, 4 … up to 24, and reported again with how many were held.
`--box <box>` limits it to one box.

## Tools for agents

`agents.json` registers an MCP server (`bun helper/cli.ts mcp`); from a clone of this repository,
`lune run scripts/agents.luau` writes it into omp's and Claude Code's configuration. The tools:
`device_list`, `device_status`, `device_command`, `device_display`, `device_wifi`, `device_label`,
`device_watch`, `device_arm`, `device_camera`, `device_firmware`, `device_add`, `device_notes`,
`protocol_card`, `device_sheet`, `device_serial`, `device_flash`, `device_feed`.

A tool call that arrives runs: whether an agent may change a board is decided by the agent's own approval
settings, not here.

## Where things live

| What | Where |
| --- | --- |
| The plugin's data | `%LOCALAPPDATA%\Tern\plugin-data\boxes` on Windows, `~/Library/Application Support/Tern/plugin-data/boxes` on macOS, `~/.local/state/tern/plugin-data/boxes` on Linux |
| `config.json` there | `{"port": 7431, "homes": "<folder>", "releases": "<folder>", "bun": "<path>"}`, all optional |
| `devices.json` there | The boxes: id, name, aliases, board, last seen. No keys |
| `boxd.log` there | The helper's log, kept under 1 MiB |
| `cursors.json` there | What each `news` cursor has already reported |
| Each box's key, the firmware signing key | The operating system's credential store, service `tern-boxes`. Never in a file, a log or an answer |
| Each box's history | Its home folder under the homes folder: `events/<day>.jsonl`, `NOTES.md`, `camera/` photos, `protocols/` cards (and `journal/<day>.md`, `MEMORY.md` from before the box had a bot) |
| The bot picked for a box | The plugin's key-value store in Tern (`bots`): box id to the bot's handle |

## How it works

`helper/` is a small Bun program. Its daemon, `boxd`, holds the one MQTT link, keeps the list of boxes and
answers on `127.0.0.1` only (port 7431 unless `config.json` or `BOXES_PORT` says otherwise). Whoever needs it
first starts it: the pane, the command line, an agent's tool. It keeps running when Tern closes, so events
are recorded and `news` has something to tell.

The Tern half never talks MQTT. `lib/client.luau` runs `bun helper/cli.ts ensure`, reads the port from the
health answer and follows the helper's state by long poll. `host.luau` is the pane: it keeps what each view
reads (and reads it again while the view shows), handles keys and events, and draws with the modules in
`ui/` (`page` for the frame, one module for each view) over the words and numbers of `lib/view.luau`.
`window.luau` has the commands, the status segment and Carly's tools, and asks the host half for everything.
When the helper stops answering, the pane says so and tries `ensure` again after 1 second, then 2, 4 … up
to 60.

What the views read comes from `/rpc` operations of the helper beside the ones the tools use: `home` (a
home's cards, journal days, documents, photos and file tree), `card` (a protocol card as its report),
`journal` (a day as entries), `document` (`NOTES.md`, `README.md`), `history` (the signal and
the drops of the last hours, from the recorded events), `traffic` (the wire of a box: the last 400 lines the
daemon saw, kept in memory and started from the box's recorded events), `faults` (each fault code's title and where to look), `ports`, `link` and
`serial_reset` (the serial ports of this computer, the one linked to a box, a restart through it).

The helper knows nothing about bots. `lib/bot.luau` is the whole link to the Bots plugin, without any I/O:
which bot is a box's, a directory, a conversation and a record of activity as rows, and the exact text of
the files Boxes writes. The host half does the reading and writing with `tern.fs`. Tern cannot say when a
file changed, so a bot's file is read again when the directory changed or after 2 seconds (the conversation)
or 5 (the activity) while its view shows, and taken in again only when its text differs. The window half
has one link of its own, `tern-boxes:terminal/<folder>`, behind **Terminal here**.

## Upkeep

- **After an update of the plugin** nothing is needed: the helper compares its own source with the running
  daemon's and replaces the daemon the next time anything asks for it.
- **When something is off**, `bun helper/cli.ts doctor` checks bun's version, the data folder, the credential
  store, the port, the brokers and each box's key, one line each.
- **Boxes: restart helper** (or `bun helper/cli.ts stop`; the next use starts it) restarts the daemon.

## Tests

From the repository root, with [lune](https://github.com/lune-org/lune) (`rokit install` installs the pinned
version) and bun:

```sh
lune run boxes/tests/run.luau
bun test boxes/helper
lune run scripts/scenes.luau boxes
```

The first covers `lib/` and runs both halves under a stub of Tern's runtime with a fake helper behind them:
each view over a fixture, a box going offline, a helper that stops and comes back, a changing command held
until its confirmation and sent once, an offline box refused without a call, a box's bot found by a pick or
by its folder, a message written, taken and not taken, a question answered, a bot asked for and refused.
`tests/contract/` holds the three files Boxes writes (`wake.json`, `answer.json`, `create.json`) for a
made-up box, checked byte for byte: another plugin's test can feed them to the Bots plugin. The second covers the helper against fake brokers and
boards, and its reading of a home.

The third loads the plugin in a headless Tern and plays the scenarios in `tests/*.txt`: the six views of an
online box in a narrow and in a wide pane, a box with faults whose bot asks something, an offline box
without a bot, a message nobody takes, a machine without the Bots plugin, no boxes, a helper that does not
start, and a box and two bots side by side. Each scenario leaves a shot of every view it visits under
`%TEMP%/tern-plugins-scenes/boxes/shots`. Nothing in them is real:

- `tests/smoke.json` sets `BOXES_HELPER=tests/fake_boxd.ts`: the pane runs that program in the helper's
  place. It is a fake `boxd` on port 17431 with three made-up boxes (one updating, one with faults, one
  offline), no MQTT and no credential store; their homes are real folders in the temporary directory, read by
  the helper's own code. `bun boxes/tests/fake_boxd.ts scene fleet|nobots|empty|down` picks what it shows,
  `stop` ends it (the scenes run does).
- The fake also makes up the Bots plugin's data folder, `bots` beside its homes: a bot with a conversation
  and a record for one box, a bot with an open question for another, none for the third (and no folder at
  all in the scene `nobots`). Its state names that folder (`fixtureBots`), and the pane reads and writes
  there instead of the real `bots` folder. No Bots plugin runs in a scenario: what the pane writes is taken
  by nobody and reaches no agent.

`BOXES_HELPER` is for tests only; a path in it is relative to the plugin's folder unless it is absolute. The
README's pictures are the `status` shot of `tests/views.txt` and the shot of `tests/beside.txt`.

## Limits

- One computer runs the helper. Two computers with the same boxes would both answer the boards.
- The boards must run firmware that speaks device protocol v1 (the `fieldai/<id>/up|down` topics); fault
  codes and the STM32's state need ESP firmware 0.7.0 or later.
- The pane does not open a box's own access point; agents have `device_wifi` for that.
- The firmware has no restart command: the pane restarts a box through its linked USB serial port only.
- The arm, key labelling, flashing over USB and network cameras have no place in the pane: they are tools for
  agents only (ask the box's bot in Chat).
- The chat is the conversation the Bots plugin keeps (its newest 400 entries), not the agent's transcript:
  the tool calls of a turn are in the bot's pane. A message is taken only while Tern runs with the Bots
  plugin on.
- The wire is the daemon's memory: after a restart of the daemon it holds the box's recorded events, not the
  requests and replies from before.
- Carly's tools exist in desktop windows only.
