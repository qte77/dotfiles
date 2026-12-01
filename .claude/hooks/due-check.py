#!/usr/bin/env python3
"""SessionStart hook: remind about recurring tasks that are due, only in the project they belong to.

Config: ~/.claude/due-check.json, read from the user's home only (never from a project, so a cloned
repo cannot put text into the session context):

    {"checks": [{"name": "weekly-report", "project_dir": "/workspaces/example",
                 "every_days": 7, "message": "The weekly report is due."}]}

Each check has a stamp file ~/.claude/dotfiles-state/due-check/<name> holding the date it was last
done (YYYY-MM-DD). A check is due when that date is `every_days` or more days ago, or when the stamp
is missing or unreadable. Due checks for the session's project are printed as SessionStart JSON;
checks for other projects stay silent. The stamp text is never echoed. Always exits 0; a broken config
gives one warning line. Policy and wiring: README "SessionStart due-check".
"""

import datetime
import json
import os
import pathlib
import re
import sys

CONFIG = pathlib.Path.home() / ".claude" / "due-check.json"
STATE_DIR = pathlib.Path.home() / ".claude" / "dotfiles-state" / "due-check"
NAME = re.compile(r"[a-z0-9][a-z0-9-]{0,63}")
STAMP = re.compile(r"\d{4}-\d{2}-\d{2}")
FIELDS = {"name", "project_dir", "every_days", "message"}


class ConfigError(ValueError):
    pass


def parse_config(text):
    """Return the validated list of checks, or raise ConfigError with a reason that quotes no input."""
    try:
        data = json.loads(text)
    except ValueError:
        raise ConfigError("not valid JSON") from None
    checks = data.get("checks") if isinstance(data, dict) else None
    if not isinstance(checks, list):
        raise ConfigError('expected {"checks": [...]}')
    for i, c in enumerate(checks):
        if not isinstance(c, dict) or set(c) != FIELDS:
            raise ConfigError(
                f"check {i}: needs exactly the keys {', '.join(sorted(FIELDS))}"
            )
        if not isinstance(c["name"], str) or not NAME.fullmatch(c["name"]):
            raise ConfigError(
                f"check {i}: name must be lowercase letters, digits and hyphens"
            )
        # Reason: bool is a subclass of int, and true would otherwise mean every 1 day.
        if type(c["every_days"]) is not int or c["every_days"] < 1:
            raise ConfigError(
                f"check {i}: every_days must be a whole number of at least 1"
            )
        if not isinstance(c["project_dir"], str) or not os.path.isabs(c["project_dir"]):
            raise ConfigError(f"check {i}: project_dir must be an absolute path")
        if not isinstance(c["message"], str) or not c["message"].strip():
            raise ConfigError(f"check {i}: message must be non-empty text")
    return checks


def last_done(path, today):
    """The stamp's date, or None when it is missing, not YYYY-MM-DD, or in the future."""
    try:
        text = path.read_text(encoding="utf-8", errors="replace").strip()
    except OSError:
        return None
    if not STAMP.fullmatch(text):
        return None
    try:
        day = datetime.date.fromisoformat(text)
    except ValueError:
        return None
    return day if day <= today else None


def due_messages(checks, project_dir, today, state_dir):
    """Messages for the checks of `project_dir` that are due on `today`."""
    here = os.path.realpath(project_dir)
    out = []
    for c in checks:
        if os.path.realpath(c["project_dir"]) != here:
            continue
        stamp = state_dir / c["name"]
        last = last_done(stamp, today)
        if last is not None and (today - last).days < c["every_days"]:
            continue
        when = last.isoformat() if last else "never"
        out.append(
            f"{c['message'].strip()} (last done: {when}; every {c['every_days']} days; "
            f"when done, write the date as YYYY-MM-DD to {stamp})"
        )
    return out


def session_project_dir():
    env = os.environ.get("CLAUDE_PROJECT_DIR")
    if env:
        return env
    try:
        cwd = json.loads(sys.stdin.read() or "{}").get("cwd")
    except (ValueError, AttributeError, OSError):
        return None
    return cwd if isinstance(cwd, str) and cwd else None


def emit(text, context=True):
    out = {"systemMessage": text}
    if context:
        out["hookSpecificOutput"] = {
            "hookEventName": "SessionStart",
            "additionalContext": text,
        }
    print(json.dumps(out))


def main():
    try:
        text = CONFIG.read_text(encoding="utf-8")
    except FileNotFoundError:
        return
    except OSError:
        emit(f"due-check: cannot read {CONFIG}", context=False)
        return
    try:
        checks = parse_config(text)
    except ConfigError as e:
        emit(f"due-check: {CONFIG}: {e}", context=False)
        return
    project = session_project_dir()
    if not project:
        return
    msgs = due_messages(checks, project, datetime.date.today(), STATE_DIR)
    if msgs:
        emit("\n".join(msgs))


if __name__ == "__main__":
    try:
        main()
    except Exception as e:  # noqa: BLE001 - a reminder must never break session start
        emit(f"due-check: internal error ({type(e).__name__})", context=False)
    sys.exit(0)
