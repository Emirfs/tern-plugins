# Upkeep

Tern, omp, bun and Python all move, and a plugin that loaded yesterday can fail today. Four scripts keep that
cheap. Run them from the repository root; they need [lune](https://github.com/lune-org/lune) (pinned in
`rokit.toml`, with luau-lsp).

| When | Run | What it tells you |
| --- | --- | --- |
| Tern, omp, bun or Python was updated | `lune run scripts/upkeep.luau` | What changed since the plugins were last checked, and what that broke |
| You changed a plugin | `lune run scripts/check.luau <plugin>` | Types and tests of that plugin, plus what is shared |
| Before a commit | `lune run scripts/check.luau` | Everything |
| You changed what a pane shows, or how a plugin starts | `lune run scripts/scenes.luau <plugin>` | The plugin loaded in a headless Tern, its pane opened and read |
| The repository moved, a plugin with tools was added or removed | `lune run scripts/agents.luau` | Writes the agents' MCP configuration again |

## After an update: `scripts/upkeep.luau`

It prints six parts and exits 1 when one of them needs a look.

1. **Versions**: Tern, omp, bun and Python now, against `scripts/tested.json`.
2. **Tern API the plugins use**: every part of Tern's plugin API a plugin calls is recorded in
   `scripts/tern-api.txt` as it read in the tested version. An entry that is gone or reads differently now is
   listed with how it was, how it is, and which plugins use it. This catches a change the type check lets
   through (a new optional argument, a different default written in the signature).
3. **Plugins in Tern**: what `tern plugin list` says of each plugin: ready, failed with its error, turned off,
   not installed.
4. **Check**: `scripts/check.luau`, below.
5. **Plugins in a headless Tern**: `scripts/scenes.luau`, below.
6. **Agents' MCP configuration**: whether omp and Claude Code still name this repository's servers.

Fix what it lists, run it again, and when the report is clean record the new state:

```sh
lune run scripts/upkeep.luau --accept
```

That rewrites `scripts/tested.json` and `scripts/tern-api.txt`; commit both with the fixes. `--accept` records
nothing while the check or the headless run fails.

## The check: `scripts/check.luau`

- writes `tern.d.luau` with `tern plugin types .` (git-ignored; Tern declares `PaneEvent` twice in it and
  luau-lsp refuses the file, so the second one is renamed);
- type-checks every plugin's Luau against it with luau-lsp, and `boxes/helper` with the TypeScript compiler
  (`bun install` once at the root; no plugin needs `node_modules` to run);
- compares every copy of a file in `shared/` with the original;
- checks every `agents.json`;
- runs every test suite: `tests/run.luau` (lune), `tests/test_*.py` (unittest), `*.test.ts` (bun).

A tool that is missing is reported as skipped, not as a failure.

## In Tern itself: `scripts/scenes.luau`

The check never starts Tern. This one does: for each plugin it starts a headless Tern (no window, no daemon,
none of your installed plugins or their data), loads the plugin and plays the scenarios in its `tests/*.txt`:
run the command that opens the pane, wait for text the pane draws. It fails when an entry raises while
loading, a block type is missing, a helper does not start or the pane stays empty.

- A scenario is steps only, as `tern plugin test` takes them (`tern docs scripts/index` lists the commands).
- `plugins expect "<text>"` finds what a pane draws as text: a heading, a column's head, a hint line. It does
  not find a table's `empty` line.
- A key's or a click's effect is not on screen the moment the step was sent, and `wait` only moves the run's
  own clock: follow each step with what it changes (`plugins expect` for text in the pane, `expect-node` for
  an element), or the next step and the next `shot` may come too early.
- `tests/smoke.json` (optional) gives the run an environment and a command to run afterwards. `boxes` uses
  both: its helper gets a port of its own, and is stopped once the scenario ended. `todo-jira` uses it to run
  its backend over a made-up Jira, `hafiza` to open a sample vault. `{repo}` in a value is this repository's
  folder.
- Where two plugins meet, a scenario runs them together: `boxes/tests/withbots.txt` picks a bot for a box,
  writes to it and opens it in the Bots pane. `plugins load` replaces what was loaded before, so name the
  other plugin under `"with"` in `tests/smoke.json`: for the run the script copies them side by side into
  `.scenes/<plugin>/`, which the scenario loads (`plugins load .scenes/boxes`), and empties the other
  plugin's saved state as well. A headless Tern starts agents and commands for real: such a scenario runs
  Bots over its made-up crew (`TERN_BOTS_SEED`), which records and shows only.
- A headless Tern keeps a loaded plugin's data in a scratch folder of its own and does not empty it between
  runs; the script empties it before each plugin's run, so a scenario always starts from no saved state.
- A `shot <name>` step writes a picture of the window (`<temp>/tern-plugins-scenes/<plugin>/shots/`): look at
  it after a change to a pane. The READMEs' pictures (`<plugin>/docs/`) are such shots over the plugins' sample
  data, some cut to what matters; only `omp-usage`, which has no scenario, was shot by hand over made-up
  accounts. The repository is public: look for a real name, path or account before a picture goes in.
- A headless Tern draws on the CPU; a plugin takes a minute or two.

## Rules that keep it cheap

- **A plugin is one folder and nothing outside it.** `tern plugin install` copies only that folder. A plugin
  never reads another plugin's package at run time; two plugins meet through documented files in a data
  folder (`talk` and `boxes` write to a bot through `bots`' data folder, and `boxes` reads its bot's
  conversation there: "For other plugins and programs" in `bots/README.md`) or a command line (`bots` runs
  `boxes`' `news` as a check). Where two plugins meet, a test under `scripts/tests/` runs the two sides
  against each other (`test_box_bot.luau`).
- **One owner for one thing.** Every agent is a bot of `bots`: another plugin that needs an agent for
  something of its own (a box) shows that bot and writes to it, and keeps no chat, memory or agent start of
  its own.
- **No dependencies at run time.** Luau on Tern's API, Python's standard library, Bun's built-ins.
- **Shared code is copied, and the check keeps the copies identical.** `shared/mcp_stdio.py` is the original;
  change it there, copy it over `<plugin>/mcp_stdio.py`, run the check.
- **Logic lives in `lib/` without Tern**, so lune tests it; `host.luau` and `window.luau` only connect it to
  Tern. A fix starts with a failing test in `tests/`.
- **Every file another process reads is documented in the plugin's README** (path and shape) and written
  through a temporary file and a rename.
- **A plugin's version is in its `plugin.toml`**; raise it with every change a user can see.

## Where things are

| What | Where |
| --- | --- |
| A plugin's data | `<state>/plugin-data/<id>/` (Windows `%LOCALAPPDATA%\Tern`, macOS `~/Library/Application Support/Tern`, Linux `~/.local/state/tern`) |
| A plugin's settings | `config.json` in its data folder; each README lists the keys |
| Tern's log (a plugin's warnings and errors, field `plugin`) | `<state>/Logs/tern.log` |
| Which plugins load | `plugins_disabled` in `<config>/settings.json`, or Preferences › Plugins |
| omp's MCP servers | `~/.omp/agent/mcp.json`, and each profile's |

What to back up is in each plugin's README under "Where data lives". The memory vault is its own git
repository.

## Adding a plugin

1. A folder with `plugin.toml` (schema 1), its entries, `lib/`, `tests/run.luau`, `README.md`.
2. Tools for agents: a server on a copy of `shared/mcp_stdio.py` and an `agents.json` naming it.
3. `lune run scripts/check.luau <plugin>`, then `tern plugin link <plugin>`.
4. `lune run scripts/agents.luau` when it has tools, and a section in the root README.
5. `lune run scripts/upkeep.luau --accept` records the API it uses.

## Removing a plugin

`tern plugin unlink <id>`, delete the folder, `lune run scripts/agents.luau` (drops its servers), delete its
data folder, take its section out of the root README, `lune run scripts/upkeep.luau --accept`.
