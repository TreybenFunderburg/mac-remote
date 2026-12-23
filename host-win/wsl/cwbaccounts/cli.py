"""Command line: `cwb-accounts serve | snapshot | switch-all | set-active | check-config | moves`."""

from __future__ import annotations

import argparse
import json
import os
import sys
import threading
import time

from . import VERSION, config, util
from .service import OpError, Service

MAX_LINE = 64 * 1024
MAX_REQUESTS = 8


def _stderr(line: str):
    sys.stderr.write(f"[accounts] {line}\n")
    sys.stderr.flush()


def cmd_serve(cfg: config.Config) -> int:
    """JSON lines on stdin (requests), JSON lines on stdout (events)."""
    lock = util.FileLock(os.path.join(cfg.state_dir, "serve.lock"))
    try:
        lock.acquire()
    except util.LockBusy as e:
        _stderr(f"another helper is already serving this state dir ({e.holder}); exiting")
        return 3
    out_mu = threading.Lock()

    def out(ev):
        line = json.dumps(ev, separators=(",", ":"))
        with out_mu:
            sys.stdout.write(line + "\n")
            sys.stdout.flush()

    svc = Service(cfg, out=out, log=_stderr)
    out({"type": "hello", "version": VERSION, "pid": os.getpid()})
    loop = threading.Thread(target=svc.run_loop, daemon=True, name="poll")
    loop.start()
    busy = threading.BoundedSemaphore(MAX_REQUESTS)
    for raw in sys.stdin:
        if len(raw) > MAX_LINE:
            _stderr("request too long; ignored")
            continue
        raw = raw.strip()
        if not raw:
            continue
        try:
            req = json.loads(raw)
        except ValueError:
            _stderr("request is not JSON; ignored")
            continue
        if not isinstance(req, dict) or not isinstance(req.get("op"), str):
            _stderr("request without op; ignored")
            continue
        # Requests run on their own thread so a slow refresh never blocks a
        # cancel; at most MAX_REQUESTS at once (refreshes also share one run).
        if not busy.acquire(blocking=False):
            out({"type": "reply", "id": req.get("id"), "op": req.get("op"), "ok": False,
                 "error": "the helper is busy; try again"})
            continue

        def run(r=req):
            try:
                out(svc.handle(r))
            finally:
                busy.release()
        threading.Thread(target=run, daemon=True).start()
    svc.stop_event.set()
    jobs = list(svc.jobs.values())
    for job in jobs:
        job.cancel()
    # Cancel stops each job before its next move. A move in progress runs in
    # its own detached process (move-one) and finishes without us, so only a
    # short wait here for the job threads to note it.
    for job in jobs:
        job.join(timeout=5)
    lock.release()
    return 0


def cmd_switch_all(cfg: config.Config, provider: str, target: str | None) -> int:
    def out(ev):
        if ev.get("type") == "switch":
            items = ", ".join(f"{i['name']}={i['state']}" for i in ev["sessions"]) or "no sessions"
            print(f"{ev['state']}: -> {ev['toLabel']}: {items}", flush=True)
        elif ev.get("type") == "alert":
            print(f"alert: {ev['message']}", flush=True)
    svc = Service(cfg, out=out, log=_stderr)
    svc.refresh(force=True)
    try:
        job = svc.start_switch(provider, target, "manual", "cli")
    except OpError as e:
        print(f"not started: {e}", file=sys.stderr)
        return 2
    job.join()
    return 0 if job.state == "done" else 1


def cmd_init_config(path: str | None, codex_count: int) -> int:
    """Write a first config from the ccpool roster: Claude 1 = ~/.claude (the
    pool row it is signed in to), Claude 2.. = ~/.claude-accounts/claude-N.
    Prints counts only (pool ids can contain emails)."""
    from . import usage
    path = util.expand(path or config.DEFAULT_CONFIG_PATH)
    if os.path.exists(path):
        print(f"{path} already exists; not changed", file=sys.stderr)
        return 2
    base = config.Config({})
    emails: dict = {}
    pool = usage.fetch_pool(base, emails)
    if "_error" in pool:
        print(f"ccpool: {pool['_error']}", file=sys.stderr)
        return 1
    ids = sorted(k for k in pool if not k.startswith("_"))
    default = config.Account("claude", 0, {"id": "claude-1", "configDir": "~/.claude"})
    me = usage.claude_auth_status(base, default).get("emailHash")
    first = next((i for i in ids if pool[i].get("emailHash") == me), None) if me else None
    order = ([first] if first else []) + [i for i in ids if i != first]
    accts = []
    for n, pid in enumerate(order, start=1):
        a = {"id": f"claude-{n}", "poolId": pid,
             "configDir": "~/.claude" if (n == 1 and first) else f"~/.claude-accounts/claude-{n}"}
        accts.append(a)
    codex = [{"id": "codex-1", "home": "~/.codex"}] + [
        {"id": f"codex-{n}", "home": f"~/.codex-accounts/codex-{n}"} for n in range(2, codex_count + 1)]
    import shutil
    keep = [d for d in os.environ.get("PATH", "").split(":")
            if d.startswith("/") and not d.startswith("/mnt/") and "/.claude/" not in d]
    wt = shutil.which("wt.exe")
    if wt:
        keep.append(os.path.dirname(wt))
    data = {"claude": {"accounts": accts, "autoSwitch": "ask", "threshold": 100, "preArm": 95},
            "codex": {"accounts": codex, "autoSwitch": "ask"},
            "path": ":".join(dict.fromkeys(keep))}
    config.Config(data)   # validate
    util.atomic_write_json(path, data)
    print(f"wrote {len(accts)} Claude and {len(codex)} Codex accounts to {path}"
          + ("" if first else " (no pool row matched ~/.claude, so every account gets its own new dir)"))
    print("Next: sign in to each account once from the phone (Accounts > Sign in).")
    return 0


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(prog="cwb-accounts", description="CWB Remote accounts helper")
    ap.add_argument("--config", help="accounts config (default ~/.config/cwb-remote/accounts.json)")
    sub = ap.add_subparsers(dest="cmd", required=True)
    sub.add_parser("serve", help="JSON lines on stdin/stdout, for the Windows host")
    mo = sub.add_parser("move-one", help=argparse.SUPPRESS)   # the detached mover; started by serve
    mo.add_argument("spec")
    kp = sub.add_parser("keep", help=argparse.SUPPRESS)      # the tab keeper; started by a mover
    kp.add_argument("--tty", required=True)
    kp.add_argument("--script", required=True)
    kp.add_argument("--stop-pid", type=int)
    kp.add_argument("--stop-start")
    sub.add_parser("snapshot", help="print the Usage page data once")
    sub.add_parser("check-config", help="validate the config and print the accounts")
    sw = sub.add_parser("switch-all", help="move every session to another account now")
    sw.add_argument("--provider", choices=config.PROVIDERS, default="claude")
    sw.add_argument("--target", help="account id (default: the best free account)")
    sw.add_argument("--yes", action="store_true", help="really do it")
    sa = sub.add_parser("set-active", help="set the account new sessions use (moves nothing)")
    sa.add_argument("--provider", choices=config.PROVIDERS, default="claude")
    sa.add_argument("--account", required=True)
    mv = sub.add_parser("moves", help="print the last moves from the log")
    mv.add_argument("-n", type=int, default=20)
    ic = sub.add_parser("init-config", help="write a first config from the ccpool roster")
    ic.add_argument("--codex", type=int, default=3, help="number of Codex accounts (default 3)")
    a = ap.parse_args(argv)
    if a.cmd == "init-config":
        return cmd_init_config(a.config, a.codex)
    try:
        cfg = config.load(a.config)
    except config.ConfigError as e:
        print(f"config: {e}", file=sys.stderr)
        return 64
    if cfg.data.get("path"):
        os.environ["PATH"] = cfg.data["path"]
    if a.cmd == "serve":
        return cmd_serve(cfg)
    if a.cmd == "keep":
        from .keeper import run_keeper
        return run_keeper(cfg.state_dir, a.tty, a.script, a.stop_pid, a.stop_start or None, log=_stderr)
    if a.cmd == "move-one":
        from .switcher import run_move_one
        return run_move_one(cfg, a.spec, log=_stderr)
    if a.cmd == "check-config":
        for p in config.PROVIDERS:
            for acct in cfg.accounts[p]:
                where = acct.config_dir or acct.home or ""
                extra = " +pool" if acct.pool_id else ""
                print(f"{p:6} {acct.id:12} {acct.label:20} {where}{extra}")
        print(f"state dir: {cfg.state_dir}")
        return 0
    svc = Service(cfg, log=_stderr)
    if a.cmd == "snapshot":
        svc.refresh(force=True)
        print(json.dumps(svc.snapshot(), indent=2))
        return 0
    if a.cmd == "set-active":
        r = svc.handle({"op": "setActive", "provider": a.provider, "account": a.account})
        print(json.dumps(r))
        return 0 if r["ok"] else 2
    if a.cmd == "moves":
        r = svc.handle({"op": "moves", "n": a.n})
        for m in r.get("result", {}).get("moves", []):
            print(json.dumps(m))
        return 0
    if a.cmd == "switch-all":
        if not a.yes:
            print("This stops and restarts sessions. Add --yes to do it.", file=sys.stderr)
            return 2
        return cmd_switch_all(cfg, a.provider, a.target)
    return 64


if __name__ == "__main__":
    sys.exit(main())
