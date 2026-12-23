"""Wave 3: seamless account switching. Fake sessions only; no real Claude.

Covers: the picker (soonest weekly reset, room floor, pin, drag order), pre-arm before the cutover,
waiting for idle (never cutting a turn, moving the rest, retrying the busy
one), verifying each session is back (process, transcript, Remote Control),
undo, the log, Remote Control links, sign-in detected by itself, login
expiry warnings, and restarting a session in the same tab (keeper adopt and
hand-off) on a real pseudo-terminal.

Run: python3 -m unittest discover -s host-win/wsl/tests -v
"""

import json
import os
import pty
import shlex
import shutil
import signal
import subprocess
import sys
import threading
import time
import unittest
import uuid

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.dirname(HERE))
sys.path.insert(0, HERE)

from cwbaccounts import keeper, launcher, registry, util  # noqa: E402
from test_accounts import FAKES, Env, window  # noqa: E402


class PrearmTests(Env):
    def test_manual_switch_to_a_target_whose_login_fails_moves_nothing(self):
        os.environ["FAKE_PROBE_FAIL_DIR"] = self.d2
        self.addCleanup(os.environ.pop, "FAKE_PROBE_FAIL_DIR", None)
        a, p = self.start_claude(self.d1, "Alpha", "idle")
        svc = self.service()
        svc.refresh(force=True)
        job = svc.start_switch("claude", "claude-2", "manual", "test")
        self.wait_job(svc)
        self.assertEqual(job.state, "failed")
        self.assertFalse(job.prearm["ok"])
        self.assertIn("exit 1", job.prearm["error"])
        self.assertIsNone(p.poll(), "a session was stopped although the target's login failed")
        self.assertEqual(svc.state.read()["claude"]["active"], "claude-1", "active changed on a failed pre-arm")
        banners = [e for e in self.events if e.get("type") == "banner"]
        self.assertEqual(banners[-1]["kind"], "switchFailed")
        # The CLI's first error line is kept (short), never anything token-shaped.
        self.assertIn("refresh token invalid", job.prearm["error"])

    def test_auto_target_skips_a_failing_login_for_the_next_with_room(self):
        # Same reset everywhere: claude-2 (most room) would win, but its login fails; claude-3 is next.
        open(os.path.join(self.d3, "fake-login"), "w").close()
        with open(os.path.join(self.d3, "fake-email"), "w") as f:
            f.write("pool-c@example.invalid")
        self.set_pool({"pool-a": [window("5h", 100), window("week", 50)],
                       "pool-b": [window("5h", 0), window("week", 1)],
                       "pool-c": [window("5h", 0), window("week", 20)],
                       "pool-d": [window("5h", 0), window("week", 90)]})
        os.environ["FAKE_PROBE_FAIL_DIR"] = self.d2
        self.addCleanup(os.environ.pop, "FAKE_PROBE_FAIL_DIR", None)
        self.start_claude(self.d1, "Alpha", "idle")
        svc = self.service()
        svc.refresh(force=True)
        job = svc.start_switch("claude", None, "limit", "auto")
        self.wait_job(svc)
        self.assertEqual(job.state, "done", job.public())
        self.assertEqual(job.target.id, "claude-3")
        self.assertIn("claude-2", svc.prearm_failed_ids("claude"))
        probes = [l for l in self.launches() if l.get("probe")]
        self.assertEqual([os.path.basename(l["configDir"]) for l in probes], ["claude-2", "claude-3"])

    def test_pre_arm_line_checks_the_next_account_ahead_of_time(self):
        self.cfg_data["claude"]["autoSwitch"] = "auto"
        self.write_cfg()
        self.set_pool({"pool-a": [window("5h", 96), window("week", 50)],
                       "pool-b": [window("5h", 0), window("week", 10)],
                       "pool-c": [window("5h", 0), window("week", 5)],
                       "pool-d": [window("5h", 0), window("week", 40)]})
        svc = self.service()
        svc.refresh(force=True)
        svc.check_triggers()
        self.assertTrue(util.wait_until(lambda: svc.prearm_state("claude", "claude-2") is not None, 15))
        self.assertTrue(svc.prearm_state("claude", "claude-2")["ok"])
        self.assertEqual(svc.snapshot()["claude"]["prearm"]["account"], "claude-2")
        # A fresh good check is reused at the cutover (no second probe).
        n = len([l for l in self.launches() if l.get("probe")])
        svc.prearm_check("claude", svc.cfg.account("claude", "claude-2"))
        self.assertEqual(len([l for l in self.launches() if l.get("probe")]), n)


class IdleWaitAndVerifyTests(Env):
    def test_busy_session_is_never_cut_the_rest_move_and_it_follows_when_idle(self):
        a, pa = self.start_claude(self.d1, "Alpha", "idle")
        b, pb = self.start_claude(self.d1, "Bravo", "busy")
        svc = self.service()
        svc.refresh(force=True)
        job = svc.start_switch("claude", "claude-2", "manual", "test")

        def st():
            return {i["name"]: i for i in job.public()["sessions"]}
        self.assertTrue(util.wait_until(lambda: st().get("Bravo", {}).get("state") == "still-busy"
                                        and st().get("Alpha", {}).get("state") == "moved", 40, 0.2), st())
        self.assertIsNone(pb.poll(), "a busy session was stopped")
        self.assertIn(job.provider, svc.jobs, "the switch ended while a busy session was still waiting")
        # Its turn ends: it moves by itself, no tap needed.
        self.set_status(b, "idle")
        self.wait_job(svc)
        self.assertEqual(st()["Bravo"]["state"], "moved")
        self.assertEqual(job.state, "done")

    def test_busy_past_the_retry_cap_is_left_and_reported(self):
        self.cfg_data["switch"]["busyRetryMinutes"] = 0.25
        self.write_cfg()
        b, pb = self.start_claude(self.d1, "Bravo", "busy")
        svc = self.service()
        svc.refresh(force=True)
        job = svc.start_switch("claude", "claude-2", "manual", "test")
        self.wait_job(svc, timeout=60)
        self.assertEqual(job.public()["sessions"][0]["state"], "left-busy")
        self.assertEqual(job.state, "partial")
        self.assertIsNone(pb.poll(), "a busy session was stopped")

    def test_each_moved_session_is_verified_back_with_remote_control(self):
        a, _ = self.start_claude(self.d1, "Alpha", "idle")
        svc = self.service()
        svc.refresh(force=True)
        job = svc.start_switch("claude", "claude-2", "manual", "test")
        self.wait_job(svc)
        item = job.public()["sessions"][0]
        self.assertEqual(item["state"], "moved", item)
        self.assertEqual(item["checks"], {"process": True, "transcript": True, "remoteControl": True})
        self.assertTrue(item["remoteControlUrl"].startswith("https://claude.ai/code/session_FAKE"))
        self.assertEqual(item["account"], "claude-2")
        moves = [json.loads(l) for l in open(os.path.join(svc.cfg.state_dir, "moves.jsonl"))]
        self.assertTrue(any(m.get("checks", {}) and m["checks"].get("remoteControl") for m in moves))

    def test_remote_control_that_does_not_come_back_is_reported(self):
        open(os.path.join(self.ctl, "no-rc"), "w").close()
        self.start_claude(self.d1, "Alpha", "idle")
        svc = self.service()
        svc.refresh(force=True)
        job = svc.start_switch("claude", "claude-2", "manual", "test")
        self.wait_job(svc)
        item = job.public()["sessions"][0]
        self.assertEqual(item["state"], "moved")
        self.assertFalse(item["checks"]["remoteControl"])
        self.assertIn("/remote-control", item["note"])


class UndoOrderLogTests(Env):
    def test_undo_switches_back_once(self):
        self.start_claude(self.d1, "Alpha", "idle")
        svc = self.service()
        svc.refresh(force=True)
        svc.start_switch("claude", "claude-2", "manual", "test")
        self.wait_job(svc)
        ls = svc.snapshot()["claude"]["lastSwitch"]
        self.assertEqual((ls["from"], ls["to"], ls["moved"]), ("claude-1", "claude-2", 1))
        self.assertTrue(ls["canUndo"])
        banner = [e for e in self.events if e.get("type") == "banner"][-1]
        self.assertEqual(banner["kind"], "switched")
        self.assertTrue(banner["canUndo"])
        r = svc.handle({"id": "u", "op": "undoSwitch", "provider": "claude"})
        self.assertTrue(r["ok"], r)
        self.wait_job(svc)
        live = registry.scan_claude(svc.cfg)
        self.assertEqual([s.account.id for s in live], ["claude-1"])
        self.assertEqual(svc.state.read()["claude"]["active"], "claude-1")
        self.assertEqual([e for e in self.events if e.get("type") == "banner"][-1]["kind"], "switchedBack")
        self.assertFalse(svc.snapshot()["claude"]["lastSwitch"]["canUndo"], "an undo can be undone again")
        r = svc.handle({"id": "u2", "op": "undoSwitch", "provider": "claude"})
        self.assertFalse(r["ok"])

    def test_order_and_idle_wait_settings(self):
        svc = self.service()
        svc.refresh(force=True)
        r = svc.handle({"id": "o", "op": "setOrder", "provider": "claude", "order": ["claude-3", "claude-2"]})
        self.assertTrue(r["ok"], r)
        self.assertEqual(r["result"]["order"], ["claude-3", "claude-2", "claude-1", "claude-4"])
        self.assertEqual(svc.snapshot()["claude"]["order"], ["claude-3", "claude-2", "claude-1", "claude-4"])
        saved = json.load(open(self.cfg_path))
        self.assertEqual(saved["claude"]["order"][0], "claude-3")
        for bad in (["claude-9"], ["claude-2", "claude-2"], [], "claude-2"):
            self.assertFalse(svc.handle({"op": "setOrder", "provider": "claude", "order": bad})["ok"], bad)
        r = svc.handle({"op": "setAutoSwitch", "provider": "claude", "idleWaitMinutes": 15})
        self.assertTrue(r["ok"], r)
        self.assertEqual(json.load(open(self.cfg_path))["switch"]["idleWaitMinutes"], 15)
        self.assertFalse(svc.handle({"op": "setAutoSwitch", "provider": "claude", "idleWaitMinutes": 0})["ok"])
        # Same reset and same room: the drag order is the last tie-break.
        self.set_pool({"pool-a": [window("5h", 0), window("week", 20)],
                       "pool-b": [window("5h", 0), window("week", 20)],
                       "pool-c": [window("5h", 0), window("week", 20)],
                       "pool-d": [window("5h", 0), window("week", 20)]})
        open(os.path.join(self.d3, "fake-login"), "w").close()
        with open(os.path.join(self.d3, "fake-email"), "w") as f:
            f.write("pool-c@example.invalid")
        svc.refresh(force=True)
        self.assertEqual(svc.snapshot()["claude"]["next"], "claude-3")

    def test_next_is_the_soonest_weekly_reset_and_says_why(self):
        open(os.path.join(self.d3, "fake-login"), "w").close()
        with open(os.path.join(self.d3, "fake-email"), "w") as f:
            f.write("pool-c@example.invalid")
        # claude-2 has more room, claude-3's week resets first: claude-3.
        # claude-4 (pool only, not signed in on the PC) resets soonest but is skipped.
        self.set_pool({"pool-a": [window("5h", 0), window("week", 50, 90)],
                       "pool-b": [window("5h", 0), window("week", 10, 120)],
                       "pool-c": [window("5h", 0), window("week", 60, 30)],
                       "pool-d": [window("5h", 0), window("week", 0, 2)]})
        svc = self.service()
        svc.refresh(force=True)
        snap = svc.snapshot()["claude"]
        self.assertEqual(snap["next"], "claude-3")
        why = snap["nextReason"]
        self.assertEqual((why["account"], why["why"], why["left"]), ("claude-3", "soonestReset", 40.0))
        self.assertAlmostEqual(util.parse_iso(why["resetsAt"]), time.time() + 30 * 3600, delta=60)
        self.assertEqual(snap["roomFloor"], 10)
        # Raise the floor above claude-3's 40% left: claude-2 is next.
        r = svc.handle({"op": "setAutoSwitch", "provider": "claude", "roomFloor": 45})
        self.assertTrue(r["ok"], r)
        self.assertEqual(svc.snapshot()["claude"]["next"], "claude-2")
        self.assertEqual(json.load(open(self.cfg_path))["claude"]["roomFloor"], 45)
        self.assertFalse(svc.handle({"op": "setAutoSwitch", "provider": "claude", "roomFloor": 80})["ok"])
        svc.handle({"op": "setAutoSwitch", "provider": "claude", "roomFloor": 10})
        # A pin wins while it has room.
        r = svc.handle({"op": "setAutoSwitch", "provider": "claude", "pin": "claude-2"})
        self.assertTrue(r["ok"], r)
        snap = svc.snapshot()["claude"]
        self.assertEqual((snap["next"], snap["nextReason"]["why"], snap["pin"]), ("claude-2", "pinned", "claude-2"))
        self.assertFalse(svc.handle({"op": "setAutoSwitch", "provider": "claude", "pin": "claude-9"})["ok"])
        svc.handle({"op": "setAutoSwitch", "provider": "claude", "pin": None})
        self.assertEqual(svc.snapshot()["claude"]["next"], "claude-3")
        self.assertIsNone(json.load(open(self.cfg_path))["claude"]["pin"])
        # The phone clears a pin with "" (its encoder leaves nil out).
        svc.handle({"op": "setAutoSwitch", "provider": "claude", "pin": "claude-2"})
        self.assertTrue(svc.handle({"op": "setAutoSwitch", "provider": "claude", "pin": ""})["ok"])
        self.assertIsNone(json.load(open(self.cfg_path))["claude"]["pin"])

    def test_log_has_every_switch_and_move(self):
        self.start_claude(self.d1, "Alpha", "idle")
        svc = self.service()
        svc.refresh(force=True)
        svc.start_switch("claude", "claude-2", "manual", "test")
        self.wait_job(svc)
        r = svc.handle({"id": "l", "op": "log", "n": 50})
        self.assertTrue(r["ok"], r)
        log = [e for e in self.events if e.get("type") == "log"][-1]["entries"]
        kinds = [e.get("event") or e.get("result") for e in log]
        self.assertEqual(kinds, ["switchStart", "active", "moved", "switchEnd"], kinds)
        self.assertNotIn("example.invalid", json.dumps(log))

    def test_remote_links_name_the_account(self):
        a, _ = self.start_claude(self.d1, "Alpha", "idle", extra_args=("--remote-control", "Alpha"))
        svc = self.service()
        svc.refresh(force=True)
        self.assertTrue(util.wait_until(lambda: (svc.scan_sessions() or True) and
                                        svc.remote_links()["sessions"][0]["remoteControl"], 5))
        svc.emit_links()
        ev = [e for e in self.events if e.get("type") == "remoteLinks"][-1]
        s = ev["sessions"][0]
        self.assertEqual((s["name"], s["account"], s["accountLabel"]), ("Alpha", "claude-1", "Claude 1"))
        self.assertTrue(s["url"].startswith("https://claude.ai/code/session_"))
        n = len([e for e in self.events if e.get("type") == "remoteLinks"])
        svc.emit_links()
        self.assertEqual(len([e for e in self.events if e.get("type") == "remoteLinks"]), n, "sent again unchanged")


class SignInAndLoginTests(Env):
    def test_sign_in_detected_by_itself(self):
        svc = self.service()
        svc.refresh(force=True)
        r = svc.handle({"id": "s", "op": "signIn", "provider": "claude", "account": "claude-3"})
        self.assertTrue(r["ok"], r)
        self.assertTrue(util.wait_until(
            lambda: any(e.get("type") == "signIn" and e.get("state") == "code" for e in self.events), 10))
        # Approved somewhere else: the code never comes back here.
        open(os.path.join(self.d3, "fake-login"), "w").close()
        self.assertTrue(util.wait_until(
            lambda: any(e.get("type") == "signIn" and e.get("state") == "done" for e in self.events), 15))
        svc.refresh(force=True)
        a3 = next(a for a in svc.snapshot()["claude"]["accounts"] if a["id"] == "claude-3")
        self.assertTrue(a3["signedIn"])

    def test_sign_in_cli_cannot_open_anything_on_the_pc(self):
        from cwbaccounts.signin import no_open_env
        svc = self.service()
        env = no_open_env(svc.cfg, {"PATH": "/usr/bin:/mnt/c/Windows/System32:/bin", "WSL_INTEROP": "/run/x"})
        self.assertNotIn("/mnt/", env["PATH"])
        self.assertNotIn("WSL_INTEROP", env)
        for name in ("cmd.exe", "powershell.exe", "xdg-open", "wslview", "rundll32.exe"):
            r = subprocess.run([name, "https://example.invalid"], env=env, capture_output=True)
            self.assertEqual(r.returncode, 0, name)
        self.assertEqual(subprocess.run([env["BROWSER"], "x"], env=env).returncode, 0)

    def test_login_ending_within_ten_days_warns_once(self):
        os.environ["FAKE_LOGIN_EXPIRES"] = util.iso(time.time() + 6 * 86400)
        self.addCleanup(os.environ.pop, "FAKE_LOGIN_EXPIRES", None)
        svc = self.service()
        svc.refresh(force=True)
        snap = svc.snapshot()
        a1 = next(a for a in snap["claude"]["accounts"] if a["id"] == "claude-1")
        self.assertTrue(a1["loginWarn"])
        self.assertGreaterEqual(snap["claude"]["loginWarnings"], 1)
        svc.check_triggers()
        svc.check_triggers()
        warn = [e for e in self.events if e.get("kind") == "loginExpiring" and e.get("account") == "claude-1"]
        self.assertEqual(len(warn), 1)
        self.assertIn("5 days", warn[0]["message"])


class SameTabTests(Env):
    """A session under a shell on a real pseudo-terminal, like a Windows
    Terminal tab: it is moved in that same terminal, the shell waits paused,
    and comes back when the session ends."""

    def setUp(self):
        super().setUp()
        self.cfg_data["launcher"] = {"mode": "auto", "sameTab": True}
        self.cfg_data["bins"]["wt"] = "/nonexistent/wt.exe"
        self.cfg_data["bins"]["tmux"] = "/nonexistent/tmux"
        self.write_cfg()
        open(os.path.join(self.d3, "fake-login"), "w").close()
        with open(os.path.join(self.d3, "fake-email"), "w") as f:
            f.write("pool-c@example.invalid")
        self.out = bytearray()
        self.addCleanup(self._kill_keepers)

    def _kill_keepers(self):
        for pid in util.own_pids():
            cmd = " ".join(util.proc_cmdline(pid))
            if " keep " in cmd and self.root in cmd:
                try:
                    os.kill(pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
        if getattr(self, "tab_pid", None):
            try:
                os.kill(self.tab_pid, signal.SIGKILL)
                os.waitpid(self.tab_pid, 0)
            except (ProcessLookupError, ChildProcessError):
                pass

    def start_tab(self, name):
        sid = str(uuid.uuid4())
        self.transcript(self.d1, sid)
        self.set_status(sid, "idle")
        env = dict(os.environ, FAKE_SID=sid, FAKE_NAME=name)
        fake = os.path.join(FAKES, "fake_claude.py")
        pid, fd = pty.fork()
        if pid == 0:
            os.chdir(self.work)
            os.execvpe("sh", ["sh", "-c", f"{fake} --model old; echo SHELL-BACK; sleep 60"], env)
        self.tab_pid, self.tab_fd = pid, fd

        def reader():
            while True:
                try:
                    data = os.read(fd, 4096)
                except OSError:
                    return
                if not data:
                    return
                self.out.extend(data)
        threading.Thread(target=reader, daemon=True).start()
        rec_dir = os.path.join(self.d1, "sessions")
        self.assertTrue(util.wait_until(lambda: os.path.isdir(rec_dir) and os.listdir(rec_dir), 10))
        return sid

    def test_adopt_then_hand_off_in_the_same_tab(self):
        sid = self.start_tab("Tabbed")
        svc = self.service()
        svc.refresh(force=True)
        old = registry.scan_claude(svc.cfg)[0]
        tab_tty = keeper.tty_of(old.pid)
        self.assertTrue(tab_tty and tab_tty.startswith("/dev/pts/"))
        plan = launcher.plan_for(svc.cfg, old.pid)
        self.assertEqual(plan.mode, "adopt")
        self.assertEqual(plan.stop_pid, self.tab_pid)

        job = svc.start_switch("claude", "claude-2", "manual", "test")
        self.wait_job(svc)
        item = job.public()["sessions"][0]
        self.assertEqual(item["state"], "moved", item)
        self.assertTrue(item["checks"]["remoteControl"])
        new = registry.scan_claude(svc.cfg)[0]
        self.assertEqual(new.account.id, "claude-2")
        kpid = util.proc_ppid(new.pid)
        self.assertTrue(keeper.is_keeper(util.proc_cmdline(kpid)), util.proc_cmdline(kpid))
        info = util.read_json(os.path.join(svc.cfg.state_dir, "keepers", f"{kpid}.info"))
        self.assertEqual(info["tty"], tab_tty, "not the same terminal")
        self.assertEqual(util.proc_state(self.tab_pid), "T", "the tab's shell is not paused")
        self.assertNotIn(b"SHELL-BACK", bytes(self.out))

        # Second move: a hand-off through the same keeper, same tab.
        job = svc.start_switch("claude", "claude-3", "manual", "test")
        self.wait_job(svc)
        item = job.public()["sessions"][0]
        self.assertEqual(item["state"], "moved", item)
        newer = registry.scan_claude(svc.cfg)[0]
        self.assertEqual(newer.account.id, "claude-3")
        self.assertEqual(util.proc_ppid(newer.pid), kpid, "the hand-off did not use the same keeper")
        moves = [json.loads(l) for l in open(os.path.join(svc.cfg.state_dir, "moves.jsonl"))]
        self.assertEqual([m["launch"]["mode"] for m in moves if m.get("result") == "moved"], ["adopt", "handoff"])

        # The session ends for good: the keeper leaves and the shell resumes.
        os.kill(newer.pid, signal.SIGTERM)
        self.assertTrue(util.wait_until(lambda: b"SHELL-BACK" in bytes(self.out), 10), bytes(self.out)[-300:])
        self.assertTrue(util.wait_until(lambda: not util.proc_alive(kpid, None), 5), "keeper still running")

    def test_shell_is_resumed_when_the_move_fails(self):
        self.start_tab("Tabbed")
        os.environ["FAKE_FAIL_DIR"] = self.d2
        self.addCleanup(os.environ.pop, "FAKE_FAIL_DIR", None)
        svc = self.service()
        svc.refresh(force=True)
        job = svc.start_switch("claude", "claude-2", "manual", "test")
        self.wait_job(svc, timeout=60)
        item = job.public()["sessions"][0]
        self.assertEqual(item["state"], "failed", item)
        self.assertTrue(util.wait_until(lambda: util.proc_state(self.tab_pid) not in ("T", None), 10),
                        "the shell was left paused")

    def test_a_shell_that_will_not_stay_paused_is_never_adopted(self):
        # Like tmux: whatever pauses the tab's shell is undone at once.
        self.start_tab("Tabbed")
        stop = threading.Event()

        def resumer():
            while not stop.is_set():
                if util.proc_state(self.tab_pid) == "T":
                    os.kill(self.tab_pid, signal.SIGCONT)
                time.sleep(0.005)
        threading.Thread(target=resumer, daemon=True).start()
        self.addCleanup(stop.set)
        svc = self.service()
        svc.refresh(force=True)
        old = registry.scan_claude(svc.cfg)[0]
        job = svc.start_switch("claude", "claude-2", "manual", "test")
        self.wait_job(svc)
        item = job.public()["sessions"][0]
        self.assertEqual(item["state"], "failed", item)
        self.assertIn("would not stay paused", item["note"])
        self.assertTrue(util.proc_alive(old.pid, old.proc_start), "the session was stopped anyway")
        self.assertNotEqual(util.proc_state(self.tab_pid), "T")

    @unittest.skipUnless(shutil.which("tmux"), "tmux not installed")
    def test_a_tmux_pane_that_hid_its_tmux_env_moves_in_its_pane(self):
        sock = os.path.join(self.root, "tmux.sock")
        sid = str(uuid.uuid4())
        self.transcript(self.d1, sid)
        self.set_status(sid, "idle")
        fake = os.path.join(FAKES, "fake_claude.py")
        envs = " ".join(f"{k}={shlex.quote(v)}" for k, v in os.environ.items()
                        if k in ("PATH", "HOME", "FAKE_LOG", "FAKE_CTL", "PYTHONPATH") or k.startswith("FAKE_"))
        cmd = f"env -i {envs} FAKE_SID={sid} FAKE_NAME=Paned {fake} --model old; echo SHELL-BACK; sleep 60"
        subprocess.run(["tmux", "-S", sock, "new-session", "-d", "-s", "t", "-c", self.work, cmd], check=True)
        self.addCleanup(subprocess.run, ["tmux", "-S", sock, "kill-server"], capture_output=True)
        rec_dir = os.path.join(self.d1, "sessions")
        self.assertTrue(util.wait_until(lambda: os.path.isdir(rec_dir) and os.listdir(rec_dir), 10))
        self.cfg_data["bins"]["tmux"] = shutil.which("tmux")
        self.write_cfg()
        svc = self.service()
        svc.refresh(force=True)
        old = registry.scan_claude(svc.cfg)[0]
        self.assertEqual(util.proc_env_keys(old.pid, ("TMUX",)), {}, "the session itself has no TMUX")
        plan = launcher.plan_for(svc.cfg, old.pid)
        self.assertEqual(plan.mode, "tmux", "a tmux pane is never adopted (tmux resumes paused panes)")
        self.assertTrue(plan.tmux_pane.startswith("%"))
        job = svc.start_switch("claude", "claude-2", "manual", "test")
        self.wait_job(svc)
        item = job.public()["sessions"][0]
        self.assertEqual(item["state"], "moved", item)
        self.assertEqual(item["launch"]["mode"], "tmux", item)
        new = [x for x in registry.scan_claude(svc.cfg) if x.session_id == sid]
        self.assertTrue(new and new[0].pid != old.pid and new[0].account.id == "claude-2")
        pane_cmd = subprocess.run(["tmux", "-S", sock, "list-panes", "-a", "-F", "#{pane_id} #{pane_pid}"],
                                  capture_output=True, text=True).stdout
        self.assertIn(plan.tmux_pane, pane_cmd, "started in the same pane")

    def test_handoff_files_are_checked(self):
        sd = self.service().cfg.state_dir
        os.makedirs(keeper.launch_dir(sd), exist_ok=True)
        good = os.path.join(keeper.launch_dir(sd), "x.sh")
        with open(good, "w") as f:
            f.write("true\n")
        os.chmod(good, 0o700)
        keeper.write_handoff(sd, 4242, good, "sid")
        self.assertEqual(keeper.take_handoff(sd, 4242), good)
        self.assertIsNone(keeper.take_handoff(sd, 4242), "a hand-off was used twice")
        keeper.write_handoff(sd, 4242, "/tmp/evil.sh", "sid")
        self.assertIsNone(keeper.take_handoff(sd, 4242))
        link = os.path.join(keeper.launch_dir(sd), "l.sh")
        os.symlink(good, link)
        keeper.write_handoff(sd, 4242, link, "sid")
        self.assertIsNone(keeper.take_handoff(sd, 4242), "followed a symlink")
        self.assertFalse(keeper.write_inject(sd, 4242, "/remote-control x\rrm -rf ~"))
        self.assertTrue(keeper.is_keeper(["python3", "/x/cwb-remote", "launch", "abc"]))
        self.assertFalse(keeper.is_keeper(["zsh"]))


if __name__ == "__main__":
    unittest.main()


class PcUsageTests(Env):
    """Usage read on the PC when the tracker (ccpool) is stale: the probe's
    rate_limit_event, under the account's own config dir."""

    def setUp(self):
        super().setUp()
        self.cfg_data["pcUsageMinutes"] = 20
        self.write_cfg()

    def age_pool(self, seconds: float, status: dict | None = None):
        with open(self.pool_json) as f:
            snap = json.load(f)
        for a in snap["accounts"]:
            a["checkedAt"] = util.iso(time.time() - seconds)
            if status and a["id"] in status:
                a["status"] = status[a["id"]]
        with open(self.pool_json, "w") as f:
            json.dump(snap, f)

    def write_rl(self, d, windows: dict):
        with open(os.path.join(d, "fake-rl.json"), "w") as f:
            json.dump(windows, f)

    def view(self, svc, acct_id):
        v = next(v for v in svc.views("claude") if v.id == acct_id)
        return v.public(None, None)

    def probes(self):
        if not os.path.exists(self.fake_log):
            return []
        with open(self.fake_log) as f:
            return [json.loads(x) for x in f if json.loads(x).get("probe")]

    def test_a_stale_tracker_falls_back_to_usage_read_on_the_pc(self):
        reset = time.time() + 3 * 86400
        self.write_rl(self.d1, {"seven_day": {"utilization": 0.62, "resetsAt": reset},
                                "five_hour": {"utilization": 0.3, "resetsAt": reset - 86400}})
        self.age_pool(2 * 86400, status={"pool-a": "reauth"})   # "Needs sign-in", 2 days old
        svc = self.service()
        svc.refresh(force=True)
        svc._pc_usage_thread.join(30)
        pub = self.view(svc, "claude-1")
        self.assertEqual(pub["usageFrom"], "pc")
        by = {w["key"]: w for w in pub["windows"]}
        self.assertEqual(by["week"]["pct"], 62.0)
        self.assertEqual(by["5h"]["pct"], 30.0)
        self.assertEqual(by["week"]["from"], "pc")
        self.assertAlmostEqual(util.parse_iso(by["week"]["resetsAt"]), reset, delta=1)
        self.assertNotEqual(pub["chip"], "needsSignIn", "a working PC login beats the tracker's stale sign-in state")
        self.assertLess(time.time() - util.parse_iso(pub["checkedAt"]), 60, "the age shown is the PC reading's")
        # The probe ran under that account's own dir, with nothing saved and no tools.
        # claude-1 is the default dir (~/.claude): CLAUDE_CONFIG_DIR is left unset for it.
        p = [x for x in self.probes()
             if os.path.realpath(x["configDir"] or os.path.expanduser("~/.claude")) == os.path.realpath(self.d1)]
        self.assertTrue(p)
        argv = p[-1]["argv"]
        for flag in ("--no-session-persistence", "--strict-mcp-config", "stream-json"):
            self.assertIn(flag, argv)
        self.assertEqual(argv[argv.index("--tools") + 1], "")
        self.assertEqual(argv[argv.index("--setting-sources") + 1], "project", "no user hooks run for a probe")

    def test_a_fresh_tracker_is_not_probed(self):
        self.write_rl(self.d1, {"seven_day": {"utilization": 0.9, "resetsAt": time.time() + 3600}})
        svc = self.service()
        svc.refresh(force=True)
        self.assertEqual(svc.pc_usage_due(), [], "all trackers are fresh")
        if svc._pc_usage_thread:
            svc._pc_usage_thread.join(30)
        self.assertEqual(self.probes(), [])
        pub = self.view(svc, "claude-1")
        self.assertEqual(pub["usageFrom"], "tracker")
        self.assertEqual({w["key"]: w["pct"] for w in pub["windows"]}, {"5h": 20, "week": 50})

    def test_a_window_under_its_warning_level_keeps_the_trackers_number(self):
        # The PC reports only windows at a warning level: no 5-hour number.
        self.write_rl(self.d2, {"seven_day": {"utilization": 0.8, "resetsAt": time.time() + 3600}})
        self.age_pool(3 * 3600)
        svc = self.service()
        svc.refresh(force=True)
        svc._pc_usage_thread.join(30)
        pub = self.view(svc, "claude-2")
        by = {w["key"]: w for w in pub["windows"]}
        self.assertEqual((by["week"]["from"], by["week"]["pct"]), ("pc", 80.0))
        self.assertEqual((by["5h"]["from"], by["5h"]["pct"]), ("tracker", 10))
        self.assertEqual(pub["usageFrom"], "mixed")
        self.assertGreater(time.time() - util.parse_iso(pub["checkedAt"]), 3 * 3600 - 60,
                           "the age shown is the oldest reading on the row")

    def test_pre_arm_reads_usage_too_and_a_signed_out_dir_is_never_probed(self):
        self.write_rl(self.d2, {"seven_day": {"utilization": 0.4, "resetsAt": time.time() + 3600}})
        svc = self.service()
        svc.refresh(force=True)
        acct = svc.cfg.account("claude", "claude-2")
        res = svc.prearm_check("claude", acct, force=True)
        self.assertTrue(res["ok"], res)
        self.assertEqual(svc.pc_usage["claude-2"]["windows"][0]["pct"], 40.0)
        # claude-3's dir is signed out: never probed, even when its tracker is stale.
        self.age_pool(2 * 86400)
        self.assertNotIn("claude-3", [a.id for a in svc.pc_usage_due()])
        self.assertNotIn("claude-4", [a.id for a in svc.pc_usage_due()], "pool-only accounts have no dir to read")

    def test_the_stream_parser_keeps_only_usage(self):
        from cwbaccounts import usage
        stream = "\n".join([
            json.dumps({"type": "system", "subtype": "init", "session_id": "s", "apiKeySource": "none"}),
            "not json",
            json.dumps({"type": "rate_limit_event", "rate_limit_info": {
                "status": "allowed_warning", "resetsAt": 1798326000, "utilization": 0.95,
                "unifiedWindows": {"seven_day": {"utilization": 0.95, "resetsAt": 1798326000},
                                   "seven_day_extra": {"utilization": 0.1}},
                "usageScopes": {"others": {"abc": {"utilization": 0}}}}, "session_id": "s"}),
            json.dumps({"type": "result", "subtype": "success", "is_error": False, "result": "OK"}),
        ])
        got = usage.parse_probe_stream(stream)
        self.assertTrue(got["ok"])
        self.assertEqual(got["rate"]["windows"], [{"key": "week", "label": "Weekly", "pct": 95.0,
                                                   "resetsAt": "2026-12-26T23:00:00Z"}])
        self.assertEqual(got["rate"]["under"], ["5h"])
        self.assertNotIn("usageScopes", json.dumps(got))
        self.assertFalse(usage.parse_probe_stream(json.dumps({"type": "result", "subtype": "error_during_execution",
                                                               "is_error": True}))["ok"])
        self.assertIsNone(usage.parse_probe_stream("")["rate"])
