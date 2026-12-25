# Memory vault

Tern panel and agent tools for the shared memory vault: a folder of Markdown notes (`jira/`, `projects/`,
`devices/`, `daily/`, `cards/`, `inbox/`) with its own tools in `.tools/`. Requires Python 3.10+. The panel
never writes to the vault directly: accepting and rejecting go through the vault's `.tools/inbox.py`, searching
through the vault's MCP server `.tools/hafiza_mcp.py`.

![The Memory vault pane with sample suggestions: the list, the selected suggestion with Accept and Reject, and today's note](docs/screenshot.png)

## The panel

- **Memory: suggestions and today** opens the panel, or focuses it if it is already open.
- **Memory: search** opens it with the query line focused.
- **Suggestions**: what agents leave with `memory_write op=propose` (summary, decision, lesson, profile, rule
  idea, open task). The selected suggestion shows its text, reason and source. **Accept** (`a`) applies the
  suggestion to its target note and commits; **Reject** (`x`) deletes the suggestion (it stays in git
  history). Right-click **Open target note** opens the note.
- Rule ideas do not go to the rule files automatically: if accepted they are written to `rules-accepted.md`
  in the vault, and you move them to agent-rules by hand.
- **Today**: the vault's `daily/<today>.md` note.
- The panel refreshes every minute and on `r`.

### Search

`/` opens the query line. Type words and press Enter: the results list each note's path, title and summary.

![Search over the sample vault: five notes that match "ota"](docs/search.png)

| Key | In the query line | In the results |
| --- | --- | --- |
| Enter | search | open the selected note |
| ↑ ↓ (or `k` `j`) | ↓ moves to the results | select |
| `/` | types `/` | edit the query |
| `r` | types `r` | search again |
| Escape | back to the inbox | back to the inbox |

A click on the query line edits it, a double click on a row (or right-click **Open note**) opens the note. The
last query and its results stay while the pane lives; the query also survives a plugin reload.

Matching is the vault's (`memory_search`): case, accents and the Turkish dotted and dotless i are folded on both
sides, every word of the query must start a word of the note's path, title or text, and a plural `s` on a query
word is ignored. Notes with more of the words in their path or title come first; among equals pinned cards, then
the note updated last. `inbox/` and dot folders are never searched. At most 20 notes are listed. While a query
is being answered, asking the same one again starts nothing.

The query line is an `input` node whose text the block owns: Tern sends each key to the block, the block edits
the text and draws it again. The caret is always at the end (Backspace deletes a character, Ctrl+Backspace a
word, a paste becomes one line).

## Tools for agents

`agents.json` registers the MCP server `hafiza`: `python -B vault_mcp.py`. The launcher finds the vault (below)
and runs the vault's own `.tools/hafiza_mcp.py` in the same process, so agents get exactly the vault's tools:

| Tool | Does |
| --- | --- |
| `memory_search` | Finds notes; returns `- path · title — summary` lines |
| `memory_read` | Reads one note or one of its sections |
| `memory_write` | Logs a sourced line, drafts a Jira comment, writes a device note, or proposes anything else to the inbox |

When no vault is found, or the vault's server fails while loading (its traceback goes to stderr), the launcher
still answers the MCP handshake and lists the three tools, and every call fails with one sentence that says
where it looked or what the server raised.

## Where the vault is

The panel and the launcher use one rule:

1. `HAFIZA_DIR`, when set;
2. `vault` in `config.json` of the plugin's data folder (`{"vault": "D:/notes/hafiza"}`), when set;
3. `~/GitHub/araclar/hafiza`, when it holds `.tools/hafiza_mcp.py`;
4. `C:\GitHub\araclar\hafiza` (the system drive), when it holds `.tools/hafiza_mcp.py`.

A setting (1 or 2) is taken as given: if it is wrong the panel and the tools say so instead of opening another
vault. The same goes for a `config.json` that exists but is not a JSON object (a byte-order mark before it is
fine): that is reported as the problem until the file is fixed or `HAFIZA_DIR` is set.

The data folder is `TERN_PLUGIN_DATA` when Tern or the MCP registration sets it, else
`$TERN_CONFIG_DIR/plugin-data/hafiza`, else `%LOCALAPPDATA%\Tern\plugin-data\hafiza` (Windows),
`~/Library/Application Support/Tern/plugin-data/hafiza` (macOS) or
`${XDG_STATE_HOME:-~/.local/state}/tern/plugin-data/hafiza` (Linux). `HAFIZA_PYTHON` names another Python for
the panel.

## Card notes

Memory cards live in the vault as `cards/<kind>/<slug>-<id>.md`, `kind` one of `fact`, `preference`, `lesson`,
`decision`, `project`, `task`, `log`:

```markdown
---
type: card
kind: lesson
id: c-0421
tags: [bench, relay]
source: session:example
project: clock
pinned: true
created: 2026-01-02
updated: 2026-03-04
---

# Relay board needs a warm-up

## Summary

Wait two seconds after power-on before the first reading.
```

Search reads `pinned` and `updated` (else `created`, else `date`, else the file's modification time) from the
frontmatter for its order; dates are ISO 8601 (`2026-03-04` or `2026-03-04T10:15:00`) so they sort as text. The
title line and the first two lines of `## Summary` are what a result shows.

## Tests

From the repository root: `lune run hafiza/tests/run.luau` (the `lib/` modules and the block under a stub
runtime) and `python -B -m unittest discover -s hafiza/tests` (the launcher against fixture vaults). The vault's
search has its own tests beside it (`.tools/test_hafiza_mcp.py`). `lune run scripts/scenes.luau hafiza` opens the
pane in a headless Tern over the sample vault in `tests/vault`; the pictures above are its shots.
