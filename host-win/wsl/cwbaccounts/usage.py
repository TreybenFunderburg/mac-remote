"""Where usage and sign-in state come from. Nothing here reads a token.

- Claude usage: `ccpool list --json` (the broker's cached dashboard data). Only
  id, status, plan, windows, checkedAt, setup-token readiness and presence
  person ids are kept; the email and label in that JSON are dropped at once.
- Claude sign-in per native config dir: `claude auth status --json`, keeping
  only loggedIn, authMethod, subscriptionType and loginExpiresAt.
- Claude usage from the PC (fallback for a stale tracker): the
  `rate_limit_event` that `claude -p --output-format stream-json` prints for
  a tiny probe run under the account's own config dir (see
  `parse_probe_stream`). Only utilization, reset time and status are kept.
- Codex sign-in: the exit code of `codex login status` (its output is ignored).
- Codex usage: the newest `token_count` event in the shared rollout files,
  attributed to an account by the session's `creator_account_id`.
"""

from __future__ import annotations

import glob
import hashlib
import json
import os
import re
import subprocess
import time

from . import util
from .config import Account, Config
from .registry import rollout_meta, tail_lines

KEEP_WINDOW = ("key", "label", "pct", "resetsAt")


def email_hash(email) -> str | None:
    """A short one-way tag, so two sources can be compared without keeping
    or sending the address itself."""
    if not isinstance(email, str) or "@" not in email:
        return None
    return hashlib.sha256(email.strip().lower().encode()).hexdigest()[:16]


def _run(argv: list[str], env_changes: dict | None = None, timeout: float = 30) -> subprocess.CompletedProcess:
    env = os.environ.copy()
    for k, v in (env_changes or {}).items():
        if v is None:
            env.pop(k, None)
        else:
            env[k] = v
    return subprocess.run(argv, env=env, stdin=subprocess.DEVNULL, capture_output=True, timeout=timeout, text=True)


def _person_id(cfg: Config) -> str | None:
    ident = util.read_json(util.expand(cfg.data["poolIdentity"]) or "", {}) or {}
    pid = ident.get("personId")
    return pid.lower() if isinstance(pid, str) else None


def fetch_pool(cfg: Config, emails_out: dict | None = None) -> dict:
    """{poolId: {...}} from ccpool, or {"_error": "..."}. The result holds no
    email; `emails_out`, if given, gets poolId -> email for the sign-in
    prefill and is kept in memory only by the caller."""
    try:
        r = _run([cfg.bin("ccpool"), "list", "--json"], timeout=45)
    except (OSError, subprocess.TimeoutExpired) as e:
        return {"_error": f"ccpool did not answer ({type(e).__name__})"}
    if r.returncode != 0:
        return {"_error": f"ccpool list failed (exit {r.returncode})"}
    try:
        snap = json.loads(r.stdout)
    except ValueError:
        return {"_error": "ccpool returned something that is not JSON"}
    me = _person_id(cfg)
    out: dict = {"_fetchedAt": util.parse_iso(snap.get("fetchedAt")) or util.now()}
    for a in snap.get("accounts") or []:
        if not isinstance(a, dict) or not isinstance(a.get("id"), str):
            continue
        others = set()
        for group in ("presence", "currentUsers"):
            for p in a.get(group) or []:
                if isinstance(p, dict):
                    who = str(p.get("personId") or "").lower()
                    if who and who != me:
                        others.add(who)
        auth = a.get("auth") if isinstance(a.get("auth"), dict) else None
        out[a["id"]] = {
            "status": a.get("status") if a.get("status") in ("ok", "reauth", "stale", "pending") else "pending",
            "plan": a.get("plan") if isinstance(a.get("plan"), str) else None,
            "windows": [{k: w.get(k) for k in KEEP_WINDOW} for w in a.get("windows") or []
                        if isinstance(w, dict) and isinstance(w.get("pct"), (int, float))],
            "checkedAt": util.parse_iso(a.get("checkedAt")),
            "setupTokenReady": bool(auth and auth.get("kind") == "setup-token" and auth.get("ready") is True),
            "othersUsing": len(others),
            "emailHash": email_hash(a.get("email")),
        }
        if emails_out is not None and isinstance(a.get("email"), str):
            emails_out[a["id"]] = a["email"]
    return out


def claude_auth_status(cfg: Config, acct: Account) -> dict:
    if not acct.native:
        return {"signedIn": None}
    if not os.path.isdir(acct.config_dir):
        return {"signedIn": False, "reason": "no config dir yet"}
    try:
        r = _run([cfg.bin("claude"), "auth", "status", "--json"], acct.env(), timeout=30)
    except (OSError, subprocess.TimeoutExpired) as e:
        return {"signedIn": None, "reason": f"status check failed ({type(e).__name__})"}
    try:
        d = json.loads(r.stdout or "{}")
    except ValueError:
        return {"signedIn": None, "reason": "status check returned no JSON"}
    return {
        "signedIn": bool(d.get("loggedIn")),
        "authMethod": d.get("authMethod") if isinstance(d.get("authMethod"), str) else None,
        "subscription": d.get("subscriptionType") if isinstance(d.get("subscriptionType"), str) else None,
        "loginExpiresAt": util.parse_iso(d.get("loginExpiresAt")),
        "emailHash": email_hash(d.get("email")),   # same field ccpool matches on
    }


def codex_login_status(cfg: Config, acct: Account) -> dict:
    if not acct.home or not os.path.isdir(acct.home):
        return {"signedIn": False, "reason": "no Codex home yet"}
    try:
        r = _run([cfg.bin("codex"), "login", "status"], {"CODEX_HOME": acct.home}, timeout=30)
    except (OSError, subprocess.TimeoutExpired) as e:
        return {"signedIn": None, "reason": f"status check failed ({type(e).__name__})"}
    return {"signedIn": r.returncode == 0}


def _window_key(minutes) -> str:
    try:
        m = float(minutes)
    except (TypeError, ValueError):
        return "window"
    if m <= 360:
        return "5h"
    if m <= 1440:
        return "day"
    return "week"


def _codex_windows(rl: dict) -> list[dict]:
    out = []
    for slot in ("primary", "secondary"):
        w = rl.get(slot)
        if not isinstance(w, dict) or not isinstance(w.get("used_percent"), (int, float)):
            continue
        key = _window_key(w.get("window_minutes"))
        out.append({"key": key, "label": {"5h": "5-hour", "week": "Weekly", "day": "Daily"}.get(key, key),
                    "pct": max(0.0, min(100.0, float(w["used_percent"]))),
                    "resetsAt": util.iso(util.parse_iso(w.get("resets_at")))})
    return out


_CREATORS: dict[str, str | None] = {}   # rollout path -> creator id (the first line never changes)


def _creator(path: str) -> str | None:
    if path not in _CREATORS:
        if len(_CREATORS) > 5000:
            _CREATORS.clear()
        _CREATORS[path] = rollout_meta(path).get("creator")
    return _CREATORS[path]


def codex_usage(cfg: Config, state: dict, live=(), days: int = 7, max_files: int = 400) -> dict:
    """{account_id: {"windows": [...], "at": ts, "limitReached": bool}}.

    A token_count line reports the limits of the account that ran the thread
    when the line was written, which is not always the account that created
    it (a thread moved to another account keeps its creator id). So each line
    goes to: the live process holding the rollout, if it started before the
    line; else the account that ran the thread at that time
    (state["codexThreadOwner"]); else the account of its creator id
    (state["codexAccountIds"]). The newest line per account wins. Only
    rollouts from the last `days` days are read, newest first.
    """
    root = os.path.join(util.expand(cfg.section("codex")["sharedHome"]), "sessions")
    cutoff = time.time() - days * 86400
    files = []
    for path in glob.glob(os.path.join(glob.escape(root), "*", "*", "*", "rollout-*.jsonl")):
        try:
            mt = os.stat(path).st_mtime
        except OSError:
            continue
        if mt >= cutoff:
            files.append((mt, path))
    files.sort(reverse=True)
    live_by_thread = {}
    for s in live or ():
        if getattr(s, "account", None) is not None:
            live_by_thread[s.thread_id] = (s.account.id, util.proc_start_epoch(s.pid))
    owners = state.get("codexThreadOwner") or {}
    by_creator = {v: k for k, v in (state.get("codexAccountIds") or {}).items()}
    known = {a.id for a in cfg.accounts["codex"]}
    out: dict = {}
    for _, path in files[:max_files]:
        if len(out) >= len(known) and known:
            break
        m = re.findall(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}", os.path.basename(path))
        thread = m[-1] if m else None
        creator = _creator(path)
        hist = owners.get(thread) or [] if thread else []
        live_owner = live_by_thread.get(thread)

        def owner_at(ts):
            if live_owner and live_owner[1] and ts is not None and ts >= live_owner[1] - 5:
                return live_owner[0]
            for h in reversed(hist):
                if ts is not None and ts >= float(h.get("since") or 0) - 5:
                    return h.get("account")
            return by_creator.get(creator) if creator else None

        for line in reversed(tail_lines(path, 128 * 1024)):
            try:
                d = json.loads(line)
            except ValueError:
                continue
            p = d.get("payload") or {}
            if not (isinstance(p, dict) and p.get("type") == "token_count" and isinstance(p.get("rate_limits"), dict)):
                continue
            ts = util.parse_iso(d.get("timestamp"))
            acct = owner_at(ts)
            if not acct or acct in out:
                # Older lines in this file may still belong to an earlier owner.
                if acct and all(h.get("account") in out for h in hist) and (not live_owner or live_owner[0] in out):
                    break
                continue
            rl = p["rate_limits"]
            out[acct] = {"windows": _codex_windows(rl), "at": ts,
                         "limitReached": bool(rl.get("rate_limit_reached_type"))}
    return out


# `rate_limit_event.rate_limit_info.unifiedWindows` keys -> our window keys.
# Only windows at or past a warning level are listed there; a window that is
# missing is under its warning level (no number).
PC_WINDOW_KEYS = {"five_hour": "5h", "seven_day": "week"}
PC_WINDOW_LABELS = {"5h": "5-hour", "week": "Weekly"}


def parse_probe_stream(text: str) -> dict:
    """From the stream-json output of a probe: {"ok": bool, "rate": {...} or
    None}. rate = {"windows": [{key, label, pct, resetsAt}], "status": str,
    "under": [keys reported as under their warning level]}. Nothing else
    from the stream is kept."""
    ok = False
    rate = None
    for line in (text or "").splitlines():
        line = line.strip()
        if not line.startswith("{"):
            continue
        try:
            d = json.loads(line)
        except ValueError:
            continue
        if not isinstance(d, dict):
            continue
        if d.get("type") == "result":
            ok = d.get("subtype") == "success" and not d.get("is_error")
        elif d.get("type") == "rate_limit_event" and isinstance(d.get("rate_limit_info"), dict):
            info = d["rate_limit_info"]
            uw = info.get("unifiedWindows") if isinstance(info.get("unifiedWindows"), dict) else {}
            windows = []
            for name, key in PC_WINDOW_KEYS.items():
                w = uw.get(name)
                if not isinstance(w, dict) or not isinstance(w.get("utilization"), (int, float)):
                    continue
                reset = w.get("resetsAt")
                windows.append({"key": key, "label": PC_WINDOW_LABELS[key],
                                "pct": round(max(0.0, min(100.0, float(w["utilization"]) * 100)), 1),
                                "resetsAt": util.iso(float(reset)) if isinstance(reset, (int, float)) else
                                util.iso(util.parse_iso(reset))})
            status = info.get("status") if isinstance(info.get("status"), str) else None
            rate = {"windows": windows, "status": status,
                    "under": [k for k in PC_WINDOW_KEYS.values() if k not in {w["key"] for w in windows}]}
    return {"ok": ok, "rate": rate}


def merge_windows(tracker: list, tracker_at: float | None, pc: dict | None) -> tuple[list, str | None, float | None]:
    """Per window, the fresher reading wins. Returns (windows, usageFrom,
    usageAt): each window carries "from" (pc | tracker) and "at"; usageFrom
    is pc, tracker or mixed. A PC reading that has no number for a window
    (under its warning level) keeps the tracker's number for it."""
    by_key: dict = {}
    for w in tracker or []:
        by_key[w.get("key")] = {**w, "from": "tracker", "at": tracker_at}
    pc_at = pc.get("at") if pc else None
    for w in (pc or {}).get("windows") or []:
        old = by_key.get(w.get("key"))
        if old is None or (pc_at or 0) >= (old.get("at") or 0):
            by_key[w.get("key")] = {**w, "from": "pc", "at": pc_at}
    order = {"5h": 0, "day": 1, "week": 2}
    out = sorted(by_key.values(), key=lambda w: order.get(w.get("key"), 9))
    froms = {w["from"] for w in out}
    if not out:
        return [], ("pc" if pc_at else None), pc_at
    src = froms.pop() if len(froms) == 1 else "mixed"
    ats = [w["at"] for w in out if w.get("at")]
    return out, src, (min(ats) if ats else None)
