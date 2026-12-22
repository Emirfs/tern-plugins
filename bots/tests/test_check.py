"""check.py against real commands: the platform's shell runs this Python with small one-line programs."""
import io
import json
import os
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

import check  # noqa: E402

# How the platform's shell calls a program by its full path.
PYTHON = f'& "{sys.executable}"' if os.name == "nt" else f'"{sys.executable}"'


def python(code: str) -> str:
    """A command line that runs `code` (no double quotes in it) in this Python."""
    assert '"' not in code
    return f'{PYTHON} -c "{code}"'


class Quiet(unittest.TestCase):
    def test_no_output_is_quiet(self):
        reply = check.check({"command": python("pass"), "tag": "watcher#1#7"})
        self.assertEqual(reply, {"tag": "watcher#1#7", "quiet": True, "failed": False, "text": ""})

    def test_output_matching_the_pattern_is_quiet_whatever_its_case(self):
        reply = check.check({"command": python("print('Nothing NEW since nine')"), "quiet": "^nothing new"})
        self.assertTrue(reply["quiet"])
        self.assertFalse(reply["failed"])
        self.assertEqual(reply["text"], "Nothing NEW since nine")

    def test_other_output_is_news_and_comes_back_trimmed(self):
        reply = check.check({"command": python("print(); print('2 new issues'); print()"), "quiet": "^nothing new"})
        self.assertFalse(reply["quiet"])
        self.assertFalse(reply["failed"])
        self.assertEqual(reply["text"], "2 new issues")

    def test_what_the_command_writes_to_stderr_counts_as_output(self):
        reply = check.check({"command": python("import sys; print('to out'); sys.stderr.write('to err')")})
        self.assertFalse(reply["quiet"])
        self.assertEqual(reply["text"].splitlines(), ["to out", "to err"])


class Failures(unittest.TestCase):
    def test_a_failed_command_is_never_quiet(self):
        # It prints nothing at all, and what it would print matches the pattern: still not quiet.
        silent = check.check({"command": python("import sys; sys.exit(3)")})
        self.assertEqual((silent["quiet"], silent["failed"]), (False, True))
        self.assertEqual(silent["text"], "The check command ended with exit code 3.")
        matching = check.check({"command": python("import sys; print('nothing new'); sys.exit(3)"), "quiet": "nothing new"})
        self.assertEqual((matching["quiet"], matching["failed"]), (False, True))
        self.assertEqual(matching["text"], "The check command ended with exit code 3.\nnothing new")

    def test_a_command_that_does_not_exist_fails(self):
        reply = check.check({"command": "tern-bots-no-such-program --at-all"})
        self.assertEqual((reply["quiet"], reply["failed"]), (False, True))
        self.assertIn("The check command ended with exit code", reply["text"])

    def test_a_pattern_that_is_no_regular_expression_runs_nothing(self):
        with tempfile.TemporaryDirectory() as folder:
            marker = Path(folder) / "ran"
            reply = check.check({"command": python(f"open(r'{marker}', 'w').close()"), "quiet": "(unclosed"})
            self.assertIn("is not a regular expression", reply["problem"])
            self.assertFalse(reply["quiet"])
            self.assertFalse(marker.exists(), "the command ran although its pattern was refused")


class Limits(unittest.TestCase):
    def test_the_command_is_killed_at_the_timeout(self):
        with tempfile.TemporaryDirectory() as folder:
            marker = Path(folder) / "survived"
            code = f"import time; print('started', flush=True); time.sleep(4); open(r'{marker}', 'w').close()"
            began = time.monotonic()
            reply = check.check({"command": python(code), "timeout": 1.5})
            took = time.monotonic() - began
            self.assertEqual((reply["quiet"], reply["failed"]), (False, True))
            self.assertEqual(reply["text"], "The check command did not end within 1.5 seconds.\nstarted")
            self.assertLess(took, 3.9, "check.py waited for the command instead of stopping it")
            time.sleep(max(0.0, 4.6 - took))
            self.assertFalse(marker.exists(), "the command went on running after the timeout")

    def test_long_output_is_cut_to_its_head_and_tail(self):
        reply = check.check({"command": python("print('a' * 3000 + 'b' * 3000)"), "limit": 200})
        self.assertFalse(reply["quiet"])
        self.assertTrue(reply["text"].startswith("a" * 100 + "\n… ["))
        self.assertIn("characters omitted] …\n" + "b" * 90, reply["text"])
        self.assertTrue(reply["text"].endswith("b" * 90))
        self.assertLess(len(reply["text"]), 260)

    def test_the_default_limits_are_the_ported_ones(self):
        self.assertEqual((check.TIMEOUT_S, check.OUTPUT_CHARS), (120, 16_000))

    def test_the_answer_always_fits_what_a_reload_can_deliver(self):
        # A quote is two bytes in JSON: 16,000 of them on each stream is more than one answer may be.
        code = "import sys; print(chr(34) * 20000); sys.stderr.write(chr(34) * 20000)"
        reply = check.check({"command": python(code), "tag": "watcher#1#7"})
        encoded = json.dumps(reply, ensure_ascii=False).encode("utf-8")
        self.assertLess(len(encoded), 60_000)
        self.assertGreater(len(encoded), 40_000, "far more was cut than had to be")
        self.assertEqual((reply["tag"], reply["quiet"], reply["failed"]), ("watcher#1#7", False, False))
        self.assertTrue(reply["text"].startswith('"' * 100))
        self.assertTrue(reply["text"].endswith('"' * 100))
        self.assertIn("characters omitted] …", reply["text"])

    def test_text_that_fits_is_not_touched(self):
        reply = {"tag": "t", "quiet": False, "failed": False, "text": "é" * 16_000}
        self.assertEqual(check.fit(dict(reply)), reply)
        huge = check.fit({"tag": "t", "quiet": False, "failed": False, "text": "é" * 40_000})
        self.assertLess(len(json.dumps(huge, ensure_ascii=False).encode("utf-8")), 60_000)


class SameFailure(unittest.TestCase):
    """The same failure must read the same run after run, or it wakes the bot every time."""

    SCRIPT = os.path.join(tempfile.gettempdir(), "tern-bots-check-q0wzns5m.ps1")

    def test_the_scripts_path_becomes_a_fixed_name(self):
        text = f"Get-Item : Cannot find path 'C:\\no\\such' because it does not exist.\r\nAt {self.SCRIPT}:4 char:1\r\n+ Get-Item"
        self.assertEqual(
            check.scrub(text, self.SCRIPT),
            "Get-Item : Cannot find path 'C:\\no\\such' because it does not exist.\r\nAt check.ps1:4 char:1\r\n+ Get-Item",
        )

    def test_a_path_wrapped_over_lines_is_still_found(self):
        for at in (5, len(self.SCRIPT) - 12, len(self.SCRIPT) - 2):
            wrapped = self.SCRIPT[:at] + "\r\n" + self.SCRIPT[at:]
            self.assertEqual(check.scrub(f"At {wrapped}:4 char:1", self.SCRIPT), "At check.ps1:4 char:1", at)
        indented = self.SCRIPT[:-9] + "\n    " + self.SCRIPT[-9:]
        self.assertEqual(check.scrub(f"({indented}:String)", self.SCRIPT), "(check.ps1:String)")

    def test_the_name_goes_also_when_the_path_is_spelled_another_way(self):
        text = "At C:\\USERS\\JANE~1\\AppData\\Local\\Temp\\TERN-BOTS-CHECK-Q0WZNS5M.ps1:4 char:1 (tern-bots-check-q0wzns5m)"
        self.assertEqual(
            check.scrub(text, self.SCRIPT),
            "At C:\\USERS\\JANE~1\\AppData\\Local\\Temp\\check.ps1:4 char:1 (check)",
        )

    @unittest.skipUnless(os.name == "nt", "only PowerShell runs the command from a script file")
    def test_a_powershell_error_is_the_same_text_every_run(self):
        request = {"command": "Get-Item C:\\no\\such\\tern-bots-file -ErrorAction Stop"}
        first, second = check.check(dict(request)), check.check(dict(request))
        self.assertTrue(first["failed"])
        self.assertEqual(first["text"], second["text"])
        self.assertIn("At check.ps1:4 char:1", first["text"])
        self.assertNotIn("tern-bots-check-", first["text"])
        # Long enough for PowerShell to break its message, with the script's name in it, over lines.
        missing = "tern-bots-no-such-command-" + "x" * 150
        first, second = check.check({"command": missing}), check.check({"command": missing})
        self.assertEqual(first["text"], second["text"])
        self.assertNotIn("tern-bots-check-", first["text"].replace("\r", "").replace("\n", ""))


class Surroundings(unittest.TestCase):
    def test_the_command_runs_in_the_folder_it_is_given(self):
        with tempfile.TemporaryDirectory() as folder:
            reply = check.check({"command": python("import os; print(os.getcwd())")}, cwd=folder)
            self.assertEqual(os.path.realpath(reply["text"]), os.path.realpath(folder))

    def test_the_command_does_not_get_the_bots_data_folder(self):
        code = "import os; print(os.environ.get('TERN_PLUGIN_DATA', 'unset'), os.environ.get('TERN_BOTS_TEST', 'unset'))"
        with mock.patch.dict(os.environ, {"TERN_PLUGIN_DATA": "/data/bots", "TERN_BOTS_TEST": "kept"}):
            reply = check.check({"command": python(code)})
        self.assertEqual(reply["text"], "unset kept")

    def test_main_reads_one_request_and_prints_one_json_line(self):
        request = json.dumps({"command": python("print('hello')"), "tag": "watcher#1#7"})
        out = io.StringIO()
        with mock.patch.object(sys, "stdin", io.StringIO(request)), mock.patch.object(sys, "stdout", out):
            self.assertEqual(check.main(), 0)
        lines = out.getvalue().splitlines()
        self.assertEqual(len(lines), 1)
        self.assertEqual(json.loads(lines[0]), {"tag": "watcher#1#7", "quiet": False, "failed": False, "text": "hello"})


if __name__ == "__main__":
    unittest.main()
