"""The log of what this plugin wrote to Jira and how each write is taken back.

One JSON file, `activity.json` in the plugin's data directory:

    {"version": 1, "entries": [{"id": "9f2c41d07b3a", "at": "2026-12-22T10:15:00Z", "key": "DEMO-142",
      "kind": "comment" | "move" | "assign" | "edit", "text": "what was written", "by": "agent" | "you",
      "undo": {...}, "written": {...}, "unconfirmed": true, "undone_at": "2026-12-22T10:20:00Z"}]}

Entries are oldest first. `undo` says how the write is taken back, `written` what it wrote, so an undo can see
that nothing changed since (an entry without `written` predates that check):

    undo {"kind": "comment", "commentId": "10042"}                     written {"body": "<sha256 of its text>"}
    undo {"kind": "move", "statusId": "3", "status": "In Progress"}    written {"statusId": "9"}
    undo {"kind": "assign", "accountId": "..." | null, "name": "..."}  written {"accountId": "..." | null}
    undo {"kind": "edit", "fields": {the old raw Jira values}}         written {"fields": {the values sent}}

An entry is appended before its request goes out, with `unconfirmed`; Jira's answer clears the mark, a refusal
removes the entry, and a reply that never comes leaves it marked until Jira can be read again.

Every reader and writer holds an OS lock on `activity.lock` (released by the system when a process dies), and
the file is replaced through a temporary file and a rename, so a crash leaves the old log or the new one and
two processes never lose each other's entries. It holds no credential.
"""
import contextlib
from datetime import datetime, timezone
import json
import os
from pathlib import Path
import secrets
import time

KEEP = 500        # entries kept, newest
TEXT_MAX = 2000   # characters of a write's text kept
LOCK_S = 20       # how long a writer waits for the lock
CLAIM_S = 120     # an undo that started this long ago and never finished (a crash) may start again


class Refused(Exception):
    """An undo that may not start; the message is for the user."""


def stamp():
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


if os.name == "nt":
    import msvcrt

    def _lock(handle):
        deadline = time.monotonic() + LOCK_S
        while True:
            handle.seek(0)
            try:
                msvcrt.locking(handle.fileno(), msvcrt.LK_NBLCK, 1)
                return
            except OSError:
                if time.monotonic() > deadline:
                    raise
                time.sleep(0.01)

    def _unlock(handle):
        handle.seek(0)
        msvcrt.locking(handle.fileno(), msvcrt.LK_UNLCK, 1)
else:
    import fcntl

    def _lock(handle):
        fcntl.flock(handle.fileno(), fcntl.LOCK_EX)

    def _unlock(handle):
        fcntl.flock(handle.fileno(), fcntl.LOCK_UN)


class Log:
    def __init__(self, path):
        self.path = Path(path)

    @contextlib.contextmanager
    def _locked(self):
        self.path.parent.mkdir(parents=True, exist_ok=True)
        with open(self.path.with_suffix(".lock"), "a+b") as handle:
            _lock(handle)
            try:
                yield
            finally:
                _unlock(handle)

    def _read(self):
        try:
            doc = json.loads(self.path.read_text(encoding="utf-8"))
            entries = doc["entries"]
            if not isinstance(entries, list):
                raise ValueError
        except FileNotFoundError:
            return []
        except (ValueError, KeyError, TypeError):
            # Not this module's writing (a hand edit gone wrong): keep it aside instead of overwriting it.
            os.replace(self.path, self.path.with_name(f"activity.unreadable-{int(time.time())}.json"))
            return []
        return [e for e in entries if isinstance(e, dict) and isinstance(e.get("id"), str)]

    def _write(self, entries):
        tmp = self.path.with_suffix(".tmp")
        with open(tmp, "w", encoding="utf-8", newline="\n") as out:
            json.dump({"version": 1, "entries": entries[-KEEP:]}, out, ensure_ascii=False, indent=1)
            out.write("\n")
            out.flush()
            os.fsync(out.fileno())
        for attempt in range(40):
            try:
                os.replace(tmp, self.path)
                return
            except PermissionError:
                # Windows refuses the rename while another program (a viewer, a scanner) has the log open.
                if attempt == 39:
                    raise
                time.sleep(0.05)

    def _change(self, entry_id, change):
        with self._locked():
            entries = self._read()
            entry = next((e for e in entries if e["id"] == entry_id), None)
            if entry is None:
                raise Refused("No such write to Jira in the log.")
            change(entry)
            self._write(entries)
            return entry

    def entries(self):
        """Newest first."""
        with self._locked():
            return self._read()[::-1]

    def append(self, key, kind, text, by, undo, written):
        """A write about to be sent: unconfirmed until `confirm`."""
        entry = {"id": secrets.token_hex(6), "at": stamp(), "key": key, "kind": kind, "text": text[:TEXT_MAX],
                 "by": by, "undo": undo, "written": written, "unconfirmed": True}
        with self._locked():
            entries = self._read()
            entries.append(entry)
            self._write(entries)
        return entry

    def confirm(self, entry, undo):
        """Jira has the write: the mark goes and `undo` is what takes it back. An entry another process took out
        while the reply was on its way is put back."""
        with self._locked():
            entries = self._read()
            stored = next((e for e in entries if e["id"] == entry["id"]), None)
            if stored is None:
                stored = dict(entry)
                entries.append(stored)
            stored.pop("unconfirmed", None)
            stored["undo"] = undo
            self._write(entries)
            return stored

    def remove(self, entry_id):
        """Jira never had the write."""
        with self._locked():
            entries = self._read()
            self._write([e for e in entries if e["id"] != entry_id])

    def unconfirmed(self, key, kind):
        """The writes of `kind` to `key` that Jira never answered, oldest first."""
        return [e for e in self.entries()[::-1]
                if e.get("unconfirmed") and e.get("key") == key and e.get("kind") == kind]

    def claim(self, entry_id):
        """Marks the entry as being undone and returns it; refuses one that is undone or being undone now."""
        def start(entry):
            if entry.get("undone_at"):
                raise Refused("This was already taken back.")
            if time.time() - float(entry.get("undoing") or 0) < CLAIM_S:
                raise Refused("This is being taken back right now.")
            entry["undoing"] = time.time()
        return self._change(entry_id, start)

    def release(self, entry_id):
        """The undo did not happen: the entry can be undone again."""
        self._change(entry_id, lambda entry: entry.pop("undoing", None))

    def done(self, entry_id):
        def finish(entry):
            entry.pop("undoing", None)
            entry["undone_at"] = stamp()
        self._change(entry_id, finish)
