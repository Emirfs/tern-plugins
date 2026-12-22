"""Runs one check command of a bot and says whether it found anything.

The host half starts this in the bot's folder with one JSON request on stdin and reads one JSON line:

    {"command": "git fetch -q; git log --oneline HEAD..@{u}", "quiet": "^nothing$", "tag": "reviewer#1#1700000000"}
    {"tag": "reviewer#1#1700000000", "quiet": false, "failed": false, "text": "3f2a1c9 Fix the parser"}

The command runs in the shell this platform's users expect (Windows PowerShell on Windows, `sh` elsewhere).
What it prints decides: nothing, or output matching `quiet` (a regular expression, case ignored), is quiet.
A non-zero exit or no end within the timeout is never quiet; `text` then says how it failed first.
A `quiet` that is no regular expression answers `{"problem": ...}` and runs nothing.
The command gets this process's environment without `TERN_PLUGIN_DATA` (that names the bots plugin's folder).
Standard library only.
"""
from __future__ import annotations

import codecs
import json
import os
import re
import signal
import subprocess
import sys
import tempfile
import threading
from typing import IO, Any

# How long a check command may take, in seconds.
TIMEOUT_S = 120
# How much of each output stream a check hands to the model, in characters.
OUTPUT_CHARS = 16_000
# After the shell ends, how long to wait for pipes a surviving grandchild might still hold open.
PIPE_DRAIN_S = 2.0
# The encoded reply stays under this many bytes: a check that outlives a reload of the host half answers
# through Tern's `process_exit`, which keeps the last 64 KiB of stdout.
REPLY_BYTES = 60_000
# What PowerShell's messages call the script the command runs from, whatever its temporary name was.
SCRIPT_NAME = "check.ps1"

WINDOWS = os.name == "nt"


class Capped:
    """Keeps the head and the tail of a stream within `limit` characters; the tail is where errors usually are."""

    def __init__(self, limit: int) -> None:
        self.half = max(limit // 2, 1)
        self.head = ""
        self.tail = ""
        self.dropped = 0

    def append(self, text: str) -> None:
        if len(self.head) < self.half:
            room = self.half - len(self.head)
            self.head += text[:room]
            text = text[room:]
        if not text:
            return
        self.tail += text
        if len(self.tail) > self.half:
            self.dropped += len(self.tail) - self.half
            self.tail = self.tail[-self.half:]

    def text(self) -> str:
        if self.dropped == 0:
            return self.head + self.tail
        return f"{self.head}\n… [{self.dropped} characters omitted] …\n{self.tail}"


def is_quiet(output: str, quiet: str | None) -> bool:
    """Whether `output` (trimmed) says nothing is new: empty, or a match of the check's `quiet` pattern."""
    if output == "":
        return True
    return quiet is not None and re.search(quiet, output, re.IGNORECASE) is not None


def pattern_problem(quiet: str | None) -> str | None:
    """Why a check cannot run, in words for whoever set it; None when it can."""
    if quiet is None:
        return None
    try:
        re.compile(quiet, re.IGNORECASE)
    except re.error as exc:
        return f'The check\'s "nothing new" pattern is not a regular expression: {exc}'
    return None


def _wrapped(text: str) -> str:
    """A pattern for `text` as PowerShell prints it: any case, possibly broken over lines at any character."""
    return r"(?:\r?\n[ \t]*)?".join(re.escape(char) for char in text)


def scrub(text: str, script: str) -> str:
    """`text` with the temporary script's path and name replaced by `check.ps1`. PowerShell names the script
    in its error messages; the name changes every run, and the same failure must read the same every time."""
    stem = os.path.splitext(os.path.basename(script))[0]
    paths = {script, os.path.abspath(script), os.path.realpath(script)}
    for path in sorted(paths, key=len, reverse=True):
        text = re.sub(_wrapped(path), SCRIPT_NAME, text, flags=re.IGNORECASE)
    # The path spelled another way (a short 8.3 form, another root): at least its changing name goes.
    text = re.sub(_wrapped(stem + ".ps1"), SCRIPT_NAME, text, flags=re.IGNORECASE)
    return re.sub(_wrapped(stem), os.path.splitext(SCRIPT_NAME)[0], text, flags=re.IGNORECASE)


def fit(reply: dict[str, Any]) -> dict[str, Any]:
    """`reply` with its text cut in the middle until its JSON line is under REPLY_BYTES."""
    text = reply.get("text")
    if not isinstance(text, str):
        return reply
    keep = len(text)
    while len(json.dumps(reply, ensure_ascii=False).encode("utf-8")) >= REPLY_BYTES and keep > 0:
        keep = keep * 9 // 10
        half = keep // 2
        cut = len(text) - 2 * half
        reply["text"] = f"{text[:half]}\n… [{cut} characters omitted] …\n{text[len(text) - half:]}" if half else ""
    return reply


def _collect(stream: IO[bytes], sink: Capped) -> None:
    decoder = codecs.getincrementaldecoder("utf-8")(errors="replace")
    try:
        while True:
            chunk = stream.read1(65536)  # type: ignore[attr-defined]
            if not chunk:
                break
            sink.append(decoder.decode(chunk))
        sink.append(decoder.decode(b"", final=True))
    except (OSError, ValueError):
        pass  # the pipe was closed under us after a timeout


def _kill_tree(proc: subprocess.Popen[bytes]) -> None:
    if WINDOWS:
        # proc.kill() ends only powershell.exe; taskkill /T also ends everything it started.
        subprocess.run(["taskkill", "/pid", str(proc.pid), "/T", "/F"], stdin=subprocess.DEVNULL,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, check=False,
                       creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0))
    else:
        try:
            # The shell runs in its own session, so its process group reaches its children.
            os.killpg(proc.pid, signal.SIGKILL)
        except (ProcessLookupError, PermissionError):
            pass


def run_shell(command: str, cwd: str | None, timeout: float, limit: int) -> tuple[int | None, str, str, bool]:
    """Runs `command` in the platform's shell: (exit code, stdout, stderr, timed out), each stream capped."""
    script: str | None = None
    if WINDOWS:
        # A script file, not -Command: with redirected pipes that prints errors as CLIXML.
        body = "\n".join([
            "$ProgressPreference = 'SilentlyContinue'",
            "[Console]::OutputEncoding = [System.Text.Encoding]::UTF8",
            "$OutputEncoding = [System.Text.Encoding]::UTF8",
            command,
            "$__checkOk = $?",
            "if (-not $__checkOk) { if ($LASTEXITCODE -is [int] -and $LASTEXITCODE -ne 0) { exit $LASTEXITCODE } else { exit 1 } }",
        ])
        handle, script = tempfile.mkstemp(prefix="tern-bots-check-", suffix=".ps1")
        # The BOM makes Windows PowerShell 5.1 read the script as UTF-8 instead of the ANSI code page.
        with os.fdopen(handle, "w", encoding="utf-8-sig", newline="\n") as out:
            out.write(body)
        argv = ["powershell.exe", "-NoLogo", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass",
                "-File", script]
        extra: dict[str, Any] = {"creationflags": getattr(subprocess, "CREATE_NO_WINDOW", 0)}
    else:
        argv = ["sh", "-c", command]
        extra = {"start_new_session": True}
    out_text, err_text = Capped(limit), Capped(limit)
    # Tern hands this helper the bots plugin's data folder. A check is often another plugin's command line,
    # which would take that folder for its own: the command runs without it.
    env = {key: value for key, value in os.environ.items() if key != "TERN_PLUGIN_DATA"}
    try:
        proc = subprocess.Popen(argv, cwd=cwd, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                stderr=subprocess.PIPE, **extra)
        readers = [threading.Thread(target=_collect, args=(proc.stdout, out_text), daemon=True),
                   threading.Thread(target=_collect, args=(proc.stderr, err_text), daemon=True)]
        for reader in readers:
            reader.start()
        timed_out = False
        try:
            proc.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            timed_out = True
            _kill_tree(proc)
            try:
                proc.wait(timeout=10)
            except subprocess.TimeoutExpired:
                proc.kill()
        for reader, stream in zip(readers, (proc.stdout, proc.stderr)):
            reader.join(PIPE_DRAIN_S)
            # A reader still waiting on a grandchild's pipe keeps it; it ends with this process.
            if not reader.is_alive() and stream is not None:
                stream.close()
        out, err = out_text.text(), err_text.text()
        if script is not None:
            out, err = scrub(out, script), scrub(err, script)
        return (None if timed_out else proc.returncode), out, err, timed_out
    finally:
        if script is not None:
            try:
                os.unlink(script)
            except OSError:
                pass


def check(request: dict[str, Any], cwd: str | None = None) -> dict[str, Any]:
    """Runs the request's command and answers as the module's docstring says."""
    command = request.get("command")
    quiet = request.get("quiet")
    reply: dict[str, Any] = {"tag": request.get("tag")}
    if not isinstance(command, str) or not command.strip():
        return {**reply, "quiet": False, "failed": True, "text": "The check command could not run: it is empty."}
    if quiet is not None and not isinstance(quiet, str):
        return {**reply, "quiet": False, "failed": True, "problem": 'The check\'s "nothing new" pattern must be text.'}
    problem = pattern_problem(quiet)
    if problem:
        return {**reply, "quiet": False, "failed": True, "problem": problem}
    timeout = float(request.get("timeout") or TIMEOUT_S)
    limit = int(request.get("limit") or OUTPUT_CHARS)
    try:
        code, out, err, timed_out = run_shell(command, cwd, timeout, limit)
    except OSError as exc:
        return {**reply, "quiet": False, "failed": True, "text": f"The check command could not run: {exc}"}
    printed = "\n".join(part for part in (out.strip(), err.strip()) if part)
    if not timed_out and code == 0:
        return fit({**reply, "quiet": is_quiet(printed, quiet), "failed": False, "text": printed})
    how = f"did not end within {timeout:g} seconds" if timed_out else f"ended with exit code {code}"
    return fit({**reply, "quiet": False, "failed": True,
                "text": f"The check command {how}." + (f"\n{printed}" if printed else "")})


def main() -> int:
    for stream in (sys.stdin, sys.stdout):
        if hasattr(stream, "reconfigure"):
            stream.reconfigure(encoding="utf-8", newline="\n")
    try:
        request = json.loads(sys.stdin.read())
        if not isinstance(request, dict):
            raise ValueError("the request must be a JSON object")
    except ValueError as exc:
        reply: dict[str, Any] = {"quiet": False, "failed": True,
                                 "text": f"The check command could not run: bad request ({exc})."}
    else:
        reply = check(request)
    sys.stdout.write(json.dumps(reply, ensure_ascii=False) + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
