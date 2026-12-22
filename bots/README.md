# Bots

A bot is a named agent with a job that Tern wakes when there is something to do: a check command printed
news, a schedule fired, or someone wrote to it. Between wakes nothing runs and no model is called.

- **Bots: open** shows the `Bots` block: every bot, its state, its next check, when its check was last
  quiet, its last wake and why; for the selected bot its job, checks with their last output, schedules,
  lessons and recipes.
- **Bots: new bot** asks for a handle, a name and a folder, writes the definition and opens it.
- **Bots: pause everything** / **Bots: resume everything**.
- The status bar's plugin segment reads `Bots 1 working · 3 idle`; a click opens the block.
- Carly gets `plugins.bots.bots()` and `plugins.bots.wake(handle, text)`.

Keys in the block (also in a row's right-click menu): `j`/`k` move, `w` wake now with a text, `p` pause or
resume, `o` turn on or off, `c` run its checks now, `e` open its definition in Tern's editor, `f` open its
folder, `g` or Enter go to its pane.

## The model

Everything is files in the plugin's data folder (`%LOCALAPPDATA%\Tern\plugin-data\bots` on Windows,
`~/Library/Application Support/Tern/plugin-data/bots` on macOS, `~/.local/state/tern/plugin-data/bots` on
Linux):

| Path | Written by | Holds |
| --- | --- | --- |
| `bots/<handle>/bot.json` | you (and the block's pause and on/off) | The bot's definition |
| `bots/<handle>/lessons.json` | the `lesson` tool, the block's Remove | What you taught the bot |
| `bots/<handle>/skills/<name>.md`, `<name>.json` | `skill_save`, `skill_used` | Its recipes and how often each was used and worked |
| `bots/<handle>/BRIEF.md` | the host half, at each wake | What the bot's agent is told when it starts |
| `wake/<any name>.json` | other programs | A wake for a bot; deleted once taken |
| `bots.json` | the host half | The directory other tools read |
| `state.json` | the host half | Next times, last results, panes, wakes that wait |
| `taken/<id>.json` | a window, for a moment | What it did with a wake it took |

### The definition file

```json
{
	"handle": "reviewer",
	"name": "Reviewer",
	"job": "Watch the firmware repository and review what lands on main.",
	"instructions": "Answer in a few lines. Never push.",
	"cwd": "C:/work/firmware",
	"enabled": true,
	"paused": false,
	"hours": "office",
	"checks": [{ "command": "./news.ps1", "every_minutes": 15 }],
	"schedules": [{ "spec": "weekdays 09:00", "prompt": "Write the morning summary of open reviews." }]
}
```

| Key | Meaning |
| --- | --- |
| `handle` | Lowercase letters, digits and dashes; the same as the folder's name |
| `name`, `job`, `instructions` | Who the bot is; they go into its brief (`job` is required) |
| `cwd` | The folder its agent and its checks run in (`~` is your home) |
| `model` | Optional: omp's `--model` |
| `command` | Optional: the agent command instead of `omp` (`omp --auto-approve`, `claude`, …) |
| `enabled` | Off: no checks, no schedules. A message or your own wake still reaches it |
| `paused` | Nothing reaches it; wakes wait until it is resumed |
| `hours` | `always`, or `office`: its checks run on weekdays from 09:00 up to 18:00, local time |
| `checks` | Each `{command, quiet?, every_minutes}` |
| `schedules` | Each `{spec, prompt?}` |

A definition that does not validate (no JSON, a wrong type, a spec that is none, a folder that does not
exist) is listed in the block with what is wrong, and never runs. The file is read again when it changes;
nothing needs a restart.

### Checks

Every `every_minutes` the host half runs `command` in the bot's folder, through `check.py`, in the shell
you use there (Windows PowerShell on Windows, `sh` elsewhere), for at most 120 seconds:

- it prints nothing, or what it prints matches `quiet` (a Python regular expression, case ignored): nothing
  starts, and the block shows when it was last quiet;
- it prints anything else: the bot is woken with what it printed (the first and last 8,000 characters of
  each stream when it is long, and less when the answer would pass 60,000 bytes);
- it ends with a non-zero exit code or not at all: the bot is woken with the failure, once for the same
  failure in a row. A failure is never "nothing new".

A check runs only when its wake could follow: not outside the bot's hours, not while it is off or paused,
never two of one bot at once, and not while the bot's last wake still waits or its agent still works on it.
So a command that remembers what it reported does not report into nothing. The command's environment is
Tern's, without `TERN_PLUGIN_DATA`. On Windows the command runs from a temporary script; PowerShell's error
messages name it `check.ps1`, so the same error reads the same every time.

A check that prints nothing when there is no news, `news.ps1` in the bot's folder:

```powershell
git fetch --quiet
$head = git rev-parse origin/main
if ($head -ne (Get-Content .last-seen -ErrorAction Ignore)) {
	git log --oneline -5 origin/main
	Set-Content .last-seen $head
}
```

While `origin/main` stays where it was, this prints nothing and costs no model call. When it moved, the bot
gets one wake:

```text
[Periodic check] Your check command found something. Act on what it printed; say only what is new.

Its check (`./news.ps1`) printed:
3f2a1c9 Fix the parser for empty frames
```

A command that always prints a line can use `quiet` instead: `"quiet": "^no new (commits|issues)"`.

### Schedules

`spec` is one of:

- `every 15 minutes`, `every minute`, `every 2 hours`, `every hour`;
- `daily 09:00` (also `every day at 09:00`, or just `09:00`);
- `weekdays 09:00`, `weekends 10:00`, `mon,wed,fri 18:30`, `mon-fri at 07:45`;
- `workdays 09:00-18:00`: weekdays at the first time and every five hours after it;
- a five-field cron line (`0 9 * * 1-5`, `*/10 8-18 * * mon-fri`).

Times are this machine's local time. A fire wakes the bot with `prompt`, or says that the schedule fired. A
time that passed while Tern was not running fires once when it runs again. Schedules fire whatever `hours`
says; a bot that is off or paused lets them pass.

### Wake files

Any program wakes a bot by putting a file into `wake/` (write it under another name and rename it):

```json
{ "v": 1, "id": "talk-7f3a", "handle": "reviewer", "text": "Is the release branch ready?", "from": "@planner" }
```

The bot gets `[Message from @planner] Is the release branch ready?`. The file is deleted once taken; the same
`id` is taken once. A file that is no wake (no such bot, no text) is deleted too and named in the block; one
that does not read as JSON gets four seconds first, in case its writer is still at it. This is how the
`talk` plugin delivers a message to a bot.

## How a wake reaches the bot

Agents are reached through a window, so each Tern window asks the host half for work every two seconds.
Exactly one window gets each wake, and writes down what it did with it:

- the bot's pane is alive: the window that shows that pane puts the text into it. If the pane already holds
  a prompt that has not started, the wake waits and is tried again;
- otherwise a window starts the bot's agent in the bot's folder, as its own tab in a session named `Bots`,
  and returns to the session and pane you were in.

Bots live on the machine their files are on: a window that shows a remote host still asks this machine's
host half and starts agents in this machine's `Bots` session.

At most two bots work at once on their own initiative (checks and schedules); the others' wakes wait their
turn, oldest first. A message and your own wake never wait for that, and reach a bot that is off. Wakes
that arrive while a bot works reach it as one message when its turn ends.

### How a bot keeps its conversation

An omp bot's agent reports its session file; the host half keeps the path in `state.json`. When the bot's
pane is gone at its next wake, its agent starts as `omp --resume <session file> --append-system-prompt
<BRIEF.md>`: the same conversation, with a fresh brief. When the session file no longer exists, it starts
without `--resume`: a new conversation from the brief alone. The brief says who the bot is, its job and
instructions, its newest 25 lessons, its 15 most used recipes and how it works.

A bot with another `command` than omp gets the brief at the head of its first prompt, and a new
conversation each time its pane is gone. A bot whose `cwd` is your home folder starts omp with
`--allow-home`.

## The tools

`bots_mcp.py` serves three tools over MCP (server `bots`, registered from `agents.json`):

| Tool | Does |
| --- | --- |
| `lesson` | `op add {text}` remembers what you taught the bot, `op list`, `op remove {id}` |
| `skill_save` | Saves how a job was done as a recipe `{name, description, steps}` |
| `skill_used` | Counts one use of a recipe and whether it worked `{name, worked}` |

The calling bot is the one whose pane runs the call (`TERN_PANE`). An agent that is no bot must name the
bot with `bot`, and is refused when it names none.

## Limits

- **A wake needs an open Tern window.** With none open, checks and schedules still run in the session
  daemon, and their wakes wait in `state.json`: one per check and one per schedule (a newer result replaces
  the one that waits), and the newest 20 messages per bot. The block and the status segment say
  `waiting for a window`. The first window that opens delivers them.
- A window that took a wake and never answered (it closed, or was reloaded at that moment) loses it after
  30 seconds, and the wake goes out again. A wake is not delivered twice: the window records the delivery in
  the same step that makes it.
- When a bot's agent cannot be started, or exits right after it started (before any window saw it work),
  its wakes are held and the bot shows `needs you` with the reason; waking it, resuming it or changing its
  definition lets them go again.
- A bot's pane belongs to the window that shows it. While that window is closed and the pane lives on, the
  bot's wakes wait; after two minutes it shows `needs you`: "Its pane is in a Tern window that is not open."
  Open that window, or close the pane (the next wake then starts the agent anew).
- Starting an agent shows the `Bots` session for a moment before Tern returns to where you were.
- Approval belongs to the agent: a bot whose agent asks before it acts shows `needs you` until you answer in
  its pane. Give it `"command": "omp --auto-approve"` to let it act alone.
- A `workdays` spec from Vidar ended in a time zone name; it is accepted and ignored: times are local.
- `python` must be on Tern's `PATH` (`python3` outside Windows), or set `TERN_BOTS_PYTHON`.
- Tern's plugin API cannot rename files, so `state.json` and `bots.json` are written in place: a program
  that reads one and finds no valid JSON should read it again.

## Development

```sh
luau-lsp analyze --platform=standard --definitions=@tern=tern.d.luau bots/host.luau bots/window.luau bots/lib/*.luau
lune run bots/tests/run.luau
python -B -m unittest discover -s bots/tests
```

`lib/cron.luau` (the timing grammar), `lib/crew.luau` (the rules: which check is due, which wake goes out),
`lib/def.luau` (the definition) and `lib/text.luau` (every word a bot reads) use no Tern API. The rules,
the grammar and the wording are ported from Vidar (Apache-2.0).
