#!/usr/bin/env python3
"""Fake `ccpool` for tests: `list --json` prints $FAKE_CCPOOL_JSON;
`use ID -- args` runs the fake claude with that profile as its config dir."""
import os
import sys

args = sys.argv[1:]
if args[:2] == ["list", "--json"]:
    with open(os.environ["FAKE_CCPOOL_JSON"]) as f:
        sys.stdout.write(f.read())
    sys.exit(0)
if args[:1] == ["use"] and len(args) >= 2:
    rest = args[2:]
    if rest[:1] == ["--"]:
        rest = rest[1:]
    if "--remote-control" in rest or "--rc" in rest:
        print("ccpool refuses Remote Control", file=sys.stderr)
        sys.exit(2)
    env = dict(os.environ)
    env["CLAUDE_CONFIG_DIR"] = os.path.join(os.environ["HOME"], ".config", "claude-pool", "profiles", args[1])
    env["CLAUDE_CODE_OAUTH_TOKEN"] = "fake-pool-token"
    fake = os.path.join(os.path.dirname(os.path.realpath(__file__)), "fake_claude.py")
    os.execvpe(fake, [fake] + rest, env)
sys.exit(64)
