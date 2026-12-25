# Bots

A bot is a teammate with a name and a job: an agent that Tern wakes when there is something to do (you wrote
to it, one of its routines came due, another agent sent it a message). Between wakes nothing runs and no
model is called. You talk to a bot in one kept conversation, it asks when it needs a decision, and what it
starts by itself is a list of routines you can read as sentences.

![The Bots pane: what needs you, the bots, and the conversation with one of them](docs/screenshot.png)

- **Bots: open** shows the pane.
- **Bots: new bot** opens the pane with the form for a new bot.
- **Bots: pause everything** / **Bots: resume everything**.
- The status bar's plugin segment reads `Bots 1 needs you · 1 working · 3 idle`; a click opens the pane.
- Carly gets `plugins.bots.bots()` and `plugins.bots.wake(handle, text)`.

## The pane

The head row says how many bots work and how many wait on you, and holds **Pause everything** and **New
bot**. Under it:

**The bots** are a list on the left of a wide pane and a strip above the bot in a narrow one (under 170
columns): a face with a dot in the state's colour, the name, the state in words (`Working`, `Waiting on you`,
`Idle`, `Paused`, `Off`, `Needs fixing`), and in the list its role, or without one the last thing said.

**Needs you**, under the list (under the strip in a narrow pane), appears only when something does: a question
a bot asked, an agent that waits for input in its pane, a bot whose agent could not be started, a check that is
failing. Each entry has the one action that settles it; **Answer** opens the bot's conversation, where the
question has its choices and the message box takes an answer of your own.

**The picked bot** has its name, state, what comes next, and **Stop** (while it works), **Wake now**,
**Pause** and **Open beside**; the `…` menu holds the rest (run its checks now, open its pane, its folder, its
definition, turn it off, delete it).

**Two or three bots at once**: **Open beside** (`v`, or a right-click on a bot in the list) opens the picked bot
alone in a pane of its own, right of the others; pick the next one and press `v` again. A tab that holds only
bots and boxes shares its width evenly. Such a pane has no list: a select in its head picks another bot, and its
`…` menu has **Show every bot here**.

![Three panes side by side in one tab: a box of the Boxes plugin and two bots, each alone in its pane](../boxes/docs/beside.png)

Six views:

| View | Shows |
| --- | --- |
| **Chat** | The kept conversation, oldest at the top: what you wrote, what the bot told you, its questions with their choices, what other bots wrote to it under their own names, a rule for each day. A message that a routine brought says so beside its time, with the routine on its tooltip. While it works, the steps of its agent. The message box is under the conversation; a new bot's empty conversation offers three things to ask. Writing while a question is open answers that question |
| **Routines** | What the bot starts by itself, one sentence each ("Weekdays at 09:00: Write the morning brief."), with when it comes next, when it last ran and how that ended. The picked routine shows its four parts (What, Starts, Does, Until) and its last output or failure, with **Run now**, **Pause**, **Change…** and **Remove** |
| **Memory** | The lessons you taught it, newest first; add one, remove one |
| **Skills** | Its recipes: when to use each, how often it was used and worked; Enter opens one as a document |
| **Activity** | What it did, newest first: wakes and what started them, turns and how long they took, what it told and asked, lessons and recipes it wrote, routines it changed, failures |
| **Setup** | Who it is (name, role, job, instructions), its computer (folder, agent command, model, hours, the tools its agent has), its pane and its files. A field is edited in place and written to `bot.json` |

A bot whose definition does not validate is listed as `Needs fixing`, with what is wrong where its
conversation would be, and never runs.

Keys (the row at the bottom of the pane always shows the ones that work now):

| Key | Does |
| --- | --- |
| `↑` `↓` | Pick a bot |
| `Tab` / `Shift+Tab`, `]` / `[` | Next and previous view |
| `Enter` | Chat: write (then `Enter` sends, `Shift+Enter` breaks the line, `Esc` leaves the box). Routines: change the picked one. Skills: open the recipe. Setup: edit (then `Enter` saves, `Tab` saves and goes on, `Esc` leaves it as it was) |
| `1`…`9` | Answer the picked bot's open question with that choice |
| `j` `k` | Move in the view's list |
| `w` | Wake now: the bot looks over its job and tells you what it found |
| `s` | Stop its turn |
| `p`, `Shift+P` | Pause or resume the bot; pause or resume everything |
| `o` | Turn it on or off |
| `c` | Run its checks now |
| `g`, `f`, `e` | Go to its pane, open its folder, open its definition |
| `v` | Open the bot alone in a pane beside this one |
| `n` | New bot |
| `a`, `x` | Routines and Memory: add one, remove the picked one (a routine asks first) |
| `r`, `Space` | Routines: run the picked one now, pause or resume it |

In a form `Tab` goes to the next field, the arrows change a choice, `Ctrl+Enter` makes it and `Esc`
cancels.

## The model

Everything is files in the plugin's data folder (`%LOCALAPPDATA%\Tern\plugin-data\bots` on Windows,
`~/Library/Application Support/Tern/plugin-data/bots` on macOS, `~/.local/state/tern/plugin-data/bots` on
Linux):

| Path | Written by | Holds |
| --- | --- | --- |
| `bots/<handle>/bot.json` | you, the pane, the bot's `routine` tool (through the host half) | The bot's definition |
| `bots/<handle>/bot.v1.json` | the host half, once | The definition as it was before it was upgraded to version 2 |
| `bots/<handle>/chat.jsonl` | the host half | The conversation, one JSON object per line, the newest 400 |
| `bots/<handle>/activity.jsonl` | the host half | What the bot did, one JSON object per line, the newest 300 |
| `bots/<handle>/lessons.json` | the `lesson` tool, the pane's Memory view | What you taught the bot |
| `bots/<handle>/skills/<name>.md`, `<name>.json` | `skill_save`, `skill_used` | Its recipes and how often each was used and worked |
| `bots/<handle>/BRIEF.md` | the host half, at each wake | What the bot's agent is told when it starts |
| `wake/<any name>.json` | other programs | A message for a bot, from another agent or from you; deleted once taken |
| `told/<id>.json` | the bot's tools | What a bot said, asked or wrote down; taken into its files and deleted |
| `requests/<id>.json`, `answers/<id>.json` | the `routine` tool, other programs; the host half | A change to a bot's routines, or a bot to make, and what came of it |
| `bots.json` | the host half | The directory other programs read: every bot, its folder, its state, the question it waits on |
| `state.json` | the host half | Next times, last results, panes, wakes that wait |
| `taken/<id>.json` | a window, for a moment | What it did with a wake it took |

### The definition file

```json
{
	"version": 2,
	"handle": "reviewer",
	"name": "Reviewer",
	"role": "Reviews what lands on main",
	"job": "Watch the firmware repository and review what lands on main.",
	"instructions": "Answer in a few lines. Never push.",
	"cwd": "C:/work/firmware",
	"enabled": true,
	"paused": false,
	"hours": "office",
	"routines": [
		{ "id": "r1", "what": "Write the morning summary of open reviews.", "at": "weekdays 09:00", "does": "tell" },
		{ "id": "r2", "what": "Review what landed.", "when": { "command": "./news.ps1", "every_minutes": 15 } }
	]
}
```

| Key | Meaning |
| --- | --- |
| `version` | `2` |
| `handle` | Lowercase letters, digits and dashes; the same as the folder's name |
| `name`, `job`, `instructions` | Who the bot is; they go into its brief (`job` is required) |
| `role` | Optional: one line under its name in the pane |
| `cwd` | The folder its agent and its checks run in (`~` is your home) |
| `model` | Optional: omp's `--model` |
| `command` | Optional: the agent command instead of `omp` (`omp --auto-approve`, `claude`, …) |
| `enabled` | Off: no routine starts. A message or your own wake still reaches it |
| `paused` | Nothing reaches it; wakes wait until it is resumed |
| `hours` | `always`, or `office`: its checks run on weekdays from 09:00 up to 18:00, local time |
| `routines` | What it starts by itself, see below |

A definition that does not validate (no JSON, a wrong type, a time that is none, a folder that does not
exist) is listed in the pane with what is wrong, and never runs. The file is read again when it changes;
nothing needs a restart. Keys the plugin does not know are kept when it writes the file.

**Version 1 files are upgraded once, in place.** A `bot.json` without `version` (with `checks` and
`schedules`) that validates is rewritten as version 2 the first time this version of the plugin reads it:
each check becomes a routine with `when`, each schedule a routine with `at` and its `prompt` as `what`, in
that order, with the ids `r1`, `r2`, …. Every other value stays as it was (a paused bot stays paused, an
off one off), the times in `state.json` carry over, and the file as it was is kept beside it as
`bot.v1.json`. A version 1 file that does not validate is left untouched and reported as before.

### Routines

A routine is one thing the bot starts by itself. It has four parts:

| Key | Part | Meaning |
| --- | --- | --- |
| `what` | What | The instruction, in your words. Required with `at`; with `when` it may be empty (the bot then acts on what the check printed) |
| `at` or `when` | Starts | `at`: a time, in the grammar below. `when`: `{command, quiet?, every_minutes}`, a check command that starts the bot only when it reports something. One of the two |
| `does` | Does | `act` (the default): it does the work, within its job. `tell`: it only tells you what it found |
| `until` | Until | Optional: the outcome that ends the routine. The bot is told at each start to stop the routine once it is reached |

and `id` (letters, digits, dashes; its own within the bot) and `paused` (optional: the routine lets its
times pass). The pane writes each as a sentence: `When \`./news.ps1\` reports something (looked at every
15 minutes): Review what landed.` A bot makes, changes, pauses and stops its own routines with its
`routine` tool when you ask it for work at a time or on a condition ("check the build every morning and
tell me"); the pane's **New routine** form asks for the same four parts.

#### Starting on a check

Every `every_minutes` the host half runs `command` in the bot's folder, through `check.py`, in the shell
you use there (Windows PowerShell on Windows, `sh` elsewhere), for at most 120 seconds:

- it prints nothing, or what it prints matches `quiet` (a Python regular expression, case ignored): nothing
  starts, and the Routines view shows when it last ran;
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

#### Starting at a time

`at` is one of:

- `every 15 minutes`, `every minute`, `every 2 hours`, `every hour`;
- `daily 09:00` (also `every day at 09:00`, or just `09:00`);
- `weekdays 09:00`, `weekends 10:00`, `mon,wed,fri 18:30`, `mon-fri at 07:45`;
- `workdays 09:00-18:00`: weekdays at the first time and every five hours after it;
- a five-field cron line (`0 9 * * 1-5`, `*/10 8-18 * * mon-fri`).

Times are this machine's local time. A fire wakes the bot with the routine's `what`. A
time that passed while Tern was not running fires once when it runs again. Routines at a time fire whatever `hours`
says; a bot that is off or paused lets them pass.

## How a wake reaches the bot

Agents are reached through a window, so each Tern window asks the host half for work every two seconds.
Exactly one window gets each wake, and writes down what it did with it:

- the bot's pane is alive: the window that shows that pane puts the text into it. If the pane already holds
  a prompt that has not started, the wake waits and is tried again;
- otherwise a window starts the bot's agent in the bot's folder, as its own tab in a session named `Bots`,
  and returns to the session and pane you were in.

Bots live on the machine their files are on: a window that shows a remote host still asks this machine's
host half and starts agents in this machine's `Bots` session.

At most two bots work at once on their own initiative (their routines); the others' wakes wait their
turn, oldest first. A message and your own wake never wait for that, and reach a bot that is off. Wakes
that arrive while a bot works reach it as one message when its turn ends.

### How a bot's agent keeps its session

An omp bot's agent reports its session file; the host half keeps the path in `state.json`. When the bot's
pane is gone at its next wake, its agent starts as `omp --resume <session file> --append-system-prompt
<BRIEF.md>`: the same conversation, with a fresh brief. When the session file no longer exists, it starts
without `--resume`: a new conversation from the brief alone. The brief says who the bot is, its job and
instructions, its newest 25 lessons, its 15 most used recipes and how it works.

A bot with another `command` than omp gets the brief at the head of its first prompt, and a new
conversation each time its pane is gone. A bot whose `cwd` is your home folder starts omp with
`--allow-home`.

### The conversation with the owner

Each bot has one conversation with you, kept in `chat.jsonl` and shown in the Chat view. It is not the
agent's transcript: it holds what the two of you said to each other, and survives a new agent session.

- What you write in the pane is added to it and wakes the bot as `[Message from the owner] …`.
- The bot answers with its `tell` tool. An agent that ends a turn without calling `tell` still answers: the
  last message of that turn is taken as what it said. omp's is read from its session file, whole and without
  its thoughts; another agent's from its pane (a Tern window has to show the Bots pane or the bot's pane).
- The bot asks with its `ask` tool, with up to nine choices, and ends its turn. The question waits under
  Needs you and in the conversation. Your answer (a choice, or what you write while the question is open)
  wakes it with `[Answer from the owner] You asked: … The owner answers: …`.
- A wake from a routine leaves an entry in the conversation, one from another agent that agent's message, and a
  routine that was made, changed, paused or stopped a line saying by whom.

An entry is `{"at": <epoch seconds>, "kind": …, "text": …}` with `kind` one of `owner`, `bot` (`via`:
`tell` or `turn`), `ask` (`id`, `choices`), `answer` (`ask`: the question's id), `wake` (`trigger`: `check`,
`schedule` or `message`; `from`), `routine` (`op`, `by`). `activity.jsonl` has `{"at", "kind", "text",
"detail"?}` lines. Only the host half writes the two files: the tools leave a note in `told/` and the host
half takes it in, so a line is never half one writer's and half another's.

## The tools

`bots_mcp.py` serves six tools over MCP (server `bots`, registered from `agents.json`):

| Tool | Does |
| --- | --- |
| `tell` | `{text}`: says something to the owner in the bot's conversation (Markdown) |
| `ask` | `{question, choices?}`: puts a question to the owner; the answer wakes the bot |
| `routine` | `op list` (the default), `op add {routine}`, `op change {id, routine}` (only what changes), `op pause {id}`, `op resume {id}`, `op stop {id}`; a routine is `{what, at \| when: {command, every_minutes, quiet?}, does?, until?}` |
| `lesson` | `op add {text}` remembers what you taught the bot, `op list`, `op remove {id}` |
| `skill_save` | Saves how a job was done as a recipe `{name, description, steps}` |
| `skill_used` | Counts one use of a recipe and whether it worked `{name, worked}` |

The calling bot is the one whose pane runs the call (`TERN_PANE`). An agent that is no bot must name the
bot with `bot`, and is refused when it names none.

`routine` changes go through the host half, which validates them with the same grammar as the file and
writes `bot.json`: the tool puts `requests/<id>.json` and waits up to 20 seconds for `answers/<id>.json`.
With Tern not running it says so and changes nothing.

## For other plugins and programs

Everything another plugin or program needs is files in the data folder, plus links. A Tern plugin finds the
folder as the one named `bots` beside its own data folder. Nothing here needs this plugin's code, and all of
it is additive: `v` stays `1`.

### The directory: `bots.json`

`{ "v": 1, "bots": [ … ] }`, rewritten whenever what it says changed. It lists every bot, also one whose
definition does not validate:

| Key | Value |
| --- | --- |
| `handle`, `name` | Its handle and its name (the handle again when the definition does not validate) |
| `role` | Its role line, when it has one |
| `folder` | Its `cwd` with `~` expanded. Present whenever `bot.json` reads as JSON and names a `cwd`, also when the definition does not validate; absent otherwise |
| `enabled`, `paused` | Its switches (`paused` is also true while everything is paused). Absent when the definition does not validate |
| `state` | `off`, `paused`, `outside hours`, `idle`, `checking`, `waiting its turn`, `waiting for a window`, `working` or `needs you` |
| `working_since` | ISO UTC, present while `state` is `working` |
| `problem` | What is wrong: with its definition, or why its wakes are held |
| `job` | Its job text |
| `next`, `quiet_at` | When a routine next looks or starts, and when a check last found nothing (ISO UTC) |
| `last_wake` | `{ "at", "trigger" }` of its last wake (`trigger`: `owner`, `message`, `check`, `schedule`) |
| `waiting` | How many wakes wait for it |
| `pane` | The pane its agent runs in, while it has one |
| `ask` | Present while a question of the bot's waits for you: `{ "id", "text", "choices"?: [text], "at": ISO UTC }`, the oldest when several wait |

A bot that asked is `idle` in `state`; that it waits on you is its `ask`. Carly's `plugins.bots.bots()`
returns the same entries. A reader may also rely on `bots/<handle>/chat.jsonl` and `activity.jsonl` in the
formats under "The conversation with the owner"; readers never write them.

### Writing to a bot: a wake file

Any program writes to a bot by putting a file into `wake/` (write it under another name, or under a name
that starts with a dot, and rename it):

```json
{ "v": 1, "id": "talk-7f3a", "handle": "reviewer", "text": "Is the release branch ready?", "from": "@planner" }
{ "v": 1, "id": "boxes-7f3a", "handle": "bench", "text": "Why did it drop off Wi-Fi?", "owner": true }
{ "v": 1, "id": "boxes-7f3b", "handle": "bench", "text": "Keep it and wait", "owner": true, "ask": "7c2e" }
```

- Without `owner` it is a message from another agent: the bot gets `[Message from @planner] Is the release
  branch ready?`. This is how the `talk` plugin delivers a message to a bot.
- With `"owner": true` you wrote it somewhere else (the Boxes pane does this), and it is taken exactly as if
  written in this pane's message box: an `owner` entry in the conversation and the wake `[Message from the
  owner] …`. With `ask` naming a question of the bot's that still waits, it is the answer: an `answer` entry
  and the answer wake. An `ask` that names no open question leaves it a plain message. `from` is ignored.

The file is deleted once taken, which is how its writer knows; the same `id` is taken once. A file may be
64 KiB at most and its text is cut at 16,000 characters. A file that is no wake (no such bot, no text, an
`owner` that is not true or false) is deleted too and named at the bottom of the pane; one that does not
read as JSON gets four seconds first, in case its writer is still at it.

### Making a bot: the request `create`

`requests/<id>.json` (letters, digits and dashes in `<id>`), answered in `answers/<id>.json`, which is kept
for two minutes:

```json
{ "v": 1, "op": "create", "by": "Boxes", "name": "Bench", "role": "Looks after the box Bench",
  "job": "Look after the bench box and say what it needs.", "instructions": "Never flash it.",
  "cwd": "C:/boxes/homes/bench" }
```

```json
{ "v": 1, "request": "<id>", "ok": true, "handle": "bench" }
{ "v": 1, "request": "<id>", "ok": false, "error": "Its folder C:/boxes/homes/attic does not exist." }
```

The bot is made as the pane's New bot form makes one: a free handle from the name (`bench`, then
`bench-2`), version 2, on, not paused, no routines. `name`, `job` and `cwd` are required; `role`,
`instructions` and `by` are optional. What is wrong is said in the words a definition gets (`"cwd" is
missing.`), and nothing is made. The bot's activity starts with who made it (`Boxes made this bot`).

### Links

Any pane may render or open these; they act in the window where they were clicked.

| Link | Does |
| --- | --- |
| `tern-bots:bot/<handle>` | Shows the Bots pane (focuses the one that is open in the session, else opens one) with that bot picked |
| `tern-bots:bot/<handle>/<view>` | The same, on `chat`, `routines`, `memory`, `skills`, `activity` or `setup` |
| `tern-bots:beside/<handle>` | Opens that bot alone in a pane right of the bots and boxes in the tab, or focuses the one that shows it |
| `tern-bots:pane/<pane>` | Focuses that pane |
| `tern-bots:stop/<pane>` | Ends the turn of the agent in that pane |

A link to a bot or a view that is not there says so in a toast. A program that opens the block itself
passes the same as its arguments: `{ "bot", handle, view? }` (and `{ "new" }` for the New bot form).

## Limits

- **A wake needs an open Tern window.** With none open, routines still run in the session daemon, and
  their wakes wait in `state.json`: one per routine (a newer result replaces the one that waits), and the
  newest 20 messages per bot. The pane and the status segment say
  `waiting for a window`. The first window that opens delivers them.
- A window that took a wake and never answered (it closed, or was reloaded at that moment) loses it after
  30 seconds, and the wake goes out again. A wake is not delivered twice: the window records the delivery in
  the same step that makes it.
- When a bot's agent cannot be started, or exits right after it started (before any window saw it work),
  its wakes are held and the bot is listed under Needs you with the reason; **Retry** there, waking it,
  resuming it or changing its definition lets them go again.
- A bot's pane belongs to the window that shows it. While that window is closed and the pane lives on, the
  bot's wakes wait; after two minutes it is listed under Needs you: "Its pane is in a Tern window that is not
  open."
  Open that window, or close the pane (the next wake then starts the agent anew).
- Starting an agent shows the `Bots` session for a moment before Tern returns to where you were.
- Approval belongs to the agent: a bot whose agent asks before it acts is listed under Needs you until you
  answer in its pane (**Open its pane**). Give it `"command": "omp --auto-approve"` to let it act alone.
- A `workdays` time from Vidar ended in a time zone name; it is accepted and ignored: times are local.
- `python` must be on Tern's `PATH` (`python3` outside Windows), or set `TERN_BOTS_PYTHON`.
- Tern's plugin API cannot rename files, so `state.json` and `bots.json` are written in place: a program
  that reads one and finds no valid JSON should read it again.

## Development

```sh
lune run scripts/check.luau bots     # types, the lune tests, the Python tests
lune run scripts/scenes.luau bots    # the pane in a headless Tern, over tests/fixture
```

or one by one:

```sh
luau-lsp analyze --platform=standard --definitions=@tern=tern.d.luau bots/host.luau bots/window.luau bots/lib/*.luau
lune run bots/tests/run.luau
python -B -m unittest discover -s bots/tests
```

`lib/cron.luau` (the timing grammar), `lib/crew.luau` (the rules: which check is due, which wake goes out),
`lib/def.luau` (the definition and its upgrade), `lib/routine.luau` (a routine as a sentence and as a
form), `lib/log.luau` (the conversation and activity files), `lib/text.luau` (every word a bot reads),
`lib/edit.luau` and `lib/form.luau` (text fields and forms driven from a block's keys) and `lib/page.luau`
(the whole pane as a view of what the host half knows) use no Tern API. The rules, the grammar and the
wording of the wakes are ported from Vidar (Apache-2.0).

**`TERN_BOTS_SEED`** names a folder (relative to the plugin's folder, or absolute) whose content is copied
into the plugin's data folder when that folder has no bots yet; in the copied files `{{now-90}}` becomes
the time 90 seconds ago in epoch seconds and `{{iso-90}}` the same as a UTC time. While the variable is
set the plugin only shows: it hands no wake to a window and runs no check command, so the made-up bots of
`tests/fixture` never start an agent. What you write (also in a wake file) and a `create` request still go
into the files. The scenarios in `tests/*.txt` run over it (`tests/smoke.json`).

`tests/contract/` holds `bots.json` and one bot's `chat.jsonl` and `activity.jsonl` as the host half writes
them for a made-up crew over a fixed clock; `tests/test_contract.luau` compares them byte for byte, and a
test of a plugin that reads these files can take them from there. After a change that is meant:
`BOTS_CONTRACT_WRITE=1 lune run bots/tests/run.luau`.
