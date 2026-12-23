"""Live Claude and Codex sessions on this machine.

Claude: every running CLI writes `<root>/sessions/<pid>.json`. A record is
live only when field 22 of /proc/<pid>/stat equals its `procStart`. The
`peerToken` field is dropped on read, and the `.key` files next to the records
are never opened.

Codex: no registry. A live interactive `codex` process is found in /proc; its
thread is the rollout file it holds open, and busy/idle is whichever of
`task_started` / `task_complete` came last in that file.
"""

from __future__ import annotations

import glob
import json
import os
import re
from dataclasses import dataclass, field

from . import util
from .config import Account, Config

LIMIT_TEXT = re.compile(
    r"you've hit your (?:session |weekly |usage |opus |fable |)limit|usage limit reached|hit your usage limit",
    re.I,
)
UUID_RE = re.compile(r"([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})", re.I)
TAIL_BYTES = 256 * 1024
# Statuses a session can be moved in without cutting a turn. `waiting` = a
# permission prompt or a question: the turn is parked on the person, and the
# continue prompt asks Claude to ask again after the move.
IDLE_STATUSES = ("idle", "waiting")
DROP_FIELDS = ("peerToken",)


@dataclass
class ClaudeSession:
    pid: int
    proc_start: str | None
    session_id: str
    name: str
    cwd: str
    status: str
    waiting_for: str | None
    kind: str | None
    tmux: str | None
    bridge: str | None
    root: str
    account: Account | None
    record_path: str
    status_since: float | None = None
    started_at: float | None = None

    @property
    def idle(self) -> bool:
        return self.status in IDLE_STATUSES

    def alive(self) -> bool:
        return util.proc_alive(self.pid, self.proc_start)

    def public(self) -> dict:
        return {
            "sessionId": self.session_id,
            "name": self.name,
            "status": self.status,
            "account": self.account.id if self.account else None,
        }


def _read_record(path: str) -> dict | None:
    rec = util.read_json(path)
    if not isinstance(rec, dict):
        return None
    for k in DROP_FIELDS:
        rec.pop(k, None)
    return rec


def scan_claude(cfg: Config, extra_roots: list[str] | None = None) -> list[ClaudeSession]:
    roots = list(cfg.claude_roots())
    for r in extra_roots or []:
        roots.append((r, None))
    seen_roots = set()
    out: list[ClaudeSession] = []
    for root, account in roots:
        real = os.path.realpath(root)
        if real in seen_roots:
            continue
        seen_roots.add(real)
        sdir = os.path.join(root, "sessions")
        try:
            names = os.listdir(sdir)
        except OSError:
            continue
        for n in names:
            # Only <pid>.json; never <pid>.<hash>.key.
            if not re.fullmatch(r"\d+\.json", n):
                continue
            path = os.path.join(sdir, n)
            rec = _read_record(path)
            if not rec:
                continue
            try:
                pid = int(rec.get("pid") or n.split(".")[0])
            except (TypeError, ValueError):
                continue
            ps = rec.get("procStart")
            ps = None if ps is None else str(ps)
            if not util.proc_alive(pid, ps) or ps is None:
                continue
            sid = rec.get("sessionId")
            if not isinstance(sid, str) or not sid:
                continue
            out.append(ClaudeSession(
                pid=pid, proc_start=ps, session_id=sid,
                name=str(rec.get("name") or sid[:8])[:80],
                cwd=str(rec.get("cwd") or util.proc_cwd(pid) or "/"),
                status=str(rec.get("status") or "unknown"),
                waiting_for=rec.get("waitingFor"),
                kind=rec.get("kind"), tmux=rec.get("tmux"),
                bridge=rec.get("bridgeSessionId"),
                root=root, account=account, record_path=path,
                status_since=util.parse_iso(rec.get("statusUpdatedAt")),
                started_at=util.parse_iso(rec.get("startedAt")),
            ))
    return out


def find_transcript(cfg: Config, session_id: str, extra_roots: list[str] | None = None) -> str | None:
    """`<root>/projects/*/<sessionId>.jsonl` across every root (a resumed
    session keeps writing to the file it was resumed from, which can sit in
    another account's root). Newest file wins."""
    if not UUID_RE.fullmatch(session_id):
        return None
    hits = []
    roots = [r for r, _ in cfg.claude_roots()] + list(extra_roots or [])
    for root in dict.fromkeys(roots):
        hits.extend(glob.glob(os.path.join(glob.escape(root), "projects", "*", f"{session_id}.jsonl")))
    if not hits:
        return None
    return max(hits, key=lambda p: os.stat(p).st_mtime)


def tail_lines(path: str, nbytes: int = TAIL_BYTES) -> list[str]:
    try:
        with open(path, "rb") as f:
            f.seek(0, os.SEEK_END)
            size = f.tell()
            start = max(0, size - nbytes)
            f.seek(start)
            data = f.read()
    except OSError:
        return []
    lines = data.split(b"\n")
    if start > 0 and lines:
        lines = lines[1:]
    return [l.decode(errors="replace") for l in lines if l.strip()]


@dataclass
class TranscriptFacts:
    model: str | None = None
    permission_mode: str | None = None
    limit_error_at: float | None = None
    ended_on_limit: bool = False
    pending_tool: str | None = None


def _text_of(msg) -> str:
    if not isinstance(msg, dict):
        return ""
    c = msg.get("content")
    if isinstance(c, str):
        return c
    if isinstance(c, list):
        return " ".join(x.get("text", "") for x in c if isinstance(x, dict) and x.get("type") == "text")
    return ""


def transcript_facts(path: str | None, nbytes: int = TAIL_BYTES) -> TranscriptFacts:
    f = TranscriptFacts()
    if not path:
        return f
    last_kind = None
    open_tools: dict[str, str] = {}
    for line in tail_lines(path, nbytes):
        try:
            d = json.loads(line)
        except ValueError:
            continue
        t = d.get("type")
        if t == "permission-mode" and isinstance(d.get("permissionMode"), str):
            f.permission_mode = d["permissionMode"]
        if t == "user" and isinstance(d.get("permissionMode"), str):
            f.permission_mode = d["permissionMode"]
        msg = d.get("message")
        if t == "assistant" and isinstance(msg, dict):
            m = msg.get("model")
            if isinstance(m, str) and m and not m.startswith("<"):
                f.model = m
            if d.get("isApiErrorMessage") or d.get("error"):
                if LIMIT_TEXT.search(_text_of(msg)) or str(d.get("error") or "").startswith("rate_limit"):
                    f.limit_error_at = util.parse_iso(d.get("timestamp")) or util.now()
                    last_kind = "limit"
                    continue
            c = msg.get("content")
            if isinstance(c, list):
                for x in c:
                    if isinstance(x, dict) and x.get("type") == "tool_use" and x.get("id"):
                        open_tools[x["id"]] = str(x.get("name") or "tool")
        if t == "user" and isinstance(msg, dict) and isinstance(msg.get("content"), list):
            for x in msg["content"]:
                if isinstance(x, dict) and x.get("type") == "tool_result":
                    open_tools.pop(x.get("tool_use_id"), None)
        if t in ("user", "assistant"):
            last_kind = t
    f.ended_on_limit = last_kind == "limit"
    if open_tools:
        f.pending_tool = list(open_tools.values())[-1]
    return f


# ---- arguments carried over a move ------------------------------------

# Flags that take a value, and flags that don't. Anything else on the old
# command line (an old prompt, --resume, --continue, -p) is dropped.
CLAUDE_VALUE_FLAGS = {"--model", "--permission-mode", "--add-dir", "--settings", "--setting-sources",
                      "--agent", "--mcp-config", "--append-system-prompt", "--plugin-dir",
                      "--allowedTools", "--allowed-tools", "--disallowedTools", "--disallowed-tools"}
CLAUDE_BOOL_FLAGS = {"--dangerously-skip-permissions", "--verbose", "--strict-mcp-config", "--ide", "--chrome",
                     "--no-chrome"}
CLAUDE_NAME_FLAGS = {"-n", "--name"}


def claude_carried_args(argv: list[str]) -> tuple[list[str], dict]:
    """(flags to carry, facts) from an old Claude command line."""
    carried: list[str] = []
    facts: dict = {}
    i = 1
    # A node launcher puts the script first.
    while i < len(argv):
        a = argv[i]
        key, eq, val = a.partition("=")
        if key in CLAUDE_VALUE_FLAGS:
            if eq:
                v = val
            elif i + 1 < len(argv):
                v = argv[i + 1]
                i += 1
            else:
                break
            # --add-dir can take several values; keep each as its own flag.
            carried += [key, v]
            if key == "--model":
                facts["model"] = v
            if key == "--permission-mode":
                facts["permissionMode"] = v
        elif key in CLAUDE_BOOL_FLAGS:
            carried.append(key)
        elif key in CLAUDE_NAME_FLAGS:
            if eq:
                facts["name"] = val
            elif i + 1 < len(argv):
                facts["name"] = argv[i + 1]
                i += 1
        elif key in ("--remote-control", "--rc"):
            facts["remoteControl"] = True
            if eq:
                facts["name"] = facts.get("name") or val
            elif i + 1 < len(argv) and not argv[i + 1].startswith("-"):
                facts["rcName"] = argv[i + 1]
                i += 1
        elif key in ("--resume", "-r", "--session-id"):
            if not eq and i + 1 < len(argv) and not argv[i + 1].startswith("-"):
                i += 1
        i += 1
    # Model and permission mode are re-added from the transcript (fresher);
    # strip them here so they are not doubled.
    out, j = [], 0
    while j < len(carried):
        if carried[j] in ("--model", "--permission-mode"):
            j += 2
            continue
        out.append(carried[j])
        j += 1
    return out, facts


CODEX_VALUE_FLAGS = {"-m", "--model", "-a", "--ask-for-approval", "-s", "--sandbox", "-p", "--profile", "-c",
                     "--config", "--enable", "--disable", "--add-dir"}
CODEX_BOOL_FLAGS = {"--dangerously-bypass-approvals-and-sandbox", "--search", "--full-auto", "--yolo"}


def codex_carried_args(argv: list[str]) -> list[str]:
    out: list[str] = []
    i = 1
    while i < len(argv):
        a = argv[i]
        key, eq, val = a.partition("=")
        if key in CODEX_VALUE_FLAGS:
            if eq:
                out += [key, val]
            elif i + 1 < len(argv):
                out += [key, argv[i + 1]]
                i += 1
        elif key in CODEX_BOOL_FLAGS:
            out.append(key)
        i += 1
    return out


# ---- Codex ----------------------------------------------------------------

@dataclass
class CodexSession:
    pid: int
    proc_start: str | None
    thread_id: str
    rollout: str
    home: str
    account: Account | None
    cwd: str
    status: str
    argv: list[str] = field(default_factory=list)
    name: str = ""

    @property
    def idle(self) -> bool:
        return self.status == "idle"

    def alive(self) -> bool:
        return util.proc_alive(self.pid, self.proc_start)

    def public(self) -> dict:
        return {"sessionId": self.thread_id, "name": self.name, "status": self.status,
                "account": self.account.id if self.account else None}


def _is_codex(argv: list[str], names: list[str]) -> tuple[bool, int]:
    """(is an interactive codex, index of the program word)."""
    for idx in (0, 1):
        if idx < len(argv) and os.path.basename(argv[idx]) in names:
            rest = argv[idx + 1:]
            sub = next((a for a in rest if not a.startswith("-")), None)
            if sub in ("exec", "e", "login", "logout", "mcp", "app-server", "proto", "completion", "queue",
                       "apply", "debug", "sandbox", "cloud", "mcp-server"):
                return False, idx
            return True, idx
    return False, 0


def rollout_state(path: str) -> str:
    state = "unknown"
    for line in tail_lines(path, 128 * 1024):
        try:
            d = json.loads(line)
        except ValueError:
            continue
        p = d.get("payload") or {}
        t = p.get("type") if isinstance(p, dict) else None
        if t == "task_started":
            state = "busy"
        elif t == "task_complete" or t == "turn_aborted":
            state = "idle"
    # A fresh thread with no turn yet sits at the prompt.
    return "idle" if state == "unknown" else state


def rollout_meta(path: str) -> dict:
    try:
        with open(path, "rb") as f:
            first = f.readline(4 * 1024 * 1024)
        d = json.loads(first)
    except (OSError, ValueError):
        return {}
    if d.get("type") != "session_meta":
        return {}
    p = d.get("payload") or {}
    return {"id": p.get("id"), "cwd": p.get("cwd"), "creator": p.get("creator_account_id"),
            "originator": p.get("originator"), "at": util.parse_iso(p.get("timestamp") or d.get("timestamp"))}


def scan_codex(cfg: Config) -> list[CodexSession]:
    names = cfg.data["codexProcessNames"]
    homes = {os.path.realpath(a.home): a for a in cfg.accounts["codex"]}
    default_home = os.path.expanduser("~/.codex")
    out: list[CodexSession] = []
    seen_threads = set()
    for pid in util.own_pids():
        argv = util.proc_cmdline(pid)
        ok, idx = _is_codex(argv, names)
        if not ok:
            continue
        rollouts = [p for p in util.proc_open_files(pid) if re.search(r"/rollout-[^/]*\.jsonl$", p)]
        if not rollouts:
            continue
        rollout = rollouts[-1]
        m = UUID_RE.findall(os.path.basename(rollout))
        if not m:
            continue
        tid = m[-1]
        if tid in seen_threads:
            continue
        seen_threads.add(tid)
        home = util.proc_env_keys(pid, ("CODEX_HOME",)).get("CODEX_HOME") or default_home
        acct = homes.get(os.path.realpath(home))
        meta = rollout_meta(rollout)
        out.append(CodexSession(
            pid=pid, proc_start=util.proc_start(pid), thread_id=tid, rollout=rollout, home=home,
            account=acct, cwd=util.proc_cwd(pid) or meta.get("cwd") or "/",
            status=rollout_state(rollout), argv=argv[idx:],
            name=os.path.basename(util.proc_cwd(pid) or "") or tid[:8],
        ))
    return out
