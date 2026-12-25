"""Where an agent can work on a card: the project folders on this computer, and the GitHub projects of the
account that the GitHub CLI (`gh`) is signed in to. `gh` keeps that sign-in; its token is never read here."""
import json
import os
from pathlib import Path
import re
import subprocess

REPO = re.compile(r"[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9._-]+")
REMOTE = re.compile(r"(?:https?://(?:[^/@]*@)?(?:www\.)?|ssh://git@|git@)github\.com[:/]"
                    r"([A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9._-]+?)(?:\.git)?/?", re.IGNORECASE)
ORIGIN = re.compile(r'\[remote "origin"\][^\[]*?\burl\s*=\s*(\S+)')
ABOUT_MAX = 90


class PlaceError(Exception):
    """What went wrong, worded for the user."""


def slug(url):
    """"owner/name" of a GitHub remote; "" for any other address."""
    found = REMOTE.fullmatch(url.strip())
    return found.group(1) if found else ""


def roots(given):
    """The folders projects are kept in: `roots` of config.json, else `GitHub` under the home folder and on the
    system drive, those that exist."""
    named = [Path(r).expanduser() for r in given if isinstance(r, str) and r] if isinstance(given, list) else []
    if not named:
        named = [Path.home() / "GitHub"]
        if os.environ.get("SystemDrive"):
            named.append(Path(os.environ["SystemDrive"] + "\\") / "GitHub")
    return list({r.resolve(): r for r in named if r.is_dir()}.values())


def children(folder):
    try:
        with os.scandir(folder) as entries:
            return [Path(e.path) for e in entries if e.is_dir() and e.name[0] not in "._"]
    except OSError:
        return []


def is_clone(folder):
    return (folder / ".git").exists()


def origin(folder):
    """The GitHub project a clone came from, read from its own config: a scan cannot start git for each one."""
    try:
        found = ORIGIN.search((folder / ".git/config").read_text(encoding="utf-8", errors="replace"))
    except OSError:
        return ""
    return slug(found.group(1)) if found else ""


def touched(folder):
    """When a clone last got a commit or changed branch; for another folder, when an entry of it changed."""
    for path in (folder / ".git/logs/HEAD", folder):
        try:
            return path.stat().st_mtime
        except OSError:
            pass
    return 0


def folders(under):
    """The project folders under the roots, the one worked in last first. A folder that holds clones is a group
    (`GitHub/work/…`): its own folders are the projects."""
    found = []
    for root in under:
        for top in children(root):
            inner = [] if is_clone(top) else children(top)
            found += [(root, f) for f in (inner if any(map(is_clone, inner)) else [top])]
    found.sort(key=lambda pair: touched(pair[1]), reverse=True)
    return [{"path": f.as_posix(), "name": f.relative_to(root).as_posix(), "repo": origin(f)} for root, f in found]


def project_of(folder):
    """The GitHub project `folder` is part of, wherever in the clone it is; "" when it is none."""
    if not folder:
        return ""
    try:
        done = subprocess.run(["git", "-C", str(Path(folder).expanduser()), "remote", "get-url", "origin"],
                              capture_output=True, stdin=subprocess.DEVNULL, encoding="utf-8", errors="replace", timeout=10)
    except (OSError, subprocess.TimeoutExpired):
        return ""
    return slug(done.stdout) if done.returncode == 0 else ""


def gh(args, timeout=None):
    try:
        done = subprocess.run(["gh", *args], capture_output=True, stdin=subprocess.DEVNULL, encoding="utf-8", errors="replace",
                              timeout=timeout, env=dict(os.environ, GH_PROMPT_DISABLED="1", GIT_TERMINAL_PROMPT="0"))
    except FileNotFoundError:
        raise PlaceError("The GitHub CLI (gh) is not installed: get it from https://cli.github.com, then run `gh auth login`.")
    except subprocess.TimeoutExpired:
        raise PlaceError("GitHub did not answer in time.")
    if done.returncode == 4:
        raise PlaceError("Not signed in to GitHub: run `gh auth login` in a terminal.")
    if done.returncode:
        raise PlaceError("GitHub: " + (" ".join(done.stderr.split())[-240:] or f"gh ended with {done.returncode}"))
    return done.stdout


def projects():
    """The GitHub projects the account can push to or read as a member, the one pushed to last first."""
    lines = gh(["api", "user/repos?sort=pushed&per_page=100", "--paginate", "--jq",
                ".[] | select(.archived | not) | {name: .full_name, about: .description, private}"], 45).splitlines()
    rows = [json.loads(line) for line in lines if line.strip()]
    return [{"name": r["name"], "about": " ".join((r["about"] or "").split())[:ABOUT_MAX], "private": r["private"]} for r in rows]


def clone(repo, folder):
    """Clones the project and returns its folder; one that already is its clone is taken as it is."""
    if not isinstance(repo, str) or not REPO.fullmatch(repo):
        raise PlaceError("A GitHub project is named owner/name.")
    target = Path(folder).expanduser()
    if not target.is_absolute():
        raise PlaceError("Name the whole path of the folder to clone into.")
    if target.exists() and (not target.is_dir() or any(target.iterdir())):
        if origin(target).lower() == repo.lower():
            return target.as_posix()
        raise PlaceError(f"{target.as_posix()} already has something else in it; name a new folder.")
    target.parent.mkdir(parents=True, exist_ok=True)
    # No timeout of its own: a kill here would leave git running behind it. Tern's bounds the whole run.
    gh(["repo", "clone", repo, str(target)])
    return target.as_posix()
