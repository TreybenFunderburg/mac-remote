#!/usr/bin/env python3
"""Away-ready parts of cwb-remote: the `away.macsync` verb (fake ssh that runs
the remote command against a fake Mac home) and the `alert` command.

Run: python3 -I -m unittest discover -s host-win/wsl/tests -p 'test_away.py' -v
Nothing touches the real Mac, ssh, launchd or Windows.
"""

import importlib.machinery
import importlib.util
import io
import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest
from contextlib import redirect_stderr

HERE = os.path.dirname(os.path.abspath(__file__))
WSL = os.path.dirname(HERE)
TMP = tempfile.mkdtemp(prefix="cwbr-away-test-")
os.environ["HOME"] = os.path.join(TMP, "pc-home")
os.makedirs(os.environ["HOME"])
loader = importlib.machinery.SourceFileLoader("cwb_remote_away", os.path.join(WSL, "cwb-remote"))
spec = importlib.util.spec_from_loader("cwb_remote_away", loader)
cr = importlib.util.module_from_spec(spec)
loader.exec_module(cr)

MAC_HOME = os.path.join(TMP, "mac-home")
PC_BIN = os.path.join(TMP, "pc-bin")
MAC_BIN = os.path.join(TMP, "mac-bin")
SSH_LOG = os.path.join(TMP, "ssh.log")
LAUNCHCTL_LOG = os.path.join(TMP, "launchctl.log")


def script(path, text):
    with open(path, "w") as f:
        f.write(text)
    os.chmod(path, 0o755)


def setUpModule():
    for d in (MAC_HOME, PC_BIN, MAC_BIN):
        os.makedirs(d, exist_ok=True)
    # ssh: log the argv (never stdin), then run the remote command with bash
    # against the fake Mac home. FAKE_SSH_FAIL=1 makes it fail like a dead link.
    script(os.path.join(PC_BIN, "ssh"), f"""#!/usr/bin/env python3
import os, subprocess, sys
with open({SSH_LOG!r}, "a") as f:
    f.write(repr(sys.argv[1:-1]) + "\\n")
if os.environ.get("FAKE_SSH_FAIL"):
    sys.exit(255)
env = dict(os.environ, HOME={MAC_HOME!r}, PATH={MAC_BIN!r} + ":" + os.environ["PATH"],
           CWBR_TS_CLI={os.path.join(MAC_BIN, "tailscale")!r})
sys.exit(subprocess.run(["bash", "-c", sys.argv[-1]], env=env).returncode)
""")
    script(os.path.join(MAC_BIN, "ifconfig"), """#!/bin/sh
printf 'lo0: flags\\n\\tinet 127.0.0.1 netmask 0xff000000\\nen0: flags\\n\\tinet 192.0.2.7 netmask 0xffffff00\\n'
printf 'utun3: flags\\n\\tinet 100.200.0.1 --> 100.200.0.1\\nutun4: flags\\n\\tinet 100.101.102.103 --> 100.101.102.103\\n'
""")
    script(os.path.join(MAC_BIN, "shasum"), """#!/bin/sh
shift 2; exec sha256sum "$@"
""")
    script(os.path.join(MAC_BIN, "launchctl"), f"""#!/bin/sh
echo "$@" >> {LAUNCHCTL_LOG}
""")
    script(os.path.join(MAC_BIN, "tailscale"), """#!/bin/sh
echo '{"BackendState":"Running","Self":{"KeyExpiry":"2027-01-01T00:00:00Z","Online":true}}'
""")
    os.environ["PATH"] = PC_BIN + ":" + os.environ["PATH"]


def tearDownModule():
    shutil.rmtree(TMP, ignore_errors=True)


SYNC = {"v": 1, "teamId": "TEAMID0001", "devices": [{"token": "ab" * 32, "env": "production", "topic": "com.example.remote"}],
        "apns": {"keyId": "KEYID00001", "p8": "-----BEGIN PRIVATE KEY-----\nNOT-A-REAL-KEY-SECRETP8\n-----END PRIVATE KEY-----\n"},
        "pc": {"tailscaleIp": "100.64.0.2", "hostPort": 7788, "wolMac": "aa:bb:cc:dd:ee:ff", "broadcast": "192.0.2.255"},
        "wakeKey": "11" * 32, "settings": {"quietHours": {"on": False}}}


def launchctl_calls():
    try:
        with open(LAUNCHCTL_LOG) as f:
            return f.read().splitlines()
    except OSError:
        return []


class MacSyncTests(unittest.TestCase):
    def setUp(self):
        cr.CONFIG["macHost"] = "mac-test"
        os.environ.pop("FAKE_SSH_FAIL", None)

    def tearDown(self):
        os.environ.pop("FAKE_SSH_FAIL", None)

    def test_1_no_mac_refused(self):
        cr.CONFIG["macHost"] = ""
        with self.assertRaises(cr.Refused):
            cr.v_away_macsync({"sync": SYNC})

    def test_2_writes_sync_private_and_reports(self):
        r = cr.v_away_macsync({"sync": SYNC})
        path = os.path.join(MAC_HOME, ".cwb-remote", "sync.json")
        with open(path) as f:
            self.assertEqual(json.load(f), SYNC)
        self.assertEqual(stat.S_IMODE(os.stat(path).st_mode), 0o600)
        self.assertEqual(stat.S_IMODE(os.stat(os.path.dirname(path)).st_mode), 0o700)
        self.assertFalse(os.path.exists(path + ".tmp"))
        w = r["watchdog"]
        self.assertEqual(w["ip"], "100.101.102.103", "the 100.64.0.0/10 address, not 100.200.x")
        self.assertEqual((w["port"], w["keyExpiry"]), (7789, "2027-01-01T00:00:00Z"))
        self.assertFalse(w["installed"])
        self.assertIsNone(w["state"])
        self.assertTrue(r["ok"])
        with open(SSH_LOG) as f:
            log = f.read()
        self.assertIn("BatchMode=yes", log)
        self.assertNotIn("SECRETP8", log, "the key never goes on the ssh command line")

    def test_3_install_then_no_reinstall_then_update(self):
        open(LAUNCHCTL_LOG, "w").close()
        r = cr.v_away_macsync({"sync": SYNC, "install": True})
        self.assertTrue(r["watchdog"]["installed"])
        plist = os.path.join(MAC_HOME, "Library", "LaunchAgents", "com.cwbremote.watchdog.plist")
        with open(plist) as f:
            text = f.read()
        self.assertIn(os.path.join(MAC_HOME, ".cwb-remote", "watchdog", "cwbr_watchdog.py"), text)
        self.assertNotIn("__SCRIPT__", text)
        installed = os.path.join(MAC_HOME, ".cwb-remote", "watchdog", "cwbr_watchdog.py")
        self.assertEqual(cr.file_sha256(installed), cr.file_sha256(os.path.join(cr.watchdog_dir(), "cwbr_watchdog.py")))
        self.assertTrue(any(c.startswith("bootstrap gui/") for c in launchctl_calls()))
        n = len(launchctl_calls())
        cr.v_away_macsync({"sync": SYNC, "install": True})
        self.assertEqual(len(launchctl_calls()), n, "same script: not installed again")
        with open(installed, "a") as f:
            f.write("# changed\n")
        cr.v_away_macsync({"sync": SYNC, "install": True})
        self.assertGreater(len(launchctl_calls()), n, "changed script: installed again")
        self.assertEqual(cr.file_sha256(installed), cr.file_sha256(os.path.join(cr.watchdog_dir(), "cwbr_watchdog.py")))

    def test_4_state_public_fields_only(self):
        p = os.path.join(MAC_HOME, ".cwb-remote", "watchdog-state.json")
        os.makedirs(os.path.dirname(p), exist_ok=True)
        with open(p, "w") as f:
            json.dump({"pc": "down", "since": 5, "lastUp": 1, "lastWakeAt": 6, "checkedAt": 7, "dropped": ["abc"]}, f)
        try:
            st = cr.v_away_macsync({"sync": SYNC})["watchdog"]["state"]
        finally:
            os.unlink(p)
        self.assertEqual(st, {"pc": "down", "since": 5, "lastUp": 1, "lastWakeAt": 6, "checkedAt": 7})

    def test_5_bad_sync(self):
        with self.assertRaises(cr.Refused):
            cr.v_away_macsync({"sync": "x"})
        with self.assertRaises(cr.Refused):
            cr.v_away_macsync({"sync": {"blob": "x" * (70 * 1024)}})

    def test_6_ssh_failure_never_echoes_secrets(self):
        os.environ["FAKE_SSH_FAIL"] = "1"
        with self.assertRaises(cr.Refused) as cm:
            cr.v_away_macsync({"sync": SYNC})
        self.assertIn("ssh exit 255", str(cm.exception))
        self.assertNotIn("SECRETP8", str(cm.exception))

    def test_7_through_the_serve_protocol(self):
        line = json.dumps({"id": 9, "verb": "away.macsync", "args": {"sync": SYNC}})
        out = cr.handle(line)
        self.assertTrue(out["ok"], out)
        self.assertEqual(out["result"]["watchdog"]["port"], 7789)
        os.environ["FAKE_SSH_FAIL"] = "1"
        out = cr.handle(line)
        self.assertFalse(out["ok"])
        self.assertNotIn("SECRETP8", json.dumps(out))

    def test_8_probe_parser(self):
        info = cr.parse_mac_probe("@@IFC\n\tinet 100.70.1.2 --> 100.70.1.2\n@@STATE\nnot json\n@@TS\n\n@@PLIST\n@@SHA\n@@END\n")
        self.assertEqual(info["ip"], "100.70.1.2")
        self.assertIsNone(info["state"])
        self.assertIsNone(info["keyExpiry"])
        self.assertFalse(info["installed"])
        self.assertTrue(info["complete"])


class AlertTests(unittest.TestCase):
    def setUp(self):
        self.inbox = tempfile.mkdtemp(dir=TMP)
        os.environ["CWB_REMOTE_ALERT_DIR"] = self.inbox

    def tearDown(self):
        os.environ.pop("CWB_REMOTE_ALERT_DIR", None)

    def files(self):
        return sorted(os.listdir(self.inbox))

    def test_writes_one_json_file(self):
        rc = cr.main(["cwb-remote", "alert", "--kind", "work", "--title", "Blast sent", "--body", "500 texts went out",
                      "--urgent", "--collapse", "blast.demo"])
        self.assertEqual(rc, 0)
        files = self.files()
        self.assertEqual(len(files), 1)
        self.assertTrue(files[0].endswith(".json") and not files[0].startswith("."))
        with open(os.path.join(self.inbox, files[0])) as f:
            self.assertEqual(json.load(f), {"kind": "work", "title": "Blast sent", "body": "500 texts went out",
                                            "urgent": True, "collapse": "blast.demo"})

    def test_refusals_write_nothing(self):
        bad = [
            ["--kind", "money", "--title", "t", "--body", "b"],
            ["--kind", "work", "--title", "x" * 81, "--body", "b"],
            ["--kind", "work", "--title", "t", "--body", "b" * 301],
            ["--kind", "work", "--title", "t\x1b[31m", "--body", "b"],
            ["--kind", "work", "--title", "t", "--body", "line\nbreak"],
            ["--kind", "work", "--title", "t", "--body", "b", "--collapse", "has space"],
            ["--kind", "work", "--title", "", "--body", "b"],
            ["--kind", "work", "--title", "t"],
        ]
        for args in bad:
            with redirect_stderr(io.StringIO()):
                rc = cr.main(["cwb-remote", "alert"] + args)
            self.assertIn(rc, (2, 64), args)
        self.assertEqual(self.files(), [])

    def test_inbox_from_cmd_exe_and_cache(self):
        os.environ.pop("CWB_REMOTE_ALERT_DIR", None)
        win_local = os.path.join(TMP, "win-localappdata")
        os.makedirs(os.path.join(win_local, "WinRemoteHost"))
        calls = os.path.join(TMP, "cmd.calls")
        script(os.path.join(PC_BIN, "cmd.exe"), f"""#!/bin/sh
echo x >> {calls}
printf 'C:\\\\Users\\\\someone\\\\AppData\\\\Local\\r\\n'
""")
        script(os.path.join(PC_BIN, "wslpath"), f"""#!/bin/sh
[ "$1" = "-u" ] && [ "$2" = 'C:\\Users\\someone\\AppData\\Local' ] && echo {win_local} && exit 0
exit 1
""")
        try:
            self.assertEqual(cr.alert_inbox(), os.path.join(win_local, "WinRemoteHost", "alerts", "inbox"))
            self.assertEqual(cr.alert_inbox(), os.path.join(win_local, "WinRemoteHost", "alerts", "inbox"))
            with open(calls) as f:
                self.assertEqual(len(f.read().splitlines()), 1, "second lookup comes from the cache")
            self.assertEqual(cr.main(["cwb-remote", "alert", "--kind", "pc", "--title", "t", "--body", "b"]), 0)
            self.assertEqual(len(os.listdir(os.path.join(win_local, "WinRemoteHost", "alerts", "inbox"))), 1)
        finally:
            os.unlink(os.path.join(PC_BIN, "cmd.exe"))
            os.unlink(os.path.join(PC_BIN, "wslpath"))

    def test_cli_subprocess(self):
        r = subprocess.run([sys.executable, "-I", os.path.join(WSL, "cwb-remote"), "alert", "--kind", "disk",
                            "--title", "Disk low", "--body", "M: 18 GiB free"],
                           env=dict(os.environ, CWB_REMOTE_ALERT_DIR=self.inbox), capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(len(self.files()), 1)


if __name__ == "__main__":
    unittest.main(verbosity=2)
