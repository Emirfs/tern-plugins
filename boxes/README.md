# boxes

Your ESP boards ("boxes") in one Tern pane: which are online, their faults and events, and the things you do
to one from a desk: read its status, send it a command line, put text on its display, look at its Wi-Fi, take
a photo, update its firmware. The boards sit anywhere on the internet and talk through public MQTT brokers in
end-to-end encrypted envelopes; nothing but this plugin and its helper is needed on your computer.

Agents get the same boards as tools, and a script or a wake check can ask what happened since it last looked.

## What it needs

- Tern 1.0 or later.
- [Bun](https://bun.sh) 1.2.21 or later on the machine that runs your panes (the helper keeps the boxes' keys
  in the operating system's credential store through `Bun.secrets`). `bun` is looked up in `config.json`
  (`"bun": "<path>"`), then on `PATH`, then at `~/.bun/bin/bun` (`bun.exe` on Windows).

No other program, no `npm install`, no account.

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
3. The box shows as online as soon as its first authenticated message arrives, and as offline 150 seconds
   after its last one.

**Boxes: settings** sets the folder the boxes' home folders live in (default `~/Documents/Boxes`), the folder
of signed firmware releases (none by default: firmware is offered only once it is set) and the firmware
signing key (the path of its PEM file; the key itself goes to the credential store).

## The pane

- The head counts the boxes and shows each broker's state.
- The table has one row per box: online or offline, name, board, firmware, signal, when it was last heard
  (counting on), its active faults and a firmware update's stage and progress.
- Under it (beside it in a wide pane) is the selected box: firmware, Wi-Fi, address, uptime, boots and the
  last reset's reason, the STM32's state, each active fault with since when, how often and the board's detail,
  its newest events, and the last status read.

| Key | On the selected box |
| --- | --- |
| `↑` `↓` (or `k` `j`) | Select a box |
| `s` | Read its status now (`STATUS` and `STM STATUS`) |
| `c` | Send a command line |
| `d` | Show text on its display (`\|` between rows; 6 rows of 21 characters) |
| `w` / `W` | List its saved Wi-Fi networks / scan for networks |
| `u` / `U` | Switch it to a saved network / make it forget one |
| `p` | Take a photo (the arm box) and open it |
| `f` / `x` | Update its firmware (pick a release) / cancel the running update |
| `n` / `a` / `b` | Rename it / its other names / which board is behind it |
| `o` / `y` / `e` | Open its home folder / copy its id / read 50 more events |
| `Delete` | Remove it from the list (its key is deleted, its home folder is kept) |
| `r` | Try the helper again now, while it is not answering |
| `Esc` | Back out: a question first, then the last reply |

Every action is also a button on the selected box and an entry in a row's right-click menu.

**Nothing changes a board without a question.** A command line that does more than read (the helper knows
the firmware's command list), text for the display, a Wi-Fi change and a firmware update or its cancelling
are shown first, exactly as they will be sent; `Enter` sends, `Esc` does not. Removing a box asks the same
way. Reads go out at once. For an offline box the pane refuses what needs the board and says since when it is
offline. What the helper or the board refuses is shown in the pane in the helper's own words.

The line of text and the question are part of the pane itself, so they work wherever the pane shows: a
second window, the web client, the phone.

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
| Each box's history | Its home folder under the homes folder: `events/<day>.jsonl`, notes, photos, protocol cards |

## How it works

`helper/` is a small Bun program. Its daemon, `boxd`, holds the one MQTT link, keeps the list of boxes and
answers on `127.0.0.1` only (port 7431 unless `config.json` or `BOXES_PORT` says otherwise). Whoever needs it
first starts it: the pane, the command line, an agent's tool. It keeps running when Tern closes, so events
are recorded and `news` has something to tell.

The Tern half never talks MQTT. `lib/client.luau` runs `bun helper/cli.ts ensure`, reads the port from the
health answer and follows the helper's state by long poll; `lib/view.luau` turns that state into what the
pane shows; `host.luau` is the pane; `window.luau` has the commands, the status segment and Carly's tools,
and asks the host half for everything. When the helper stops answering, the pane says so and tries `ensure`
again after 1 second, then 2, 4 … up to 60.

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
```

The first covers `lib/` and runs both halves under a stub of Tern's runtime with a fake helper behind them: a
box going offline, a helper that stops and comes back, a changing command held until its confirmation and
sent once, an offline box refused without a call. The second covers the helper against fake brokers and
boards.

## Limits

- One computer runs the helper. Two computers with the same boxes would both answer the boards.
- The boards must run firmware that speaks device protocol v1 (the `fieldai/<id>/up|down` topics); fault
  codes and the STM32's state need ESP firmware 0.7.0 or later.
- The pane adds no Wi-Fi network (a password would have to be typed into a pane every window shows) and does
  not open a box's own access point; agents have `device_wifi` for both.
- The arm, key labelling, the serial port, flashing over USB and network cameras have no place in the pane:
  they are tools for agents only.
- Carly's tools exist in desktop windows only.
