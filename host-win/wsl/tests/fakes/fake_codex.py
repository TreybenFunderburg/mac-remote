#!/usr/bin/env python3
"""Fake `codex` for tests. Made-up data only.

  login --device-auth   prints a link and a device code; signs in when
                        $CODEX_HOME/approve appears
  login status          exit 0 if $CODEX_HOME/fake-auth exists
  resume <id> [prompt]  a "session": keeps the thread's rollout file open,
  (or no subcommand)    status from $FAKE_CTL/<id>.status, logs to $FAKE_LOG
"""
import json
import os
import signal
import sys
import time
import uuid

args = sys.argv[1:]
home = os.environ.get("CODEX_HOME") or os.path.join(os.environ["HOME"], ".codex")

if args[:1] == ["login"] and "status" in args:
    sys.exit(0 if os.path.exists(os.path.join(home, "fake-auth")) else 1)

if args[:1] == ["login"] and "--device-auth" in args:
    print("Follow these steps to sign in with ChatGPT using device code authorization:")
    print("1. Open this link in your browser and sign in: https://example.invalid/codex/device")
    print("2. Enter this one-time code (expires in 15 minutes): FAKE-12345", flush=True)
    for _ in range(300):
        if os.path.exists(os.path.join(home, "approve")):
            with open(os.path.join(home, "fake-auth"), "w") as f:
                f.write("x\n")
            print("Successfully logged in")
            sys.exit(0)
        time.sleep(0.1)
    sys.exit(1)

tid = None
prompt = None
if args[:1] == ["resume"]:
    pos, skip = [], False
    for a in args[1:]:
        if skip:
            skip = False
        elif a in ("-m", "--model", "-c", "--config", "-a", "-s", "-p", "--profile"):
            skip = True
        elif not a.startswith("-"):
            pos.append(a)
    tid = pos[0] if pos else None
    prompt = pos[1] if len(pos) > 1 else None
tid = tid or os.environ.get("FAKE_TID") or str(uuid.uuid4())
creator = os.environ.get("FAKE_CREATOR", "acct-fake")

log = os.environ.get("FAKE_LOG")
if log:
    with open(log, "a") as f:
        f.write(json.dumps({"pid": os.getpid(), "argv": args, "codexHome": os.environ.get("CODEX_HOME"),
                            "cwd": os.getcwd(), "tid": tid,
                            "tokenVars": [k for k in ("OPENAI_API_KEY", "CODEX_API_KEY") if k in os.environ]}) + "\n")

sess = os.path.join(home, "sessions", "2026", "12", "22")
os.makedirs(sess, exist_ok=True)
existing = [n for n in os.listdir(sess) if n.endswith(f"{tid}.jsonl")]
path = os.path.join(sess, existing[0] if existing else f"rollout-2026-12-22T10-00-00-{tid}.jsonl")
new = not existing
f = open(path, "a", buffering=1)
if new:
    f.write(json.dumps({"timestamp": time.strftime("%Y-%m-%dT%H:%M:%S.000Z", time.gmtime()), "type": "session_meta",
                        "payload": {"id": tid, "cwd": os.getcwd(), "creator_account_id": creator,
                                    "timestamp": time.strftime("%Y-%m-%dT%H:%M:%S.000Z", time.gmtime())}}) + "\n")


def ev(t):
    f.write(json.dumps({"timestamp": time.strftime("%Y-%m-%dT%H:%M:%S.000Z", time.gmtime()), "type": "event_msg",
                        "payload": {"type": t}}) + "\n")


signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
ctl = os.environ.get("FAKE_CTL")
last = None
while True:
    status = "idle"
    if ctl:
        try:
            with open(os.path.join(ctl, f"{tid}.status")) as fh:
                status = fh.read().strip() or "idle"
        except OSError:
            pass
    if status != last:
        ev("task_started" if status == "busy" else "task_complete")
        last = status
    time.sleep(0.1)
