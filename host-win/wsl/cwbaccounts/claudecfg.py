"""First-run state in a Claude config dir's `.claude.json`.

A fresh config dir opens on the theme picker, and a folder the account has
not trusted opens on the trust question. Either one would leave a moved
session waiting for a person at the PC. Tested on 2.1.357 in a throwaway dir:
with `hasCompletedOnboarding` and a theme set, `claude --resume <abs path>`
from another dir starts straight at the prompt and its registry record keeps
the resumed session id.

Only these keys are added, and only when missing. Nothing else in the file is
read or changed (it also holds the account's identity after sign-in).
"""

from __future__ import annotations

import os

from . import util
from .config import Account

ONBOARDING = {"hasCompletedOnboarding": True, "theme": "dark"}


def state_file(acct: Account) -> str | None:
    if not acct.native:
        return None
    if acct.is_default_dir:
        return os.path.expanduser("~/.claude.json")
    return os.path.join(acct.config_dir, ".claude.json")


def _update(path: str, fn) -> bool:
    """The CLI writes this file all the time: merge our keys in and re-check
    the file right before the rename, so none of its writes are lost."""
    return util.merge_update_json(path, fn)


def mark_onboarded(acct: Account) -> bool:
    """For a dir this helper made. True if anything was added."""
    path = state_file(acct)
    if not path or acct.is_default_dir:
        return False

    def fn(d):
        changed = False
        for k, v in ONBOARDING.items():
            if k not in d:
                d[k] = v
                changed = True
        return changed
    return _update(path, fn)


def trusted(acct: Account, cwd: str) -> bool:
    path = state_file(acct)
    if not path:
        return False
    data = util.read_json(path, {})
    projects = data.get("projects") if isinstance(data, dict) else None
    if not isinstance(projects, dict):
        return False
    p = os.path.abspath(cwd)
    while True:
        entry = projects.get(p)
        if isinstance(entry, dict) and entry.get("hasTrustDialogAccepted") is True:
            return True
        parent = os.path.dirname(p)
        if parent == p:
            return False
        p = parent


def carry_trust(source: Account, target: Account, cwd: str) -> str | None:
    """If the source account trusted this folder, record the same answer for
    the target account. Never grants trust the person did not give."""
    if not target.native or trusted(target, cwd):
        return None
    if not trusted(source, cwd):
        return "the folder is not trusted on the old account; the new session may ask"
    path = state_file(target)

    def fn(d):
        projects = d.setdefault("projects", {})
        if not isinstance(projects, dict):
            return False
        entry = projects.setdefault(os.path.abspath(cwd), {})
        if not isinstance(entry, dict):
            return False
        entry["hasTrustDialogAccepted"] = True
        return True
    _update(path, fn)
    return None
