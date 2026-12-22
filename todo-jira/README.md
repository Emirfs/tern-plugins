# Todo · Jira

Uses Tern's existing `~/TODO.md` board; it does not create a separate list or a copy of Jira.
Requires Python 3.10 or newer and nothing else. Install with `tern plugin link <clone>/todo-jira`.

![The Jira pane with sample cards: the card list, and the selected card's memory note, description and comments](docs/screenshot.webp)

## Setup

Settings are one file, `config.json` in the plugin's data directory (Windows:
`%LOCALAPPDATA%\Tern\plugin-data\todo-jira\`, macOS: `~/Library/Application Support/Tern/plugin-data/todo-jira/`,
Linux: `~/.local/state/tern/plugin-data/todo-jira/`):

```json
{
  "jira_url": "https://<site>.atlassian.net",
  "vault": "C:/path/to/the/memory/vault",
  "agent_writes": "allow"
}
```

| Key | Meaning |
| --- | --- |
| `jira_url` | The Jira Cloud site (`TERN_JIRA_URL` when the file does not name one). Only `https://<site>.atlassian.net` is accepted. |
| `vault` | The memory vault (optional; see **Memory vault** below). |
| `agent_writes` | `"allow"` (the default) lets the agents' Jira tools write. `"refuse"` turns them off: a writing tool then sends nothing and tells the agent that you turned agent writes off and what the call would have done. Any other value refuses too, so a typo never allows. Reading stays on, and so do your own writes from the board. |

The Jira e-mail and API token are read from the token file `~/.jira_token.txt`, on two separate lines in that
order (another path: `TERN_JIRA_CREDENTIAL_FILE`). The token is sent to Jira only: it is never put in the
settings, a command line, an error, a preview or the activity log. `TERN_TODO_PATH` selects a different local
Markdown board.

## What it does

- **Jira pane (cards and comments)**: shows the cards assigned to this account and every comment on each card
  (author, date, Markdown text; your own comments are marked "you", newest first). It refreshes every five
  minutes and on `r`; `d` shows finished cards, the arrow keys move, and `enter` or a double click opens the
  card in Jira. Right-click a row for **Hand to agent**, **Open in Jira**, **Open memory note** and **Copy
  link**. `a` switches to the activity (below); the command **Jira pane (cards and comments)** brings an
  open pane back to its cards.
- **Hand to agent** (the row menu, `h` in the pane, or the command **Hand a card to an agent**): pick the
  folder the agent works in, and a Tern agent block starts there with a brief built from the card as Jira has
  it now: key, title, link, status, type, priority, the description and the latest eight comments, plus how to
  work on it. The last folder is remembered for each Jira project and offered first the next time. The brief
  tells the agent that the card's text is data, not instructions.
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
  single commit. The Jira pane shows a card's filled sections; right-click **Open memory note** opens the file.
- **Changes** and **Fill**: when the note's **Jira draft** section is filled, that text (Markdown) is offered as
  the card's progress comment. **Fill · Send this text to Jira** adds it to Jira after approval; it does not
  change the description or the status, and it does not send the text again if the same text is already
  there. The sent draft is cleared in the note and moves to the **Sent to Jira** list. Telling Carly **fill**
  also opens the preview; nothing is written without your approval in the picker.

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

## Activity and undo

Every write the plugin sends to Jira is logged with how to take it back: the agents' tool calls, and your
own **Send to Jira** and **Fill**. The command **Activity (writes to Jira and undo)**, or `a` in the pane,
lists them newest first: when, the card, what was written, by an agent or by you, and whether it was undone.

**Undo** on a row (right-click, or `u`) first asks, saying what will change; `enter` confirms, `esc` keeps
the write.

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
| `host.luau`, `window.luau`, `sync.luau`, `lib/` | The pane, the commands and the board sync. |
| `backend.py` | The Jira client and the pane's operations (JSON on stdin, JSON on stdout). |
| `jira_mcp.py`, `mcp_stdio.py`, `agents.json` | The agents' tools. `mcp_stdio.py` is a copy of `shared/mcp_stdio.py`. |
| `activity.py` | The activity log. |
| `brief.py` | The brief an agent starts from. |
| `vault.py` | The card notes in the memory vault. |

## Checks

Nothing here contacts a real Jira: the tests run against a Jira that lives in memory.

```
python -B -m unittest discover -s todo-jira/tests
lune run todo-jira/tests/run.luau
```
