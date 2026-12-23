#!/usr/bin/env python3
"""Fake `claude` for tests. Made-up data only; talks to no server.

  auth status --json   loggedIn = <config dir>/fake-login exists
  auth login           prints a link, waits for a pasted code; GOOD signs in
  anything else        a "session": writes <config dir>/sessions/<pid>.json,
                       takes its status from $FAKE_CTL/<sessionId>.status,
                       logs its argv to $FAKE_LOG, exits on SIGTERM.
"""
import json
import os
import signal
import sys
import time
import uuid

args = sys.argv[1:]
cfg = os.environ.get("CLAUDE_CONFIG_DIR") or os.path.join(os.environ["HOME"], ".claude")

def fake_email():
    try:
        with open(os.path.join(cfg, "fake-email")) as f:
            return f.read().strip()
    except OSError:
        return "someone@example.invalid"


if args[:2] == ["auth", "status"]:
    print(json.dumps({"loggedIn": os.path.exists(os.path.join(cfg, "fake-login")), "authMethod": "claude.ai",
                      "email": fake_email(), "subscriptionType": "max",
                      "loginExpiresAt": os.environ.get("FAKE_LOGIN_EXPIRES") or "2027-06-01T00:00:00Z"}))
    sys.exit(0)

if args[:2] == ["auth", "login"]:
    print("Opening the browser...")
    print("If it did not open, visit: https://example.invalid/oauth/authorize?code=true&state=SECRETSTATE")
    print("Paste code here if prompted > ", end="", flush=True)
    code = sys.stdin.readline().strip()
    if code == "GOOD":
        with open(os.path.join(cfg, "fake-login"), "w") as f:
            f.write("signed in\n")
        if "--email" in args:
            with open(os.path.join(cfg, "fake-email"), "w") as f:
                f.write(args[args.index("--email") + 1])
        print("Login successful.")
        sys.exit(0)
    print("Invalid code")
    sys.exit(1)

if "-p" in args:
    # The pre-arm probe: one tiny prompt. FAKE_PROBE_FAIL_DIR makes it fail.
    log = os.environ.get("FAKE_LOG")
    if log:
        with open(log, "a") as f:
            f.write(json.dumps({"pid": os.getpid(), "argv": args, "configDir": os.environ.get("CLAUDE_CONFIG_DIR"),
                                "probe": True}) + "\n")
    if os.environ.get("FAKE_PROBE_FAIL_DIR") and os.path.realpath(cfg) == os.path.realpath(os.environ["FAKE_PROBE_FAIL_DIR"]):
        print("OAuth error: refresh token invalid", file=sys.stderr)
        sys.exit(1)
    if "stream-json" in args:
        # Like the real CLI: init, then a rate_limit_event (from
        # <config dir>/fake-rl.json, the unifiedWindows map), then the result.
        print(json.dumps({"type": "system", "subtype": "init", "session_id": "fake"}))
        rl = os.path.join(cfg, "fake-rl.json")
        if os.path.exists(rl):
            with open(rl) as f:
                windows = json.load(f)
            print(json.dumps({"type": "rate_limit_event", "rate_limit_info": {
                "status": "allowed_warning" if windows else "allowed", "unifiedWindows": windows}}))
        print(json.dumps({"type": "result", "subtype": "success", "is_error": False, "result": "OK"}))
        sys.exit(0)
    print("OK")
    sys.exit(0)

if os.environ.get("FAKE_FAIL_DIR") and os.path.realpath(cfg) == os.path.realpath(os.environ["FAKE_FAIL_DIR"]):
    sys.exit(1)

resume = None
for i, a in enumerate(args):
    if a in ("--resume", "-r") and i + 1 < len(args):
        resume = args[i + 1]
sid = os.environ.get("FAKE_SID")
if resume:
    sid = os.path.basename(resume).removesuffix(".jsonl")
sid = sid or str(uuid.uuid4())
name = os.environ.get("FAKE_NAME") or sid[:8]
for i, a in enumerate(args):
    if a in ("--remote-control", "-n") and i + 1 < len(args) and not args[i + 1].startswith("-"):
        name = args[i + 1]

with open(f"/proc/{os.getpid()}/stat") as f:
    st = f.read()
proc_start = st[st.rindex(")") + 2:].split()[19]

log = os.environ.get("FAKE_LOG")
if log:
    with open(log, "a") as f:
        f.write(json.dumps({"pid": os.getpid(), "argv": args, "configDir": os.environ.get("CLAUDE_CONFIG_DIR"),
                            "cwd": os.getcwd(), "sid": sid,
                            "tokenVars": [k for k in ("CLAUDE_CODE_OAUTH_TOKEN", "ANTHROPIC_API_KEY") if k in os.environ]})
                + "\n")

if resume and os.path.exists(resume):
    with open(resume, "a") as f:
        f.write(json.dumps({"type": "user", "message": {"role": "user", "content": "resumed"}, "sessionId": sid}) + "\n")

if os.environ.get("FAKE_SLOW_DIR") and os.path.realpath(cfg) == os.path.realpath(os.environ["FAKE_SLOW_DIR"]):
    time.sleep(float(os.environ.get("FAKE_SLOW_SECONDS") or 8))   # a slow start (new tab, MCP servers)

sdir = os.path.join(cfg, "sessions")
os.makedirs(sdir, exist_ok=True)
rec_path = os.path.join(sdir, f"{os.getpid()}.json")
ctl = os.environ.get("FAKE_CTL")
started = int(time.time() * 1000)


rc = "--remote-control" in args and not (ctl and os.path.exists(os.path.join(ctl, "no-rc")))


def write(status):
    bridge = None
    if rc and time.time() * 1000 - started > 400:
        bridge = "session_FAKE" + sid.replace("-", "")[:16]
    rec = {"bridgeSessionId": bridge,"pid": os.getpid(), "procStart": proc_start, "sessionId": sid, "cwd": os.getcwd(), "name": name,
           "status": status, "statusUpdatedAt": int(time.time() * 1000), "kind": "interactive",
           "startedAt": started, "peerToken": "fake-peer-token-never-read", "waitingFor": None}
    tmp = rec_path + ".tmp"
    with open(tmp, "w") as f:
        json.dump(rec, f)
    os.replace(tmp, rec_path)


def term(*_):
    if ctl and os.path.exists(os.path.join(ctl, f"{sid}.ignore-term")):
        return
    if ctl and os.path.exists(os.path.join(ctl, f"{sid}.exitdelay")):
        with open(os.path.join(ctl, f"{sid}.exitdelay")) as f:
            time.sleep(float(f.read().strip() or "0"))   # a slow exit (MCP servers shutting down)
    try:
        os.unlink(rec_path)
    except OSError:
        pass
    sys.exit(143)


signal.signal(signal.SIGTERM, term)
last = None
while True:
    status = "idle"
    if ctl:
        try:
            with open(os.path.join(ctl, f"{sid}.status")) as f:
                status = f.read().strip() or "idle"
        except OSError:
            pass
    cur = (status, rc and time.time() * 1000 - started > 400)
    if cur != last:
        write(status)
        last = cur
    time.sleep(0.1)
