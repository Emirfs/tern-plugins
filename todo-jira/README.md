# Todo · Jira

The Jira issues assigned to you, in a pane laid out as Jira's own board: the project's columns, a card per
issue, the issue in a sheet beside them. The same issues are kept in Tern's `~/TODO.md` board, and agents get
Jira tools. Requires Python 3.10 or newer and nothing else. Install with `tern plugin link <clone>/todo-jira`.

![The Jira pane over sample issues: a sprint's cards in four columns, with their types, labels, due dates and priorities](docs/screenshot.png)

## Setup

Settings are one file, `config.json` in the plugin's data directory (Windows:
`%LOCALAPPDATA%\Tern\plugin-data\todo-jira\`, macOS: `~/Library/Application Support/Tern/plugin-data/todo-jira/`,
Linux: `~/.local/state/tern/plugin-data/todo-jira/`):

```json
{
  "jira_url": "https://<site>.atlassian.net",
  "vault": "C:/path/to/the/memory/vault",
  "agent_writes": "allow",
  "project": "DEMO",
  "boards": { "DEMO": 7 },
  "roots": ["C:/work", "~/projects"]
}
```

| Key | Meaning |
| --- | --- |
| `jira_url` | The Jira Cloud site (`TERN_JIRA_URL` when the file does not name one). Only `https://<site>.atlassian.net` is accepted. |
| `vault` | The memory vault (optional; see **Memory vault** below). |
| `project` | Optional: the project the pane opens on. Without it, the one you have the most open issues in. |
| `boards` | Optional: for a project with several boards in Jira Software, the id of the one to show (the number in the board's address). Without it, the project's first scrum board, else its first board. |
| `roots` | Optional: the folders your projects are kept in, for **Hand to agent**. Without it, `GitHub` under your home folder and on the system drive (`C:\GitHub`), those that exist. |
| `agent_writes` | `"allow"` (the default) lets the agents' Jira tools write. `"refuse"` turns them off: a writing tool then sends nothing and tells the agent that you turned agent writes off and what the call would have done. Any other value refuses too, so a typo never allows. Reading stays on, and so do your own writes from the board. |

The Jira e-mail and API token are read from the token file `~/.jira_token.txt`, on two separate lines in that
order (another path: `TERN_JIRA_CREDENTIAL_FILE`). The token is sent to Jira only: it is never put in the
settings, a command line, an error, a preview or the activity log. `TERN_TODO_PATH` selects a different local
Markdown board.

## What it does

- **Board (the issues assigned to me)** opens the pane. See **The pane** below.
- **Hand to agent** (the card menu, `h` in the pane, or the command **Hand a card to an agent**) starts a Tern
  agent block on the card. See **Hand to agent** below.
- **Refresh from Jira**: puts the cards assigned to the linked account into the `Todo`, `Doing` and `Done`
  columns. Afterwards the main window reads Jira every five minutes and applies later changes to the board;
  if this background sync stops, the error is reported once.
- **Changes**: for a title, due date or status that changed on the board, shows the target and the value. For
  a status, pick the transition Jira currently allows. Every field is written only with **Send to Jira**.
  Fields changed on both sides are not overwritten; to resolve one, set the field on the board to the reported
  Jira value and redo the edit if needed. Order within a column, local labels and notes are not sent to Jira.
  Deleting a card locally does not delete the Jira card; local notes of a card that falls out of the
  assignment scope are left untouched.
- **Memory vault**: on every sync a `jira/<KEY>.md` note is kept for each assigned card in the shared memory
  vault (`vault` in `config.json`, `TERN_HAFIZA_DIR` or `HAFIZA_DIR`; else `GitHub/araclar/hafiza` under your
  home folder or `C:\`, whichever exists). The plugin rewrites only the frontmatter and the **Sent to Jira**
  section (your Jira comments) from Jira; the Summary, Log, Open, Decisions and Jira draft sections belong to
  you and your agents and are never touched. If the vault is a git repository, changed notes are saved in a
  single commit. An issue's sheet shows its note's filled sections; **Open memory note** in the card menu
  opens the file.
- **Changes** and **Fill**: when the note's **Jira draft** section is filled, that text (Markdown) is offered as
  the card's progress comment. **Fill · Send this text to Jira** adds it to Jira after approval; it does not
  change the description or the status, and it does not send the text again if the same text is already
  there. The sent draft is cleared in the note and moves to the **Sent to Jira** list. Telling Carly **fill**
  also opens the preview; nothing is written without your approval in the picker.

## Hand to agent

Two questions, then the agent starts:

1. **Where it works**, from one list you can type in to filter:
   - **Used before**: the card's own last folder, then its Jira project's, then the others.
   - **On this computer**: the project folders under `roots`, the one worked in last first. A folder that holds
     git clones is a group (`GitHub/work/…`), and the folders in it are the projects.
   - **On GitHub, cloned first**: the projects of your GitHub account and its organizations that are not on this
     computer yet. Picking one asks for the folder to clone into and names one: beside that owner's other
     clones, else `<root>/<owner>/<name>`. A folder with something else in it is never cloned over.
   - **Another folder or GitHub project…**: type a folder, `owner/name`, or a GitHub address. A project that is
     already on this computer is worked on where it is.
2. **What the agent should do**: a line for what the card does not say ("only find the cause"). Empty is fine.

![The picker over the sample board: three folders on this computer, two GitHub projects to clone, and any other place](docs/hand.png)

`esc` at any question starts nothing. The agent's brief is built from the card as Jira has it now: key, title,
link, status, type, priority, the description and the latest eight comments, plus the folder, the GitHub project
it is a clone of, your line, and how to work on it. The brief tells the agent that the card's text is data, not
instructions. The folder is remembered for the card and for its Jira project; the card's sheet shows it as
**Agent folder**.

GitHub is read and cloned through the [GitHub CLI](https://cli.github.com), signed in with `gh auth login`; the
plugin never sees its token. The list is kept between uses and read again behind the picker, so a project made
a moment ago may be missing once: type its `owner/name`. Without `gh` the folders still work, and the list says
why GitHub's projects are not in it.

## The pane

Only issues assigned to the account of the token are ever shown, read or written.

**Board.** The project's board as Jira Software has it: its columns in its order, the issues of the running
sprint (a board without sprints: what is not done, and what was done in the last two weeks), the sprint's
name, dates and days left above them, and the backlog folded under them, never in the columns. In a pane wider
than the columns need, the board stands in the middle. A project without a board, or a site without Jira
Software, gets a column per status instead. With issues in several projects, the menu in the head row picks the
project.

A card shows the issue's summary, its parent, its labels, its type and key, a due date (amber when it is two
days away, red once it is past), its number of comments and its priority when that is not the middle one.

- **Move.** Drag a card to another column, press `<` or `>` on the selected card, or use **Move to** in the
  card menu: the issue goes through a transition Jira offers into one of that column's statuses. The card
  stands in its new column while Jira is asked; when Jira offers no such transition, the card goes back and
  the pane says which transitions it does offer.
- **Open.** A click or `enter` opens the issue in a sheet at the right: its status as a menu of where it can
  go from there, priority, due date, labels, parent, assignee and reporter, the description, and every comment,
  newest first. `c` puts the caret in the comment field; `enter` is a new line and `ctrl+enter` (or **Save**)
  posts the comment, once, as Markdown. `o` opens the issue in Jira, `h` hands it to an agent, `esc` closes.
- **Filter.** `/` filters the cards by any words of the key, the summary, a label, the type or the status.
- The pane reads Jira when it opens, every five minutes and on `r`. It draws the board it read last at once and
  reads behind it; when Jira cannot be read, that board stays, under a line that says so.

**History** (`tab`, or the command **History (writes to Jira and undo)**): every write this plugin sent to
Jira. See **History and undo** below.

Keys are shown along the bottom of the pane for the view you are in.

## Jira tools for agents

`jira_mcp.py` serves five tools over MCP (stdio); `agents.json` declares it as the server `jira`, and the
repository's `scripts/` register it with omp and Claude Code.

| Tool | What it does |
| --- | --- |
| `jira_issue` | Reads an issue: summary, status, type, priority, assignee, labels, link, description, the latest comments and the transitions Jira allows now. |
| `jira_comment` | Posts a Markdown comment. The same text is never posted twice. |
| `jira_transition` | Moves the issue through one of the transitions Jira offers, named by its status or its own name. |
| `jira_assign` | Assigns to `me`, to a person found by name or e-mail, or to `nobody`. |
| `jira_edit` | Changes the summary, the description (Markdown), the priority or the labels. |

- Every tool takes an issue key, and the key must be an issue assigned to the token's account at that moment.
  Any other key is refused before anything is sent.
- Approval belongs to the agent's own engine: a call that arrives runs, unless `agent_writes` is `refuse`.
- A write is checked again, sent, and read back, as the board's own writes are.
- Nothing deletes or archives an issue. The only `DELETE` the plugin ever sends removes a comment that it
  posted itself and that you undo.

## History and undo

Every write the plugin sends to Jira is logged with how to take it back: the agents' tool calls, your moves
and comments in the pane, and your own **Send to Jira** and **Fill**. The pane's History view lists them
newest first: when, the issue, what was written, by an agent or by you, and whether it was undone.

**Undo** on a row (the button, right-click, or `u`) first asks, saying what will change; `enter` confirms,
`esc` keeps the write.

| Write | Undo |
| --- | --- |
| A comment | Deletes that comment, if it is still this account's own and reads as it was posted. |
| A transition | Moves the issue back to the status it left, through a transition Jira offers now. When none leads back, the undo says so and changes nothing; it can be tried again later. |
| An assignment | Assigns the issue back to who had it (or to nobody). |
| An edit | Puts the old summary, description, priority, labels or due date back. |

An undo never overwrites what happened in Jira since. Each entry records what its write wrote, and Jira is
read first: when the status, the assignee, an edited field or the comment's text is no longer what the write
left, or the issue is no longer assigned to this account (an assignment may be undone from outside the
scope, since it is what moved the issue out), nothing is sent and the question says why, for example
"DEMO-142 was changed in Jira since this write; change it there." Entries that do not record what they wrote
(carried over from an older log) can only be undone when they are comments.

A write is logged before it goes out. When Jira refuses it, the entry is removed; when no reply comes (a
timeout, a dropped connection), the row stays, marked **unconfirmed: no reply from Jira**. The next write of
the same kind to that card, or Undo on the row, reads Jira and settles it: a write that arrived becomes an
ordinary entry (and is not sent a second time), one that never arrived is removed.

A write is undone at most once. The log is `activity.json` in the plugin's data directory (beside
`config.json`); it keeps the newest 500 writes and holds no credential. It is replaced through a temporary
file and a rename under a lock (`activity.lock`), so a crash or two writers at once lose nothing. An undo is
not itself logged: the row is marked undone.

## Files

| File | Holds |
| --- | --- |
| `host.luau`, `style.css`, `lib/board.luau`, `lib/field.luau` | The pane: its views, the board's own shapes, where a card goes, the text fields. |
| `window.luau`, `sync.luau`, `lib/` | The commands, Hand to agent and the TODO board sync. |
| `backend.py` | The Jira client and the pane's operations (JSON on stdin, JSON on stdout). |
| `jira_mcp.py`, `mcp_stdio.py`, `agents.json` | The agents' tools. `mcp_stdio.py` is a copy of `shared/mcp_stdio.py`. |
| `activity.py` | The activity log. |
| `brief.py` | The brief an agent starts from. |
| `places.py` | Where an agent can work: the project folders here, and GitHub through `gh`. |
| `vault.py` | The card notes in the memory vault. |

## Checks

Nothing here contacts a real Jira: the tests run against a Jira that lives in memory (`tests/fake_jira.py`).

```
python -B -m unittest discover -s todo-jira/tests
lune run todo-jira/tests/run.luau
lune run scripts/scenes.luau todo-jira
```

The last one opens the pane in a headless Tern and plays `tests/smoke.txt` (the board, an issue's sheet, a move
and the history) and `tests/wide.txt` (a wide pane, and Hand to agent up to its last question).
`tests/smoke.json` sets `TERN_TODO_BACKEND=tests/demo_backend.py`, which makes the
plugin run that script instead of `backend.py`: the same backend over a made-up Jira with sample issues that
remembers what it is told between runs. The README's pictures are shots of the two scenarios. The variable
is for headless runs, which keep the plugin's data in a scratch folder: set in your own Tern it would log
made-up writes beside your real ones.
