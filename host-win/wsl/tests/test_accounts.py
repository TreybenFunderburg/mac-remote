"""Tests for the accounts helper. Throwaway HOME, fake CLIs, made-up data.

Run: python3 -m unittest discover -s host-win/wsl/tests -v
Nothing here touches a real config dir, token or session.
"""

import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import uuid

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.dirname(HERE))
FAKES = os.path.join(HERE, "fakes")

from cwbaccounts import config, registry, rules, usage, util  # noqa: E402
from cwbaccounts.service import OpError, Service  # noqa: E402

PERSON = "11111111-2222-4333-8444-555555555555"
OTHER = "99999999-2222-4333-8444-555555555555"


def window(key, pct, resets_in_h=24):
    return {"key": key, "label": key, "pct": pct, "resetsAt": util.iso(time.time() + resets_in_h * 3600)}


class Env(unittest.TestCase):
    """A throwaway HOME with four Claude accounts and two Codex accounts."""

    def setUp(self):
        self.root = tempfile.mkdtemp(prefix="cwbacct-test-")
        self.home = os.path.join(self.root, "home")
        os.makedirs(self.home)
        self._old_home = os.environ.get("HOME")
        os.environ["HOME"] = self.home
        os.environ["CLAUDE_CODE_OAUTH_TOKEN"] = "fake-token-that-must-not-reach-a-native-launch"
        os.environ.pop("CLAUDE_CONFIG_DIR", None)
        self.ctl = os.path.join(self.root, "ctl")
        os.makedirs(self.ctl)
        self.fake_log = os.path.join(self.root, "launches.jsonl")
        os.environ["FAKE_CTL"] = self.ctl
        os.environ["FAKE_LOG"] = self.fake_log
        os.environ.pop("FAKE_FAIL_DIR", None)
        self.work = os.path.join(self.root, "work")
        os.makedirs(self.work)
        self.procs = []
        h = self.home
        self.d1 = os.path.join(h, ".claude")
        self.d2 = os.path.join(h, ".claude-accounts", "claude-2")
        self.d3 = os.path.join(h, ".claude-accounts", "claude-3")
        for d in (self.d1, self.d2, self.d3):
            os.makedirs(d)
        for d, pid_ in ((self.d1, "pool-a"), (self.d2, "pool-b")):
            open(os.path.join(d, "fake-login"), "w").close()
            with open(os.path.join(d, "fake-email"), "w") as f:
                f.write(f"{pid_}@example.invalid")
        os.makedirs(os.path.join(h, ".config", "claude-pool", "profiles", "pool-d"))
        with open(os.path.join(h, ".config", "claude-pool", "identity.json"), "w") as f:
            json.dump({"personId": PERSON, "name": "Tester"}, f)
        self.pool_json = os.path.join(self.root, "pool.json")
        os.environ["FAKE_CCPOOL_JSON"] = self.pool_json
        self.set_pool({"pool-a": [window("5h", 20), window("week", 50, 48)],
                       "pool-b": [window("5h", 10), window("week", 30, 72)],
                       "pool-c": [window("5h", 0), window("week", 5, 24)],
                       "pool-d": [window("5h", 0), window("week", 40, 100)]})
        self.c1 = os.path.join(h, ".codex")
        self.c2 = os.path.join(h, ".codex-accounts", "codex-2")
        os.makedirs(self.c1)
        open(os.path.join(self.c1, "fake-auth"), "w").close()
        self.cfg_path = os.path.join(h, ".config", "cwb-remote", "accounts.json")
        self.cfg_data = {
            "claude": {"accounts": [
                {"id": "claude-1", "configDir": "~/.claude", "poolId": "pool-a"},
                {"id": "claude-2", "configDir": "~/.claude-accounts/claude-2", "poolId": "pool-b"},
                {"id": "claude-3", "configDir": "~/.claude-accounts/claude-3", "poolId": "pool-c"},
                {"id": "claude-4", "poolId": "pool-d"},
            ], "autoSwitch": "ask", "sharedFrom": os.path.join(self.root, "shared")},
            "codex": {"accounts": [{"id": "codex-1", "home": "~/.codex"},
                                   {"id": "codex-2", "home": "~/.codex-accounts/codex-2"}],
                      "sharedHome": "~/.codex"},
            "switch": {"idleWaitMinutes": 0.2, "spacingSeconds": 0.3, "exitWaitSeconds": 5,
                       "verifySeconds": 6, "cooldownMinutes": 0, "remoteControlSeconds": 4,
                       "busyRetryMinutes": 1},
            "launcher": {"mode": "exec"},
            "bins": {"claude": os.path.join(FAKES, "fake_claude.py"), "codex": os.path.join(FAKES, "fake_codex.py"),
                     "ccpool": os.path.join(FAKES, "fake_ccpool.py")},
            "codexProcessNames": ["fake_codex.py"],
            "pollSeconds": 0, "authCheckSeconds": 0, "pcUsageMinutes": 0,
        }
        with open(os.path.join(h, ".claude.json"), "w") as f:
            json.dump({"hasCompletedOnboarding": True, "oauthAccount": {"emailAddress": "someone@example.invalid"},
                       "projects": {self.root: {"hasTrustDialogAccepted": True}}}, f)
        os.makedirs(os.path.join(self.root, "shared", "skills"))
        with open(os.path.join(self.root, "shared", "CLAUDE.md"), "w") as f:
            f.write("shared notes\n")
        self.write_cfg()
        self.events = []
        self.logs = []
        self._ev_mu = threading.Lock()

    def tearDown(self):
        # Detached movers (move-one) outlive the test that started them: stop
        # them first, so they start nothing after this.
        for d in os.listdir("/proc"):
            if not d.isdigit() or int(d) == os.getpid():
                continue
            try:
                with open(f"/proc/{d}/cmdline", "rb") as f:
                    cmd = f.read().decode(errors="replace")
            except OSError:
                continue
            if "move-one" in cmd and self.root in cmd:
                try:
                    os.kill(int(d), signal.SIGKILL)
                except (ProcessLookupError, PermissionError):
                    pass
        time.sleep(0.1)
        pids = set(p.pid for p in self.procs)
        if os.path.exists(self.fake_log):
            with open(self.fake_log) as f:
                for line in f:
                    rec = json.loads(line)
                    # Probe runs exited long ago: their pid may belong to
                    # someone else now. Sessions are checked by command line.
                    if rec.get("probe"):
                        continue
                    if "fake_claude" in " ".join(util.proc_cmdline(rec["pid"])):
                        pids.add(rec["pid"])
        for pid in pids:
            try:
                os.kill(pid, signal.SIGKILL)
            except (ProcessLookupError, PermissionError):
                pass
        for p in self.procs:
            try:
                p.wait(timeout=2)
            except Exception:
                pass
        if self._old_home is not None:
            os.environ["HOME"] = self._old_home
        os.environ.pop("CLAUDE_CODE_OAUTH_TOKEN", None)
        shutil.rmtree(self.root, ignore_errors=True)

    # ---- helpers ----
    def write_cfg(self):
        os.makedirs(os.path.dirname(self.cfg_path), exist_ok=True)
        with open(self.cfg_path, "w") as f:
            json.dump(self.cfg_data, f)
        os.chmod(self.cfg_path, 0o600)

    def set_pool(self, windows: dict, others: dict | None = None, status: dict | None = None):
        accts = []
        for pid_, w in windows.items():
            accts.append({"id": pid_, "provider": "claude", "email": f"{pid_}@example.invalid",
                          "label": f"Real Name {pid_}", "status": (status or {}).get(pid_, "ok"),
                          "plan": "Max 20x", "windows": w, "checkedAt": util.iso(time.time()),
                          "presence": [{"personId": o} for o in (others or {}).get(pid_, [])],
                          "currentUsers": [{"personId": PERSON}] if pid_ == "pool-a" else []})
        with open(self.pool_json, "w") as f:
            json.dump({"accounts": accts, "fetchedAt": util.iso(time.time())}, f)

    def service(self):
        cfg = config.load(self.cfg_path)

        def out(ev):
            with self._ev_mu:
                self.events.append(ev)
        return Service(cfg, out=out, log=self.logs.append)

    def transcript(self, root, sid, model="claude-test-model-1", pmode="acceptEdits", extra=()):
        d = os.path.join(root, "projects", "-tmp-work")
        os.makedirs(d, exist_ok=True)
        path = os.path.join(d, f"{sid}.jsonl")
        lines = [{"type": "permission-mode", "permissionMode": pmode, "sessionId": sid},
                 {"type": "user", "message": {"role": "user", "content": "hello"}, "sessionId": sid,
                  "permissionMode": pmode, "timestamp": util.iso(time.time() - 60)},
                 {"type": "assistant", "message": {"role": "assistant", "model": model,
                                                   "content": [{"type": "text", "text": "hi"}]},
                  "sessionId": sid, "timestamp": util.iso(time.time() - 50)}] + list(extra)
        with open(path, "w") as f:
            for l in lines:
                f.write(json.dumps(l) + "\n")
        return path

    def start_claude(self, config_dir, name, status="idle", extra_args=(), transcript=True):
        sid = str(uuid.uuid4())
        if transcript:
            self.transcript(config_dir, sid)
        with open(os.path.join(self.ctl, f"{sid}.status"), "w") as f:
            f.write(status)
        env = dict(os.environ, FAKE_SID=sid, FAKE_NAME=name)
        if os.path.realpath(config_dir) != os.path.realpath(self.d1):
            env["CLAUDE_CONFIG_DIR"] = config_dir
        p = subprocess.Popen([os.path.join(FAKES, "fake_claude.py"), "--model", "old-model",
                              "--dangerously-skip-permissions", *extra_args], env=env, cwd=self.work,
                             stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        self.procs.append(p)
        rec = os.path.join(config_dir, "sessions", f"{p.pid}.json")
        self.assertTrue(util.wait_until(lambda: os.path.exists(rec), 5), "fake session did not register")
        return sid, p

    def set_status(self, sid, status):
        with open(os.path.join(self.ctl, f"{sid}.status"), "w") as f:
            f.write(status)

    def launches(self):
        if not os.path.exists(self.fake_log):
            return []
        with open(self.fake_log) as f:
            return [json.loads(l) for l in f]

    def wait_job(self, svc, provider="claude", timeout=40):
        end = time.time() + timeout
        while time.time() < end:
            if provider not in svc.jobs:
                return
            time.sleep(0.2)
        self.fail("switch did not finish")

    def all_logs(self):
        return "\n".join(self.logs) + "\n" + json.dumps(self.events)


class ConfigTests(Env):
    def test_default_labels_and_kinds(self):
        cfg = config.load(self.cfg_path)
        labels = [a.label for a in cfg.accounts["claude"]]
        self.assertEqual(labels, ["Claude 1", "Claude 2", "Claude 3", "Claude 4"])
        self.assertEqual([a.label for a in cfg.accounts["codex"]], ["Codex 1", "Codex 2"])
        a1 = cfg.account("claude", "claude-1")
        self.assertTrue(a1.is_default_dir)
        self.assertEqual(a1.env(), {"CLAUDE_CONFIG_DIR": None})
        self.assertEqual(cfg.account("claude", "claude-2").env(), {"CLAUDE_CONFIG_DIR": self.d2})
        self.assertFalse(cfg.account("claude", "claude-4").native)

    def test_rejects_secrets_and_bad_values(self):
        for bad in ({"email": "a@b.c"}, {"token": "x"}, {"label": "x" * 65}):
            data = json.loads(json.dumps(self.cfg_data))
            data["claude"]["accounts"][0].update(bad)
            with self.assertRaises(config.ConfigError):
                config.Config(data)
        data = json.loads(json.dumps(self.cfg_data))
        data["claude"]["preArm"] = 100
        data["claude"]["threshold"] = 90
        with self.assertRaises(config.ConfigError):
            config.Config(data)

    def test_refuses_world_writable_config(self):
        os.chmod(self.cfg_path, 0o666)
        with self.assertRaises(config.ConfigError):
            config.load(self.cfg_path)


class ParsingTests(Env):
    def test_carried_args(self):
        argv = ["claude", "--model", "opus", "--permission-mode", "plan", "--add-dir", "/a", "/b",
                "--dangerously-skip-permissions", "--resume", "abc", "-n", "demo", "--remote-control", "RC",
                "old prompt"]
        carried, facts = registry.claude_carried_args(argv)
        self.assertEqual(facts["model"], "opus")
        self.assertEqual(facts["permissionMode"], "plan")
        self.assertEqual(facts["name"], "demo")
        self.assertIn("--dangerously-skip-permissions", carried)
        self.assertIn("--add-dir", carried)
        for gone in ("--resume", "abc", "old prompt", "--model", "--permission-mode", "--remote-control"):
            self.assertNotIn(gone, carried)
        self.assertEqual(registry.codex_carried_args(["codex", "-m", "gpt-x", "resume", "id", "--search", "hi"]),
                         ["-m", "gpt-x", "--search"])

    def test_transcript_facts_and_limit(self):
        sid = str(uuid.uuid4())
        err = {"type": "assistant", "isApiErrorMessage": True, "error": "rate_limit",
               "timestamp": util.iso(time.time()),
               "message": {"role": "assistant", "model": "<synthetic>",
                           "content": [{"type": "text", "text": "You've hit your session limit · resets 5pm"}]}}
        path = self.transcript(self.d1, sid, model="claude-m", pmode="plan", extra=[err])
        f = registry.transcript_facts(path)
        self.assertEqual(f.model, "claude-m")
        self.assertEqual(f.permission_mode, "plan")
        self.assertTrue(f.ended_on_limit)
        self.assertIsNotNone(f.limit_error_at)
        path2 = self.transcript(self.d1, str(uuid.uuid4()))
        self.assertFalse(registry.transcript_facts(path2).ended_on_limit)

    def test_pool_drops_emails_and_counts_others(self):
        self.set_pool({"pool-a": [window("week", 10)], "pool-b": [window("week", 10)]},
                      others={"pool-b": [OTHER, PERSON]})
        cfg = config.load(self.cfg_path)
        pool = usage.fetch_pool(cfg)
        blob = json.dumps(pool)
        self.assertNotIn("example.invalid", blob)
        self.assertNotIn("Real Name", blob)
        self.assertEqual(pool["pool-a"]["othersUsing"], 0)
        self.assertEqual(pool["pool-b"]["othersUsing"], 1)

    def test_codex_usage_from_rollout(self):
        d = os.path.join(self.c1, "sessions", "2026", "12", "22")
        os.makedirs(d)
        tid = str(uuid.uuid4())
        with open(os.path.join(d, f"rollout-x-{tid}.jsonl"), "w") as f:
            f.write(json.dumps({"type": "session_meta", "payload": {"id": tid, "creator_account_id": "acct-9"}}) + "\n")
            f.write(json.dumps({"timestamp": util.iso(time.time()), "type": "event_msg", "payload": {
                "type": "token_count", "rate_limits": {
                    "primary": {"used_percent": 42.0, "window_minutes": 300, "resets_at": int(time.time()) + 3600},
                    "secondary": {"used_percent": 97.5, "window_minutes": 10080, "resets_at": int(time.time()) + 86400},
                    "rate_limit_reached_type": None}}}) + "\n")
        cfg = config.load(self.cfg_path)
        self.assertEqual(usage.codex_usage(cfg, {}), {}, "a creator id with no account maps to nobody")
        u = usage.codex_usage(cfg, {"codexAccountIds": {"codex-1": "acct-9"}})
        self.assertEqual([w["key"] for w in u["codex-1"]["windows"]], ["5h", "week"])
        self.assertEqual(u["codex-1"]["windows"][1]["pct"], 97.5)
        self.assertFalse(u["codex-1"]["limitReached"])

    def test_codex_usage_goes_to_the_account_running_the_thread(self):
        """A thread created on Codex 1 and moved to Codex 2: lines written
        after the move are Codex 2's limits, older ones stay Codex 1's."""
        d = os.path.join(self.c1, "sessions", "2026", "12", "22")
        os.makedirs(d)
        tid = str(uuid.uuid4())
        t0 = time.time() - 3600
        moved_at = time.time() - 600

        def tc(ts, pct):
            return json.dumps({"timestamp": util.iso(ts), "type": "event_msg", "payload": {
                "type": "token_count", "rate_limits": {
                    "primary": {"used_percent": pct, "window_minutes": 10080, "resets_at": int(time.time()) + 86400}}}})
        with open(os.path.join(d, f"rollout-x-{tid}.jsonl"), "w") as f:
            f.write(json.dumps({"type": "session_meta", "payload": {"id": tid, "creator_account_id": "acct-1"}}) + "\n")
            f.write(tc(t0 + 60, 30.0) + "\n")
            f.write(tc(moved_at + 60, 80.0) + "\n")
        cfg = config.load(self.cfg_path)
        state = {"codexAccountIds": {"codex-1": "acct-1"},
                 "codexThreadOwner": {tid: [{"account": "codex-1", "since": t0}, {"account": "codex-2", "since": moved_at}]}}
        u = usage.codex_usage(cfg, state)
        self.assertEqual(u["codex-2"]["windows"][0]["pct"], 80.0, u)
        self.assertEqual(u["codex-1"]["windows"][0]["pct"], 30.0, u)
        # Before the fix both lines counted for the creator's account.
        old = usage.codex_usage(cfg, {"codexAccountIds": {"codex-1": "acct-1"}})
        self.assertEqual(list(old), ["codex-1"])

    def test_claude_json_merge_keeps_the_cli_writes(self):
        """The CLI writes .claude.json while we add our keys: its write must survive."""
        path = os.path.join(self.d2, ".claude.json")
        with open(path, "w") as f:
            json.dump({"numStartups": 1}, f)
        calls = []

        def fn(d):
            calls.append(dict(d))
            if len(calls) == 1:
                # Another program writes the file between our read and our rename.
                with open(path, "w") as f:
                    json.dump({"numStartups": 2, "cliKey": "kept"}, f)
            d["hasCompletedOnboarding"] = True
            return True
        self.assertTrue(util.merge_update_json(path, fn))
        data = json.load(open(path))
        self.assertEqual(data, {"numStartups": 2, "cliKey": "kept", "hasCompletedOnboarding": True})
        self.assertEqual(len(calls), 2, "it re-read and applied again")

    def test_alert_keys_are_pruned(self):
        from cwbaccounts.service import prune_alerts, ALERT_KEEP_MAX
        old = util.iso(time.time() - 40 * 86400)
        alerts = {f"k{i}": util.iso(time.time() - i) for i in range(ALERT_KEEP_MAX + 50)}
        alerts["ancient"] = old
        prune_alerts(alerts)
        self.assertNotIn("ancient", alerts)
        self.assertEqual(len(alerts), ALERT_KEEP_MAX)
        self.assertIn("k0", alerts, "the newest are kept")

    def test_concurrent_refreshes_share_one_run(self):
        svc = self.service()
        running, peak, calls = [0], [0], [0]
        mu = threading.Lock()
        real = usage.fetch_pool

        def slow(cfg, emails=None):
            with mu:
                running[0] += 1
                calls[0] += 1
                peak[0] = max(peak[0], running[0])
            time.sleep(0.5)
            try:
                return real(cfg, emails)
            finally:
                with mu:
                    running[0] -= 1
        usage.fetch_pool = slow
        try:
            ts = [threading.Thread(target=svc.refresh, kwargs={"force": True}) for _ in range(6)]
            for t in ts:
                t.start()
            for t in ts:
                t.join(30)
        finally:
            usage.fetch_pool = real
        self.assertEqual(peak[0], 1, "two refreshes ran at once")
        self.assertLess(calls[0], 6, "every caller ran its own refresh")


class RuleTests(unittest.TestCase):
    def v(self, id_, week, h5=0, reset_h=24, floor=10, **kw):
        v = rules.AccountView(id=id_, label=id_, provider="claude", kind="native", signed_in=True, status="ok",
                              windows=[window("5h", h5), window("week", week, reset_h)], **kw)
        return rules.evaluate(v, ["5h", "week"], 100, 900, room_floor=floor)

    def test_best_is_the_soonest_weekly_reset(self):
        # Unused allowance expires at reset: the week that resets first wins,
        # even with less room left.
        views = [self.v("a", 20, reset_h=100), self.v("b", 30, reset_h=10), self.v("c", 60, reset_h=50)]
        self.assertEqual(rules.pick_best(views, {}).id, "b")
        # A maxed 5-hour window takes it out, whatever its week.
        views = [self.v("a", 20, reset_h=100), self.v("b", 30, h5=100, reset_h=10)]
        self.assertEqual(rules.pick_best(views, {}).id, "a")
        self.assertEqual(views[1].chip, "maxed")

    def test_room_floor_skips_nearly_full_accounts(self):
        views = [self.v("a", 20, reset_h=100), self.v("b", 95, reset_h=1)]
        # b resets first but has only 5% left: under the default 10% floor.
        self.assertEqual(rules.pick_best(views, {}).id, "a")
        self.assertEqual(views[1].chip, "low")
        # The floor is configurable: at 3% b is allowed and resets first.
        views = [self.v("a", 20, reset_h=100, floor=3), self.v("b", 95, reset_h=1, floor=3)]
        self.assertEqual(rules.pick_best(views, {}).id, "b")

    def test_ties_go_to_more_room_then_the_drag_order(self):
        views = [self.v("a", 40, reset_h=24, rank=0), self.v("b", 10, reset_h=24, rank=1),
                 self.v("c", 10, reset_h=24, rank=2)]
        # Same reset: more room wins (b and c have 90% left).
        # b and c tie on room: the drag order decides.
        self.assertEqual(rules.pick_best(views, {}).id, "b")
        views[1].rank, views[2].rank = 2, 1
        self.assertEqual(rules.pick_best(views, {}).id, "c")
        # The drag order never beats an earlier reset.
        views = [self.v("a", 10, reset_h=48, rank=0), self.v("b", 50, reset_h=12, rank=5)]
        self.assertEqual(rules.pick_best(views, {}).id, "b")
        # Skipped ids (a failed pre-arm) are never picked.
        self.assertEqual(rules.pick_best(views, {}, skip={"b"}).id, "a")

    def test_a_pin_wins_while_it_has_room(self):
        views = [self.v("a", 10, reset_h=100), self.v("b", 10, reset_h=1)]
        self.assertEqual(rules.pick_best(views, {}, pin="a").id, "a")
        views = [self.v("a", 100, reset_h=100), self.v("b", 10, reset_h=1)]
        self.assertEqual(rules.pick_best(views, {}, pin="a").id, "b", "a maxed pin falls back to the rule")
        r = rules.next_reason(views[1], "a")
        self.assertEqual((r["account"], r["why"], r["left"]), ("b", "soonestReset", 90.0))
        self.assertIsNotNone(r["resetsAt"])
        self.assertEqual(rules.next_reason(views[1], "b")["why"], "pinned")

    def test_a_passed_reset_means_full_room_again(self):
        # Read at 100% with a reset an hour ago: eligible again, with full room,
        # and its next reset a week after the one that passed.
        v = self.v("a", 100, reset_h=-1)
        self.assertTrue(v.eligible, v.reason)
        self.assertEqual(v.headroom, 100.0)
        self.assertAlmostEqual(v.resets_week, time.time() - 3600 + 7 * 86400, delta=5)
        self.assertEqual(rules.pick_best([v, self.v("b", 10, reset_h=200)], {}).id, "a")

    def test_pool_only_accounts_are_never_picked(self):
        v = rules.AccountView(id="p", label="p", provider="claude", kind="pool", signed_in=None, status="ok",
                              windows=[window("5h", 0), window("week", 0, 1)])
        rules.evaluate(v, ["5h", "week"], 100, 900)
        self.assertIsNone(rules.pick_best([v], {}), "not signed in on the PC")
        self.assertEqual(rules.pick_best([v, self.v("b", 50, reset_h=100)], {}).id, "b")

    def test_has_room_badge_and_login_warning(self):
        v = self.v("a", 20)
        v.login_expires_at = time.time() + 5 * 86400
        pub = v.public(None, None)
        self.assertTrue(pub["hasRoom"])
        self.assertTrue(pub["loginWarn"])
        self.assertFalse(rules.login_warn(time.time() + 11 * 86400))
        self.assertFalse(self.v("m", 100).public(None, None)["hasRoom"])

    def test_excludes_maxed_others_unsigned_low(self):
        views = [self.v("max", 100), self.v("busy", 0, others_using=1), self.v("low", 95),
                 self.v("unsigned", 0)]
        views[3].signed_in = False
        rules.evaluate(views[3], ["5h", "week"], 100, 900)
        self.assertIsNone(rules.pick_best(views, {}))
        self.assertEqual([v.chip for v in views], ["maxed", "inUse", "low", "needsSignIn"])
        self.assertTrue(views[0].maxed)

    def test_threshold_and_limit_signal(self):
        v = rules.AccountView(id="t", label="t", provider="claude", kind="native", signed_in=True, status="ok",
                              windows=[window("week", 91)])
        rules.evaluate(v, ["week"], 90, 900)
        self.assertTrue(v.maxed)
        w = rules.AccountView(id="s", label="s", provider="claude", kind="native", signed_in=True, status="ok",
                              windows=[window("week", 10)], limit_signal_at=time.time() - 10)
        rules.evaluate(w, ["week"], 100, 900)
        self.assertTrue(w.maxed)


class SwitchTests(Env):
    def test_switch_all_moves_idle_waits_for_busy_keeps_model_and_rc(self):
        a, _ = self.start_claude(self.d1, "Alpha", "idle")
        b, _ = self.start_claude(self.d1, "Bravo", "busy")
        c, _ = self.start_claude(self.d1, "Charlie", "waiting")
        svc = self.service()
        svc.refresh(force=True)
        self.assertEqual(svc.snapshot()["claude"]["sessions"], 3)
        job = svc.start_switch("claude", "claude-2", "limit", "test", pct=100)

        def states():
            return {i["name"]: i["state"] for i in job.public()["sessions"]}
        # Busy session must not be touched while busy.
        self.assertTrue(util.wait_until(lambda: states().get("Alpha") == "moved" and states().get("Charlie") == "moved",
                                        40, 0.2), states())
        states = states()
        self.assertEqual(states["Alpha"], "moved")
        self.assertEqual(states["Charlie"], "moved")
        self.assertEqual(states["Bravo"], "waiting-turn")
        self.set_status(b, "idle")
        self.wait_job(svc)
        self.assertEqual(job.state, "done")
        st = svc.state.read()
        self.assertEqual(st["claude"]["active"], "claude-2")
        relaunch = [l for l in self.launches() if "--resume" in l["argv"]]
        self.assertEqual(len(relaunch), 3)
        for l in relaunch:
            argv = l["argv"]
            self.assertEqual(l["configDir"], self.d2)
            self.assertEqual(l["tokenVars"], [], "a token variable reached a native launch")
            t = argv[argv.index("--resume") + 1]
            self.assertTrue(t.startswith(self.d1 + "/projects/"), t)   # the original transcript, by absolute path
            self.assertEqual(argv[argv.index("--model") + 1], "claude-test-model-1")
            self.assertEqual(argv[argv.index("--permission-mode") + 1], "acceptEdits")
            self.assertIn("--dangerously-skip-permissions", argv)
            self.assertIn("--remote-control", argv)
            self.assertIn("moved from Claude 1 to Claude 2", argv[-1])
            self.assertEqual(l["cwd"], self.work)
        by_name = {l["argv"][l["argv"].index("--remote-control") + 1]: l for l in relaunch}
        self.assertIn("ask it again", by_name["Charlie"]["argv"][-1])
        self.assertIn("reply only 'ready'", by_name["Alpha"]["argv"][-1])
        # Old processes are gone; new ones live in claude-2's registry.
        live = registry.scan_claude(svc.cfg)
        self.assertEqual(sorted(s.account.id for s in live), ["claude-2"] * 3)
        moves = [json.loads(l) for l in open(os.path.join(svc.cfg.state_dir, "moves.jsonl"))]
        results = [m["result"] for m in moves if m.get("result")]
        self.assertEqual(results, ["moved"] * 3)
        self.assertNotIn("example.invalid", self.all_logs())
        # Claude 2's dir got first-run state and the work folder's trust, and nothing else.
        st2 = json.load(open(os.path.join(self.d2, ".claude.json")))
        self.assertIs(st2["hasCompletedOnboarding"], True)
        self.assertIs(st2["projects"][self.work]["hasTrustDialogAccepted"], True)
        self.assertNotIn("oauthAccount", st2)

    def test_untrusted_folder_is_not_trusted_for_the_new_account(self):
        with open(os.path.join(self.home, ".claude.json"), "w") as f:
            json.dump({"projects": {}}, f)
        self.start_claude(self.d1, "Alpha", "idle")
        svc = self.service()
        svc.refresh(force=True)
        job = svc.start_switch("claude", "claude-2", "manual", "test")
        self.wait_job(svc)
        item = job.public()["sessions"][0]
        self.assertEqual(item["state"], "moved")
        self.assertIn("not trusted on the old account", item["note"])
        st2 = json.load(open(os.path.join(self.d2, ".claude.json")))
        self.assertNotIn(self.work, st2.get("projects", {}))

    def test_still_busy_is_reported_never_killed_until_forced(self):
        b, p = self.start_claude(self.d1, "Busy", "busy")
        svc = self.service()
        svc.refresh(force=True)
        job = svc.start_switch("claude", "claude-2", "manual", "test")
        self.assertTrue(util.wait_until(
            lambda: [i["state"] for i in job.public()["sessions"]] == ["still-busy"], 20))
        self.assertIsNone(p.poll(), "a busy session was killed")
        self.assertTrue(job.force(b))
        self.wait_job(svc)
        self.assertEqual(job.public()["sessions"][0]["state"], "moved")
        last = [l for l in self.launches() if "--resume" in l["argv"]][-1]
        self.assertIn("cut your last turn short", last["argv"][-1])

    def test_two_writer_guards(self):
        a, p = self.start_claude(self.d1, "Alpha", "busy")
        svc = self.service()
        svc.refresh(force=True)
        job = svc.start_switch("claude", "claude-2", "manual", "test")
        with self.assertRaises(OpError):
            svc.start_switch("claude", "claude-2", "manual", "test")       # same helper
        other = self.service()
        other.refresh(force=True)
        with self.assertRaises(OpError) as cm:
            other.start_switch("claude", "claude-4", "manual", "test")     # second writer
        self.assertIn("another switch is running", str(cm.exception))
        job.cancel()
        self.wait_job(svc)
        # A process holding the transcript open blocks the move, and the
        # session is left running (not stopped).
        transcript = registry.find_transcript(svc.cfg, a)
        holder = subprocess.Popen([sys.executable, "-c", f"f=open({transcript!r}); import time; time.sleep(60)"])
        self.procs.append(holder)
        time.sleep(0.5)
        self.set_status(a, "idle")
        job2 = svc.start_switch("claude", "claude-2", "manual", "test")
        self.wait_job(svc)
        item = job2.public()["sessions"][0]
        self.assertEqual(item["state"], "failed")
        self.assertIn("two-writer guard", item["note"])
        self.assertIsNone(p.poll(), "the guarded session was stopped")

    def test_failed_start_goes_back_to_old_account(self):
        os.environ["FAKE_FAIL_DIR"] = self.d2
        a, _ = self.start_claude(self.d1, "Alpha", "idle")
        svc = self.service()
        svc.refresh(force=True)
        job = svc.start_switch("claude", "claude-2", "manual", "test")
        self.wait_job(svc)
        item = job.public()["sessions"][0]
        self.assertEqual(item["state"], "failed")
        self.assertIn("restarted on the old account", item["note"])
        live = registry.scan_claude(svc.cfg)
        self.assertEqual([(s.session_id, s.account.id) for s in live], [(a, "claude-1")])
        self.assertEqual(job.state, "partial")

    def test_slow_start_is_never_restarted_on_the_old_account(self):
        # The new start registers after verifySeconds (6 s): a second start on
        # the old account would make two writers on one conversation.
        os.environ["FAKE_SLOW_DIR"] = self.d2
        os.environ["FAKE_SLOW_SECONDS"] = "9"
        self.addCleanup(os.environ.pop, "FAKE_SLOW_DIR", None)
        self.addCleanup(os.environ.pop, "FAKE_SLOW_SECONDS", None)
        a, _ = self.start_claude(self.d1, "Alpha", "idle")
        svc = self.service()
        svc.refresh(force=True)
        job = svc.start_switch("claude", "claude-2", "manual", "test")
        self.wait_job(svc)
        item = job.public()["sessions"][0]
        self.assertEqual(item["state"], "failed")
        self.assertIn("two-writer guard", item["note"])
        resumes = [l for l in self.launches() if "--resume" in l["argv"]]
        self.assertEqual([l["configDir"] for l in resumes], [self.d2], "started again on the old account too")
        cfg = svc.cfg
        self.assertTrue(util.wait_until(lambda: len(registry.scan_claude(cfg)) == 1, 10))
        self.assertEqual([(s.session_id, s.account.id) for s in registry.scan_claude(cfg)], [(a, "claude-2")])

    def test_wt_semicolons_are_escaped(self):
        from cwbaccounts import launcher
        self.assertEqual(launcher.wt_arg("a;b ; new-tab cmd"), "a\\;b \\; new-tab cmd")
        self.assertEqual(launcher.wt_arg("/home/u/plain"), "/home/u/plain")

    def test_pool_only_target_drops_remote_control(self):
        a, _ = self.start_claude(self.d1, "Alpha", "idle")
        svc = self.service()
        svc.refresh(force=True)
        job = svc.start_switch("claude", "claude-4", "manual", "test")
        self.wait_job(svc)
        self.assertEqual(job.public()["sessions"][0]["state"], "moved")
        last = [l for l in self.launches() if "--resume" in l["argv"]][-1]
        self.assertNotIn("--remote-control", last["argv"])
        self.assertTrue(last["configDir"].endswith("/profiles/pool-d"))

    def test_cannot_switch_to_unsigned_account(self):
        svc = self.service()
        svc.refresh(force=True)
        with self.assertRaises(OpError):
            svc.start_switch("claude", "claude-3", "manual", "test")


@unittest.skipUnless(shutil.which("tmux"), "tmux not installed")
class TmuxTests(Env):
    def test_moves_in_the_same_tmux_pane(self):
        # A unix socket path must be short (108 bytes), so not under the test root.
        sockdir = tempfile.mkdtemp(prefix="cwbt-", dir="/tmp")
        self.addCleanup(shutil.rmtree, sockdir, True)
        sock = os.path.join(sockdir, "s")
        tm = ["tmux", "-S", sock]
        env = dict(os.environ, SHELL="/bin/sh")
        subprocess.run(tm + ["-f", "/dev/null", "new-session", "-d", "-s", "t", "-x", "120", "-y", "30", "/bin/sh"],
                       env=env, check=True)
        try:
            sid = str(uuid.uuid4())
            self.transcript(self.d1, sid)
            self.set_status(sid, "idle")
            pane = subprocess.run(tm + ["display-message", "-p", "-t", "t", "#{pane_id}"], capture_output=True,
                                  text=True, check=True).stdout.strip()
            cmd = (f"FAKE_SID={sid} FAKE_NAME=Tmuxed {os.path.join(FAKES, 'fake_claude.py')} --model old")
            subprocess.run(tm + ["send-keys", "-t", pane, "-l", cmd], check=True)
            subprocess.run(tm + ["send-keys", "-t", pane, "Enter"], check=True)
            cfg = config.load(self.cfg_path)
            self.assertTrue(util.wait_until(lambda: len(registry.scan_claude(cfg)) == 1, 10))
            old = registry.scan_claude(cfg)[0]
            self.cfg_data["launcher"] = {"mode": "tmux"}
            self.write_cfg()
            svc = self.service()
            svc.refresh(force=True)
            job = svc.start_switch("claude", "claude-2", "manual", "test")
            self.wait_job(svc)
            item = job.public()["sessions"][0]
            self.assertEqual(item["state"], "moved", item)
            new = registry.scan_claude(svc.cfg)[0]
            self.assertNotEqual(new.pid, old.pid)
            self.assertEqual(new.account.id, "claude-2")
            self.assertEqual(util.proc_env_keys(new.pid, ("TMUX_PANE",)).get("TMUX_PANE"), pane,
                             "not started again in the same pane")
            moves = [json.loads(l) for l in open(os.path.join(svc.cfg.state_dir, "moves.jsonl"))]
            self.assertEqual([m["launch"] for m in moves if m.get("result")][-1], {"mode": "tmux", "where": "same pane"})
        finally:
            subprocess.run(tm + ["kill-server"], capture_output=True)


class TriggerTests(Env):
    def test_auto_mode_switches_when_active_hits_100(self):
        self.cfg_data["claude"]["autoSwitch"] = "auto"
        self.write_cfg()
        self.set_pool({"pool-a": [window("5h", 100), window("week", 70)],
                       "pool-b": [window("5h", 5), window("week", 20, 30)],
                       "pool-c": [window("week", 0)], "pool-d": [window("week", 60)]})
        a, _ = self.start_claude(self.d1, "Alpha", "idle")
        svc = self.service()
        svc.refresh(force=True)
        svc.check_triggers()
        self.assertIn("claude", svc.jobs)
        self.wait_job(svc)
        self.assertEqual(svc.state.read()["claude"]["active"], "claude-2")
        self.assertTrue(any(e.get("kind") == "switchStarted" for e in self.events))
        # Claude 3 is not signed in, so it was never a target.
        self.assertTrue(all(l["configDir"] != self.d3 for l in self.launches()))

    def test_ask_mode_suggests_then_accepts(self):
        self.set_pool({"pool-a": [window("week", 100)], "pool-b": [window("week", 10)],
                       "pool-c": [window("week", 0)], "pool-d": [window("week", 0)]},
                      others={"pool-d": [OTHER]})
        svc = self.service()
        svc.refresh(force=True)
        svc.check_triggers()
        self.assertNotIn("claude", svc.jobs)
        sug = svc.snapshot()["suggestions"]["claude"]
        self.assertEqual((sug["from"], sug["to"]), ("claude-1", "claude-2"))
        alerts = [e for e in self.events if e.get("kind") == "switchSuggested"]
        self.assertEqual(len(alerts), 1)
        svc.check_triggers()   # the same alert is not sent twice
        self.assertEqual(len([e for e in self.events if e.get("kind") == "switchSuggested"]), 1)
        r = svc.handle({"id": "1", "op": "answerSuggestion", "provider": "claude", "accept": True})
        self.assertTrue(r["ok"], r)
        self.wait_job(svc)
        self.assertEqual(svc.state.read()["claude"]["active"], "claude-2")

    def test_fast_signal_from_transcript_and_pre_arm(self):
        sid, _ = self.start_claude(self.d1, "Alpha", "idle")
        # Written after the session started (an older error belongs to the account it ran on before).
        err = {"type": "assistant", "isApiErrorMessage": True, "timestamp": util.iso(time.time() + 1),
               "message": {"role": "assistant", "model": "<synthetic>",
                           "content": [{"type": "text", "text": "You've hit your limit · resets 3am"}]}}
        path = registry.find_transcript(config.load(self.cfg_path), sid)
        with open(path, "a") as f:
            f.write(json.dumps(err) + "\n")
        svc = self.service()
        svc.refresh(force=True)
        snap = svc.snapshot()
        a1 = next(a for a in snap["claude"]["accounts"] if a["id"] == "claude-1")
        self.assertTrue(a1["maxed"])
        self.cfg_data["codex"]["autoSwitch"] = "off"
        self.set_pool({"pool-a": [window("week", 96)], "pool-b": [window("week", 10)],
                       "pool-c": [window("week", 0)], "pool-d": [window("week", 60)]})
        os.unlink(path)
        svc2 = self.service()
        svc2.refresh(force=True)
        svc2.check_triggers()
        pre = [e for e in self.events if e.get("kind") == "preArm"]
        self.assertTrue(pre and "96%" in pre[-1]["message"] and pre[-1]["targetLabel"] == "Claude 2", pre)


class SnapshotTests(Env):
    def test_unchanged_snapshot_is_not_sent_again(self):
        svc = self.service()
        svc.refresh(force=True)
        snaps = lambda: [e for e in self.events if e.get("type") == "snapshot"]
        svc.emit_snapshot()
        n = len(snaps())
        self.assertGreaterEqual(n, 1)
        # Only the codex "fetched at" time moves: not sent again.
        svc.pool_at += 30
        svc.emit_snapshot()
        self.assertEqual(len(snaps()), n)
        # A real change is.
        svc.cfg.section("claude")["threshold"] = 90
        svc.emit_snapshot()
        self.assertEqual(len(snaps()), n + 1)
        # And after the heartbeat even an unchanged one goes out (age shown on the phone).
        svc._last_snapshot_at -= svc.SNAPSHOT_HEARTBEAT
        svc.emit_snapshot()
        self.assertEqual(len(snaps()), n + 2)
        svc.emit_snapshot(force=True)
        self.assertEqual(len(snaps()), n + 3)


class WrongAccountTests(Env):
    def test_dir_signed_in_to_another_account_is_not_a_target(self):
        with open(os.path.join(self.d2, "fake-email"), "w") as f:
            f.write("someone-else@example.invalid")
        svc = self.service()
        svc.refresh(force=True)
        snap = svc.snapshot()
        a2 = next(a for a in snap["claude"]["accounts"] if a["id"] == "claude-2")
        self.assertFalse(a2["eligible"])
        self.assertIn("different account", a2["reason"])
        self.assertNotIn("example.invalid", json.dumps(snap))
        self.assertNotIn("emailHash", json.dumps(snap))


class SignInTests(Env):
    def test_claude_sign_in_from_phone(self):
        svc = self.service()
        svc.refresh(force=True)   # the pool roster, for the email prefill
        r = svc.handle({"id": "s", "op": "signIn", "provider": "claude", "account": "claude-3"})
        self.assertTrue(r["ok"], r)
        sid = r["result"]["signInId"]
        self.assertTrue(util.wait_until(
            lambda: any(e.get("type") == "signIn" and e.get("state") == "code" for e in self.events), 10))
        ev = [e for e in self.events if e.get("type") == "signIn" and e.get("state") == "code"][-1]
        self.assertTrue(ev["url"].startswith("https://example.invalid/oauth/authorize"))
        self.assertTrue(ev["needsInput"])
        r = svc.handle({"id": "i", "op": "signInInput", "signInId": sid, "text": "GOOD"})
        self.assertTrue(r["ok"], r)
        self.assertTrue(util.wait_until(
            lambda: any(e.get("type") == "signIn" and e.get("state") == "done" for e in self.events), 10))
        self.assertTrue(os.path.exists(os.path.join(self.d3, "fake-login")))
        settings = json.load(open(os.path.join(self.d3, "settings.json")))
        self.assertIs(settings["remoteControlAtStartup"], True)
        self.assertTrue(os.path.islink(os.path.join(self.d3, "CLAUDE.md")))
        self.assertTrue(os.path.islink(os.path.join(self.d3, "skills")))
        self.assertEqual(oct(os.stat(self.d3).st_mode & 0o777), "0o700")
        self.assertIs(json.load(open(os.path.join(self.d3, ".claude.json")))["hasCompletedOnboarding"], True)
        # The sign-in page was prefilled with the account of Claude 3's usage row.
        self.assertEqual(open(os.path.join(self.d3, "fake-email")).read(), "pool-c@example.invalid")
        svc.refresh(force=True)
        a3 = next(a for a in svc.snapshot()["claude"]["accounts"] if a["id"] == "claude-3")
        self.assertTrue(a3["signedIn"] and a3["eligible"], a3)
        logs = "\n".join(self.logs)
        self.assertNotIn("example.invalid", logs)
        self.assertNotIn("GOOD", logs)
        self.assertNotIn("SECRETSTATE", logs)

    def test_codex_device_code_sign_in(self):
        svc = self.service()
        r = svc.handle({"id": "s", "op": "signIn", "provider": "codex", "account": "codex-2"})
        self.assertTrue(r["ok"], r)
        self.assertTrue(util.wait_until(
            lambda: any(e.get("type") == "signIn" and e.get("code") for e in self.events), 10))
        ev = [e for e in self.events if e.get("type") == "signIn" and e.get("code")][-1]
        self.assertEqual(ev["code"], "FAKE-12345")
        self.assertEqual(ev["url"], "https://example.invalid/codex/device")
        self.assertFalse(ev["needsInput"])
        self.assertTrue(os.path.islink(os.path.join(self.c2, "sessions")))
        open(os.path.join(self.c2, "approve"), "w").close()
        self.assertTrue(util.wait_until(
            lambda: any(e.get("type") == "signIn" and e.get("state") == "done" for e in self.events), 15))
        self.assertNotIn("FAKE-12345", "\n".join(self.logs))

    def test_sign_in_cancel(self):
        svc = self.service()
        r = svc.handle({"id": "s", "op": "signIn", "provider": "codex", "account": "codex-2"})
        sid = r["result"]["signInId"]
        util.wait_until(lambda: any(e.get("type") == "signIn" and e.get("code") for e in self.events), 10)
        self.assertTrue(svc.handle({"id": "c", "op": "signInCancel", "signInId": sid})["ok"])
        self.assertTrue(util.wait_until(
            lambda: any(e.get("type") == "signIn" and e.get("state") == "cancelled" for e in self.events), 10))


class CodexSwitchTests(Env):
    def test_codex_switch_all(self):
        os.makedirs(self.c2)
        open(os.path.join(self.c2, "fake-auth"), "w").close()
        os.makedirs(os.path.join(self.c1, "sessions"))
        os.symlink(os.path.join(self.c1, "sessions"), os.path.join(self.c2, "sessions"))
        tid = str(uuid.uuid4())
        env = dict(os.environ, CODEX_HOME=self.c1, FAKE_TID=tid)
        p = subprocess.Popen([os.path.join(FAKES, "fake_codex.py"), "-m", "gpt-test"], env=env, cwd=self.work,
                             stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        self.procs.append(p)
        cfg = config.load(self.cfg_path)
        self.assertTrue(util.wait_until(lambda: len(registry.scan_codex(cfg)) == 1, 5))
        svc = self.service()
        svc.refresh(force=True)
        job = svc.start_switch("codex", "codex-2", "manual", "test")
        self.wait_job(svc, "codex")
        self.assertEqual(job.public()["sessions"][0]["state"], "moved", job.public())
        last = self.launches()[-1]
        self.assertEqual(last["codexHome"], self.c2)
        self.assertEqual(last["argv"][:3], ["resume", "-m", "gpt-test"])
        self.assertEqual(last["tid"], tid)
        self.assertIn("moved from Codex 1 to Codex 2", last["argv"][-1])
        # Same thread file, now held by the new process.
        moved = registry.scan_codex(cfg)
        self.assertEqual([(s.thread_id, s.account.id) for s in moved], [(tid, "codex-2")])
        self.assertEqual(svc.state.read()["codex"]["active"], "codex-2")


class DetachedMoveTests(Env):
    def test_killing_serve_mid_move_never_leaves_a_session_down(self):
        """The host quits (or wsl.exe is killed) while a move is running: the
        detached mover still starts the session on the new account."""
        a, old = self.start_claude(self.d1, "Alpha", "idle")
        # The old process takes 2 s to exit, so serve is killed after the stop began.
        with open(os.path.join(self.ctl, f"{a}.exitdelay"), "w") as f:
            f.write("2")
        exe = os.path.join(os.path.dirname(HERE), "cwb-accounts")
        p = subprocess.Popen([sys.executable, exe, "--config", self.cfg_path, "serve"], stdin=subprocess.PIPE,
                             stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
        self.procs.append(p)
        self.assertEqual(json.loads(p.stdout.readline())["type"], "hello")
        p.stdin.write(json.dumps({"id": "s1", "op": "switchAll", "provider": "claude", "target": "claude-2"}) + "\n")
        p.stdin.flush()
        end = time.time() + 30
        moving = False
        while time.time() < end and not moving:
            ev = json.loads(p.stdout.readline())
            if ev["type"] == "switch" and any(i["state"] == "moving" for i in ev["sessions"]):
                moving = True
        self.assertTrue(moving, "no move started")
        time.sleep(0.3)
        p.kill()   # like the host killing wsl.exe: no clean shutdown at all
        p.wait(timeout=5)
        cfg = config.load(self.cfg_path)

        def back():
            live = registry.scan_claude(cfg)
            return [s for s in live if s.session_id == a and s.account and s.account.id == "claude-2" and s.alive()]
        self.assertTrue(util.wait_until(back, 30, 0.3), "the session did not come back on the new account")
        self.assertIsNotNone(old.poll(), "the old process exited")
        log = os.path.join(cfg.state_dir, "moves.jsonl")

        def results():
            if not os.path.exists(log):
                return []
            with open(log) as f:
                return [json.loads(l).get("result") for l in f if json.loads(l).get("result")]
        self.assertTrue(util.wait_until(lambda: results() == ["moved"], 15, 0.2), results())
        movers = os.path.join(cfg.state_dir, "movers")
        self.assertTrue(util.wait_until(lambda: not os.listdir(movers), 10, 0.2), "mover files left behind")


class InitConfigTests(Env):
    def test_init_config_from_roster(self):
        exe = os.path.join(os.path.dirname(HERE), "cwb-accounts")
        out = os.path.join(self.root, "new-accounts.json")
        env = dict(os.environ, PATH=FAKES + ":" + os.environ["PATH"])
        # bins default to plain names: put fakes first on PATH under those names.
        for name, fake in (("ccpool", "fake_ccpool.py"), ("claude", "fake_claude.py")):
            os.symlink(os.path.join(FAKES, fake), os.path.join(self.root, name))
        env["PATH"] = self.root + ":" + os.environ["PATH"]
        r = subprocess.run([exe, "--config", out, "init-config", "--codex", "3"], env=env, capture_output=True,
                           text=True, timeout=30)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertNotIn("example.invalid", r.stdout + r.stderr)
        data = json.load(open(out))
        accts = data["claude"]["accounts"]
        # ~/.claude is signed in to pool-a, so it is Claude 1.
        self.assertEqual(accts[0], {"id": "claude-1", "poolId": "pool-a", "configDir": "~/.claude"})
        self.assertEqual([a["id"] for a in accts], ["claude-1", "claude-2", "claude-3", "claude-4"])
        self.assertEqual(accts[1]["configDir"], "~/.claude-accounts/claude-2")
        self.assertEqual([a["home"] for a in data["codex"]["accounts"]],
                         ["~/.codex", "~/.codex-accounts/codex-2", "~/.codex-accounts/codex-3"])
        self.assertEqual(oct(os.stat(out).st_mode & 0o777), "0o600")
        self.assertTrue(data["path"].startswith(self.root + ":"), "init-config records the shell's PATH")
        wt = shutil.which("wt.exe")
        self.assertEqual([d for d in data["path"].split(":") if d.startswith("/mnt/")],
                         [os.path.dirname(wt)] if wt else [], "only wt.exe's folder from Windows")
        r2 = subprocess.run([exe, "--config", out, "init-config"], env=env, capture_output=True, text=True, timeout=30)
        self.assertEqual(r2.returncode, 2)   # never overwrites


class ServeTests(Env):
    def test_serve_json_lines_and_single_instance(self):
        exe = os.path.join(os.path.dirname(HERE), "cwb-accounts")
        # Like wsl.exe -e: a bare PATH; the config's "path" must be enough.
        os.symlink(os.path.join(FAKES, "fake_ccpool.py"), os.path.join(self.root, "ccpool"))
        self.cfg_data["bins"]["ccpool"] = "ccpool"
        self.cfg_data["path"] = self.root + ":/usr/bin:/bin"
        self.write_cfg()
        env = dict(os.environ, PATH="/usr/bin:/bin")
        p = subprocess.Popen([sys.executable, exe, "--config", self.cfg_path, "serve"], stdin=subprocess.PIPE,
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env)
        self.procs.append(p)
        hello = json.loads(p.stdout.readline())
        self.assertEqual(hello["type"], "hello")
        p.stdin.write(json.dumps({"id": "r1", "op": "snapshot"}) + "\n")
        p.stdin.write("not json\n")
        p.stdin.write(json.dumps({"id": "r2", "op": "setActive", "provider": "claude", "account": "nope"}) + "\n")
        p.stdin.flush()
        replies, snap = {}, None

        def has_usage(ev):
            return any(a["windows"] for a in ev["claude"]["accounts"])
        end = time.time() + 20
        while time.time() < end and (len(replies) < 2 or snap is None or not has_usage(snap)):
            ev = json.loads(p.stdout.readline())
            if ev["type"] == "reply":
                replies[ev["id"]] = ev
            if ev["type"] == "snapshot":
                snap = ev
        self.assertTrue(replies["r1"]["ok"])
        self.assertIn("updatedAt", replies["r1"]["result"])
        self.assertEqual([a["label"] for a in snap["claude"]["accounts"]],
                         ["Claude 1", "Claude 2", "Claude 3", "Claude 4"])
        self.assertNotIn("example.invalid", json.dumps(snap))
        self.assertNotIn("pool-a", json.dumps(snap))     # ccpool ids can hold emails; never sent
        a1 = next(a for a in snap["claude"]["accounts"] if a["id"] == "claude-1")
        self.assertEqual(a1["windows"][1]["pct"], 50, "usage came through ccpool found via the config's path")
        self.assertIsNone(snap["claude"]["usageSource"]["error"])
        self.assertFalse(replies["r2"]["ok"])
        second = subprocess.run([exe, "--config", self.cfg_path, "serve"], input="", capture_output=True,
                                text=True, timeout=20)
        self.assertEqual(second.returncode, 3)
        p.stdin.close()
        p.wait(timeout=10)


if __name__ == "__main__":
    unittest.main()
