"""Where an agent can work: the scan of the project folders, and what is asked of the GitHub CLI. `gh` is never
started: `subprocess.run` is answered here."""
import json
import os
import pathlib
import subprocess
import sys
import unittest
from unittest import mock

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[1]))
import places
from fake_jira import DataDirCase
from places import PlaceError


def ended(code=0, out="", err=""):
    return lambda args, **_: subprocess.CompletedProcess(args, code, out, err)


class PlacesTests(DataDirCase):
    def clone(self, name, url=None, at=0):
        folder = self.data / name
        (folder / ".git/logs").mkdir(parents=True)
        (folder / ".git/config").write_text("[core]\n\tbare = false\n" + (f'[remote "origin"]\n\tfetch = +x\n\turl = {url}\n' if url else ""),
                                            encoding="utf-8")
        head = folder / ".git/logs/HEAD"
        head.write_text("", encoding="utf-8")
        os.utime(head, (at, at))
        return folder

    def test_only_github_addresses_name_a_github_project(self):
        for url in ("https://github.com/acme/thermo.stat.git", "https://github.com/acme/thermo.stat", "git@github.com:acme/thermo.stat.git",
                    "ssh://git@github.com/acme/thermo.stat.git", "https://sam:secret@github.com/acme/thermo.stat.git\n"):
            self.assertEqual(places.slug(url), "acme/thermo.stat", url)
        for url in ("https://gitlab.com/acme/x.git", "https://notgithub.com/acme/x", "https://example.com/github.com/acme/x", "C:/repos/x", ""):
            self.assertEqual(places.slug(url), "", url)

    def test_folders_are_the_projects_and_those_in_a_group_of_clones_last_worked_in_first(self):
        self.clone("root/single", "https://github.com/acme/single.git", at=100)
        self.clone("root/work/clock", "git@github.com:acme/clock.git", at=300)
        self.clone("root/work/local", at=200)
        (self.data / "root/work/drawings").mkdir()
        (self.data / "root/arm/firmware").mkdir(parents=True)
        (self.data / "root/.cache").mkdir()
        os.utime(self.data / "root/work/drawings", (50, 50))
        os.utime(self.data / "root/arm", (40, 40))
        found = places.folders([self.data / "root"])
        self.assertEqual([(f["name"], f["repo"]) for f in found],
                         [("work/clock", "acme/clock"), ("work/local", ""), ("single", "acme/single"), ("work/drawings", ""), ("arm", "")])
        self.assertEqual(found[0]["path"], (self.data / "root/work/clock").as_posix())

    def test_configured_roots_replace_the_usual_ones_and_missing_ones_are_left_out(self):
        self.assertEqual(places.roots([str(self.data), str(self.data / "gone"), 7]), [self.data])
        with mock.patch.object(pathlib.Path, "home", lambda: self.data), mock.patch.dict(os.environ, {"SystemDrive": ""}):
            self.assertEqual(places.roots(None), [])
            (self.data / "GitHub").mkdir()
            self.assertEqual(places.roots(None), [self.data / "GitHub"])

    def test_projects_reads_every_page_and_a_missing_description(self):
        lines = [{"name": "acme/clock", "about": "Line one\nline two", "private": True}, {"name": "acme/lamp", "about": None, "private": False}]
        with mock.patch.object(subprocess, "run", ended(out="\n".join(map(json.dumps, lines)) + "\n")):
            self.assertEqual(places.projects(), [{"name": "acme/clock", "about": "Line one line two", "private": True},
                                                 {"name": "acme/lamp", "about": "", "private": False}])

    def test_a_github_that_cannot_be_read_says_what_to_do(self):
        for answer, words in ((ended(4), "gh auth login"), (ended(1, err="HTTP 502"), "HTTP 502"),
                              (mock.Mock(side_effect=FileNotFoundError), "not installed"),
                              (mock.Mock(side_effect=subprocess.TimeoutExpired("gh", 45)), "in time")):
            with mock.patch.object(subprocess, "run", answer), self.assertRaisesRegex(PlaceError, words):
                places.projects()

    def test_clone_goes_into_a_new_folder_and_never_over_something_else(self):
        run = mock.Mock(side_effect=ended())
        with mock.patch.object(subprocess, "run", run):
            target = self.data / "acme/clock"
            self.assertEqual(places.clone("acme/clock", str(target)), target.as_posix())
            self.assertEqual(run.call_args.args[0], ["gh", "repo", "clone", "acme/clock", str(target)])
            self.assertTrue(target.parent.is_dir())
            run.reset_mock()
            here = self.clone("here", "https://github.com/Acme/Clock.git")
            self.assertEqual(places.clone("acme/clock", str(here)), here.as_posix())
            for repo, folder, words in (("acme/lamp", str(here), "something else"), ("--upload-pack=x", str(target), "owner/name"),
                                        ("acme/clock", "clock", "whole path")):
                with self.assertRaisesRegex(PlaceError, words):
                    places.clone(repo, folder)
            run.assert_not_called()


if __name__ == "__main__":
    unittest.main()
