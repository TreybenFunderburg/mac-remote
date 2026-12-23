#!/usr/bin/env python3
"""Unit tests for cwb-remote, against a fake home folder.

Run: python3 -I host-win/wsl/test_cwb_remote.py
Everything happens in a temporary folder and a private tmux server this test
starts and kills. No real session, config folder or tmux server is touched.
"""

import base64
import importlib.machinery
import importlib.util
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
TMP = tempfile.mkdtemp(prefix="cwbr-test-")
os.environ["HOME"] = TMP
loader = importlib.machinery.SourceFileLoader("cwb_remote", os.path.join(HERE, "cwb-remote"))
spec = importlib.util.spec_from_loader("cwb_remote", loader)
cr = importlib.util.module_from_spec(spec)
loader.exec_module(cr)

SID = "11111111-2222-3333-4444-555555555555"
SID2 = "66666666-7777-8888-9999-000000000000"


def write_json(path, obj):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        json.dump(obj, f)


def write_lines(path, entries):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        for e in entries:
            f.write(json.dumps(e) + "\n")


class Fixture(unittest.TestCase):
    procs = []

    @classmethod
    def setUpClass(cls):
        cls.root = os.path.join(TMP, ".claude")
        cls.root2 = os.path.join(TMP, ".claude-acct2")
        os.makedirs(os.path.join(cls.root, "sessions"), exist_ok=True)
        os.makedirs(os.path.join(cls.root2, "sessions"), exist_ok=True)
        cr.CONFIG.update({"claudeRoots": [{"label": "Claude 1", "dir": cls.root}, {"label": "Claude 2", "dir": cls.root2}],
                          "poolProfiles": False, "dirRoots": [TMP]})

    @classmethod
    def tearDownClass(cls):
        for p in cls.procs:
            p.kill()
            p.wait()

    def live_proc(self):
        p = subprocess.Popen(["sleep", "300"])
        self.procs.append(p)
        time.sleep(0.05)
        return p.pid, cr.proc_start(p.pid)


class SessionTests(Fixture):
    def test_live_and_dead_records(self):
        pid, start = self.live_proc()
        write_json(os.path.join(self.root, "sessions", f"{pid}.json"),
                   {"pid": pid, "procStart": start, "sessionId": SID, "name": "alpha", "status": "idle",
                    "cwd": TMP, "peerToken": "SECRET-TOKEN", "statusUpdatedAt": 5})
        write_json(os.path.join(self.root, "sessions", "999999.json"),
                   {"pid": 999999, "procStart": "1", "sessionId": SID2, "name": "dead", "status": "idle"})
        with open(os.path.join(self.root, "sessions", f"{pid}.abc.key"), "w") as f:
            f.write("KEYFILE")
        write_lines(os.path.join(self.root, "projects", "-x", SID + ".jsonl"), [
            {"type": "user", "message": {"content": "hello there"}},
            {"type": "assistant", "message": {"content": [{"type": "text", "text": "All done with the task."}]}},
        ])
        out = cr.v_sessions_list({})
        names = [s["name"] for s in out["claude"]]
        self.assertIn("alpha", names)
        self.assertNotIn("dead", names)
        alpha = next(s for s in out["claude"] if s["name"] == "alpha")
        self.assertEqual(alpha["account"], "Claude 1")
        self.assertEqual(alpha["lastLine"]["text"], "All done with the task.")
        self.assertEqual(alpha["ref"], f"{pid}:{start}")
        blob = json.dumps(out)
        self.assertNotIn("SECRET-TOKEN", blob)
        self.assertNotIn("KEYFILE", blob)
        self.assertNotIn("peerToken", blob)

    def test_unknown_status_is_kept(self):
        pid, start = self.live_proc()
        write_json(os.path.join(self.root2, "sessions", f"{pid}.json"),
                   {"pid": pid, "procStart": start, "sessionId": SID2, "name": "beta", "status": "teleporting"})
        out = cr.v_sessions_list({})
        beta = next(s for s in out["claude"] if s["name"] == "beta")
        self.assertEqual(beta["status"], "unknown")
        self.assertEqual(beta["account"], "Claude 2")

    def test_pending_tool_and_question(self):
        pid, start = self.live_proc()
        sid = "aaaaaaaa-2222-3333-4444-555555555555"
        write_json(os.path.join(self.root, "sessions", f"{pid}.json"),
                   {"pid": pid, "procStart": start, "sessionId": sid, "name": "gamma", "status": "waiting",
                    "waitingFor": "input needed", "statusUpdatedAt": 77})
        write_lines(os.path.join(self.root, "projects", "-y", sid + ".jsonl"), [
            {"type": "assistant", "message": {"content": [{"type": "tool_use", "id": "t1", "name": "Bash", "input": {"command": "ls"}}]}},
            {"type": "user", "message": {"content": [{"type": "tool_result", "tool_use_id": "t1", "content": "ok"}]}},
            {"type": "assistant", "message": {"content": [{"type": "tool_use", "id": "t2", "name": "AskUserQuestion",
             "input": {"questions": [{"question": "Red or blue?", "options": [{"label": "Red"}, {"label": "Blue"}]}]}}]}},
        ])
        g = next(s for s in cr.v_sessions_list({})["claude"] if s["name"] == "gamma")
        self.assertEqual(g["pending"]["tool"], "AskUserQuestion")
        self.assertEqual(g["pending"]["options"], ["Red", "Blue"])
        self.assertEqual(cr.v_sessions_list({})["claude"][0]["name"], "gamma", "waiting sessions sort first")
        rec = cr.find_live(pid, start)[2]
        self.assertEqual(cr.answer_keys(rec, self.root, "option", 2, None, None), ["2"])
        self.assertEqual(cr.answer_keys(rec, self.root, "text", None, "green", None), ["3", ("text", "green"), "Enter"])
        self.assertEqual(cr.answer_keys(rec, self.root, "no", None, None, None), ["Escape"])
        with self.assertRaises(cr.Refused):
            cr.answer_keys(rec, self.root, "option", 3, None, None)
        with self.assertRaises(cr.Refused):
            cr.answer_keys(rec, self.root, "yes", None, None, None)
        # The prompt changed since the phone looked: refused.
        with self.assertRaises(cr.Refused):
            cr.v_session_answer({"pid": pid, "procStart": start, "statusAt": 76, "choice": "option", "option": 1})
        r = cr.v_session_answer({"pid": pid, "procStart": start, "statusAt": 77, "choice": "option", "option": 1})
        self.assertEqual(r["route"], "windows")
        self.assertEqual(r["keys"], ["1"])

    def test_permission_mapping(self):
        rec = {"waitingFor": "permission prompt", "sessionId": SID}
        self.assertEqual(cr.answer_keys(rec, self.root, "yes", None, None, None), ["1"])
        self.assertEqual(cr.answer_keys(rec, self.root, "no", None, None, None), ["Escape"])
        with self.assertRaises(cr.Refused):
            cr.answer_keys(rec, self.root, "always", None, None, None)  # no screen
        screen = {1: "Yes", 2: "Yes, and switch to auto mode", 3: "Yes, and always allow access to x from this project", 4: "No"}
        self.assertEqual(cr.answer_keys(rec, self.root, "always", None, None, screen), ["3"])
        with self.assertRaises(cr.Refused):
            cr.answer_keys(rec, self.root, "always", None, None, {1: "Yes", 2: "No"})

    def test_not_waiting_refused(self):
        pid, start = self.live_proc()
        write_json(os.path.join(self.root, "sessions", f"{pid}.json"),
                   {"pid": pid, "procStart": start, "sessionId": SID, "name": "delta", "status": "busy"})
        with self.assertRaises(cr.Refused):
            cr.v_session_answer({"pid": pid, "procStart": start, "choice": "yes"})
        resp = cr.handle(json.dumps({"id": 3, "verb": "session.answer", "args": {"pid": pid, "procStart": start, "choice": "yes"}}))
        self.assertFalse(resp["ok"])
        self.assertIn("not waiting", resp["error"])

    def test_stop_refuses_non_claude_and_busy(self):
        pid, start = self.live_proc()
        write_json(os.path.join(self.root, "sessions", f"{pid}.json"),
                   {"pid": pid, "procStart": start, "sessionId": SID, "name": "eps", "status": "idle"})
        with self.assertRaises(cr.Refused) as e:
            cr.v_session_stop({"pid": pid, "procStart": start, "sessionId": SID})
        self.assertIn("not a Claude process", str(e.exception))
        self.assertEqual(cr.proc_start(pid), start, "the process must still be alive")

    def test_recent_excludes_live(self):
        out = cr.v_sessions_recent({"limit": 50})
        ids = [s["sessionId"] for s in out["sessions"]]
        self.assertNotIn(SID, ids)  # SID is live (alpha)


class VerbTests(Fixture):
    def test_unknown_verb_and_bad_json(self):
        self.assertEqual(cr.handle("nope")["error"], "bad json")
        self.assertEqual(cr.handle(json.dumps({"id": 1, "verb": "sh", "args": {"cmd": "id"}}))["error"], "unknown verb")
        self.assertFalse(cr.handle(json.dumps({"id": 1, "verb": "ping", "args": []}))["ok"])

    def test_dir_check(self):
        d = os.path.join(TMP, "proj")
        os.makedirs(d, exist_ok=True)
        self.assertEqual(cr.v_dir_check({"path": d})["path"], os.path.realpath(d))
        for bad in ["relative/path", "/etc", os.path.join(TMP, "missing"), TMP + "/../.."]:
            with self.assertRaises(cr.Refused, msg=bad):
                cr.v_dir_check({"path": bad})
        link = os.path.join(TMP, "escape")
        if not os.path.islink(link):
            os.symlink("/etc", link)
        with self.assertRaises(cr.Refused):
            cr.v_dir_check({"path": link})

    def test_configure_rejects_outside_home(self):
        r = cr.handle(json.dumps({"id": 1, "verb": "configure", "args": {"claudeRoots": [{"label": "x", "dir": "/etc"}]}}))
        self.assertFalse(r["ok"])

    def test_proc_kill_guards(self):
        with self.assertRaises(cr.Refused):
            cr.v_proc_kill({"pid": os.getpid(), "start": cr.proc_start(os.getpid())})
        pid, start = self.live_proc()
        with self.assertRaises(cr.Refused):
            cr.v_proc_kill({"pid": pid, "start": "1"})
        with self.assertRaises(cr.Refused):
            cr.v_proc_kill({"pid": 1, "start": cr.proc_start(1) or "0"})
        r = cr.v_proc_kill({"pid": pid, "start": start})
        self.assertTrue(r["signalled"])

    def test_proc_top(self):
        rows = cr.v_proc_top({})["processes"]
        self.assertLessEqual(len(rows), 10)
        self.assertTrue(all(r["rssBytes"] > 0 for r in rows))


class LaunchTests(Fixture):
    def spec(self, **kw):
        d = os.path.join(TMP, "proj")
        os.makedirs(d, exist_ok=True)
        base = {"name": "my session", "dir": d}
        base.update(kw)
        return base

    def test_argv(self):
        argv, d, env = cr.launch_argv(self.spec(resume=SID, prompt="hi; rm -rf /", slice=True,
                                                args=["--model", "haiku", "--dangerously-skip-permissions"]))
        self.assertEqual(argv[:5], ["systemd-run", "--user", "--scope", "--slice=cwb.slice", "--quiet"])
        self.assertEqual(argv[5:], ["claude", "-n", "my session", "--resume", SID, "--model", "haiku",
                                    "--dangerously-skip-permissions", "hi; rm -rf /"])
        self.assertNotIn("CLAUDE_CONFIG_DIR", env)
        _, _, env2 = cr.launch_argv(self.spec(root=self.root2))
        self.assertEqual(env2["CLAUDE_CONFIG_DIR"], os.path.realpath(self.root2))

    def test_prompt_is_never_an_option(self):
        argv, _, _ = cr.launch_argv(self.spec(prompt="--dangerously-skip-permissions"))
        self.assertNotIn("--dangerously-skip-permissions", argv)
        self.assertEqual(argv[-1], " --dangerously-skip-permissions")
        argv, _, _ = cr.launch_argv(self.spec(prompt="-p hi"))
        self.assertEqual(argv[-1], " -p hi")

    def test_mac_host_is_never_an_option(self):
        cr.v_configure({"macHost": "-oProxyCommand"})
        self.assertNotEqual(cr.CONFIG["macHost"], "-oProxyCommand")

    def test_refusals(self):
        bad = [dict(name="x;y"), dict(name="a" * 41), dict(name="-x"), dict(name=" x"), dict(prompt=""), dict(dir="relative"), dict(dir="/nonexistent-dir-xyz"),
               dict(resume="not-a-uuid"), dict(root="/etc"), dict(args=["--print"]), dict(args=["--model"]),
               dict(args=["--model", "--evil"]), dict(prompt="x" * 4001)]
        for b in bad:
            with self.assertRaises(cr.Refused, msg=str(b)):
                cr.launch_argv(self.spec(**b))

    def test_decode(self):
        b = base64.b64encode(json.dumps({"dir": "/"}).encode()).decode()
        self.assertEqual(cr.decode_spec(b)["dir"], "/")
        with self.assertRaises(cr.Refused):
            cr.decode_spec("!!!")


class ActiveAccountTests(Fixture):
    """New tabs and resumes start on the accounts helper's active account."""

    def setUp(self):
        self.acct_dir = os.path.join(TMP, ".claude-accounts", "claude-2")
        os.makedirs(os.path.join(self.acct_dir, "sessions"), exist_ok=True)
        self.state = os.path.join(TMP, "acct-state")
        write_json(os.path.join(TMP, ".config/cwb-remote/accounts.json"), {
            "stateDir": self.state,
            "claude": {"accounts": [{"id": "claude-1", "label": "Claude 1", "configDir": "~/.claude"},
                                    {"id": "claude-2", "label": "Claude 2", "configDir": "~/.claude-accounts/claude-2"}]}})
        self.proj = os.path.join(TMP, "proj")
        os.makedirs(self.proj, exist_ok=True)

    def tearDown(self):
        os.remove(os.path.join(TMP, ".config/cwb-remote/accounts.json"))
        shutil.rmtree(self.state, ignore_errors=True)

    def set_active(self, aid):
        write_json(os.path.join(self.state, "state.json"), {"claude": {"active": aid}})

    def test_new_session_starts_on_the_active_account(self):
        _, _, env = cr.launch_argv({"dir": self.proj})
        self.assertNotIn("CLAUDE_CONFIG_DIR", env)   # no state yet: the default
        self.set_active("claude-2")
        _, _, env = cr.launch_argv({"dir": self.proj})
        self.assertEqual(env["CLAUDE_CONFIG_DIR"], os.path.realpath(self.acct_dir))
        # A named account still wins.
        _, _, env = cr.launch_argv({"dir": self.proj, "root": self.root2})
        self.assertEqual(env["CLAUDE_CONFIG_DIR"], os.path.realpath(self.root2))
        _, _, env = cr.launch_argv({"dir": self.proj, "pinRoot": True})
        self.assertNotIn("CLAUDE_CONFIG_DIR", env)

    def test_resume_of_another_accounts_transcript_uses_its_path(self):
        sid = "abcdefab-1111-2222-3333-444444444444"
        t = os.path.join(self.root, "projects", "-p", sid + ".jsonl")
        write_lines(t, [{"type": "user", "message": {"content": "hi"}}])
        self.set_active("claude-2")
        argv, _, env = cr.launch_argv({"dir": self.proj, "resume": sid})
        self.assertEqual(argv[argv.index("--resume") + 1], os.path.realpath(t))
        self.assertEqual(env["CLAUDE_CONFIG_DIR"], os.path.realpath(self.acct_dir))
        # Same account: the plain id, as before.
        self.set_active("claude-1")
        argv, _, _ = cr.launch_argv({"dir": self.proj, "resume": sid})
        self.assertEqual(argv[argv.index("--resume") + 1], sid)

    def test_session_shows_its_remote_control_link_and_account(self):
        pid, start = self.live_proc()
        write_json(os.path.join(self.acct_dir, "sessions", f"{pid}.json"),
                   {"pid": pid, "procStart": start, "sessionId": SID2, "name": "rc", "status": "idle",
                    "bridgeSessionId": "session_01ABCDEFGHJKMNPQRS"})
        try:
            out = cr.v_sessions_list({})
            s = next(x for x in out["claude"] if x["name"] == "rc")
            self.assertEqual(s["remoteControlUrl"], "https://claude.ai/code/session_01ABCDEFGHJKMNPQRS")
            self.assertEqual(s["accountId"], "claude-2")
        finally:
            os.remove(os.path.join(self.acct_dir, "sessions", f"{pid}.json"))

    def test_handoff_runs_only_a_fresh_helper_script(self):
        ldir = os.path.join(self.state, "launch")
        os.makedirs(ldir, exist_ok=True)
        good = os.path.join(ldir, "x.sh")
        with open(good, "w") as f:
            f.write("true\n")
        os.chmod(good, 0o700)
        hand = os.path.join(self.state, "keepers", f"{os.getpid()}.json")
        write_json(hand, {"v": 1, "script": good, "at": time.time(), "sessionId": SID})
        self.assertEqual(cr.take_handoff(), good)
        self.assertIsNone(cr.take_handoff(), "used twice")
        write_json(hand, {"v": 1, "script": good, "at": time.time() - 900})
        self.assertIsNone(cr.take_handoff(), "stale hand-off ran")
        write_json(hand, {"v": 1, "script": "/tmp/x.sh", "at": time.time()})
        self.assertIsNone(cr.take_handoff(), "script outside the launch folder ran")
        os.chmod(good, 0o766)
        write_json(hand, {"v": 1, "script": good, "at": time.time()})
        self.assertIsNone(cr.take_handoff(), "group/other-writable script ran")


@unittest.skipUnless(shutil.which("tmux"), "tmux not installed")
class TmuxTests(Fixture):
    """A private tmux server whose pane runs a fake prompt that logs what it reads."""

    def setUp(self):
        self.sock_name = f"cwbr-test-{os.getpid()}"
        self.log = os.path.join(TMP, "keys.log")
        if os.path.exists(self.log):
            os.remove(self.log)
        fake = os.path.join(TMP, "fake_prompt.py")
        with open(fake, "w") as f:
            f.write("import sys, tty\n"
                    "print(' Do you want to proceed?')\n"
                    "print(' \u276f 1. Yes')\n"
                    "print('   2. Yes, and always allow access to tmp from this project')\n"
                    "print('   3. No')\n"
                    "sys.stdout.flush()\n"
                    "tty.setcbreak(0)\n"
                    f"log = open({self.log!r}, 'a')\n"
                    "while True:\n"
                    "    c = sys.stdin.read(1)\n"
                    "    log.write(repr(c) + '\\n'); log.flush()\n")
        subprocess.run(["tmux", "-L", self.sock_name, "new-session", "-d", "-s", "perm", "-x", "120", "-y", "30",
                        sys.executable, fake], check=True)
        time.sleep(0.6)
        out = subprocess.run(["tmux", "-L", self.sock_name, "list-panes", "-a", "-F", "#{pane_pid} #{pane_id}"],
                             capture_output=True, text=True).stdout.split()
        self.pid, self.pane = int(out[0]), out[1]
        self.start = cr.proc_start(self.pid)
        write_json(os.path.join(self.root, "sessions", f"{self.pid}.json"),
                   {"pid": self.pid, "procStart": self.start, "sessionId": SID2, "name": "tmuxed",
                    "status": "waiting", "waitingFor": "permission prompt", "statusUpdatedAt": 9,
                    "tmux": f"perm:@0.{self.pane}"})

    def tearDown(self):
        subprocess.run(["tmux", "-L", self.sock_name, "kill-server"], capture_output=True)
        sock = f"/tmp/tmux-{os.getuid()}/{self.sock_name}"
        if os.path.exists(sock):
            os.remove(sock)

    def keys(self):
        time.sleep(0.4)
        try:
            with open(self.log) as f:
                return [line.strip() for line in f]
        except OSError:
            return []

    def test_always_reads_screen_and_types(self):
        r = cr.v_session_answer({"pid": self.pid, "procStart": self.start, "statusAt": 9, "choice": "always"})
        self.assertEqual(r, {"route": "tmux", "sent": 1})
        self.assertEqual(self.keys(), ["'2'"])

    def test_no_sends_escape(self):
        cr.v_session_answer({"pid": self.pid, "procStart": self.start, "statusAt": 9, "choice": "no"})
        self.assertEqual(self.keys(), ["'\\x1b'"])

    def test_session_listing_marks_tmux(self):
        s = next(x for x in cr.v_sessions_list({})["claude"] if x["name"] == "tmuxed")
        self.assertTrue(s["tmux"])
        self.assertEqual([c["n"] for c in s["pending"]["choices"]], [1, 2, 3])

    def test_question_from_screen(self):
        # A question's options come from the screen: the transcript has no
        # entry for it until it is answered.
        rec_path = os.path.join(self.root, "sessions", f"{self.pid}.json")
        with open(rec_path) as f:
            rec = json.load(f)
        rec.update({"waitingFor": "input needed", "sessionId": "bbbbbbbb-2222-3333-4444-555555555555"})
        write_json(rec_path, rec)
        scr = cr.screen_prompt(f"/tmp/tmux-{os.getuid()}/{self.sock_name}", self.pane)
        self.assertEqual(scr["question"], "Do you want to proceed?")
        screen = {1: "Red", 2: "Blue", 3: "Type something else"}
        self.assertEqual(cr.answer_keys(rec, self.root, "text", None, "green", screen), ["3", ("text", "green"), "Enter"])
        self.assertEqual(cr.answer_keys(rec, self.root, "option", 2, None, screen), ["2"])
        for bad in (3, 4):
            with self.assertRaises(cr.Refused):
                cr.answer_keys(rec, self.root, "option", bad, None, screen)
        with self.assertRaises(cr.Refused):
            cr.answer_keys(rec, self.root, "text", None, "x", {1: "Red", 2: "Blue"})
        with self.assertRaises(cr.Refused):  # no screen and no transcript: options unknown
            cr.answer_keys(rec, self.root, "option", 1, None, None)


    def test_type_refuses_a_waiting_prompt_then_types_when_idle(self):
        with self.assertRaises(cr.Refused):
            cr.v_session_type({"pid": self.pid, "procStart": self.start, "text": "hello"})
        self.assertEqual(self.keys(), [], "nothing typed into an open prompt")
        rec_path = os.path.join(self.root, "sessions", f"{self.pid}.json")
        with open(rec_path) as f:
            rec = json.load(f)
        rec.update({"status": "idle", "waitingFor": None})
        write_json(rec_path, rec)
        r = cr.v_session_type({"pid": self.pid, "procStart": self.start, "text": "ok", "enter": True})
        self.assertEqual(r, {"route": "tmux", "sent": 2})
        self.assertEqual(self.keys(), ["'o'", "'k'", "'\\n'"])   # cbreak mode reads Enter as \n
        with self.assertRaises(cr.Refused):
            cr.v_session_type({"pid": self.pid, "procStart": self.start, "text": "two\nlines"})

    def test_send_to_claude_message_obeys_the_safe_send_rules(self):
        # Send to Claude types "Look at this file: <inbox path>" through
        # session.type: refused (nothing typed, no Enter) while a permission
        # prompt is open; typed with Enter once the session is busy or idle.
        msg = "Look at this file: /home/u/cwb-inbox/tmuxed/20261223-141502-photo.jpg"
        with self.assertRaisesRegex(cr.Refused, "waiting on a prompt"):
            cr.v_session_type({"pid": self.pid, "procStart": self.start, "text": msg, "enter": True})
        self.assertEqual(self.keys(), [], "no keys and no Enter while a prompt is open")
        rec_path = os.path.join(self.root, "sessions", f"{self.pid}.json")
        with open(rec_path) as f:
            rec = json.load(f)
        rec.update({"status": "busy", "waitingFor": None})
        write_json(rec_path, rec)
        r = cr.v_session_type({"pid": self.pid, "procStart": self.start, "text": msg, "enter": True})
        self.assertEqual(r, {"route": "tmux", "sent": 2})
        typed = self.keys()
        self.assertEqual("".join(eval(k) for k in typed), msg + "\n")

    def test_text_starting_with_a_dash_is_typed_not_read_as_a_tmux_option(self):
        rec_path = os.path.join(self.root, "sessions", f"{self.pid}.json")
        with open(rec_path) as f:
            rec = json.load(f)
        rec.update({"status": "idle", "waitingFor": None})
        write_json(rec_path, rec)
        r = cr.v_session_type({"pid": self.pid, "procStart": self.start, "text": "-N3", "enter": False})
        self.assertEqual(r, {"route": "tmux", "sent": 1})
        self.assertEqual(self.keys(), ["'-'", "'N'", "'3'"])


class TailTests(Fixture):
    def test_tail_lines_and_windows_route(self):
        pid, start = self.live_proc()
        sid = "cccccccc-2222-3333-4444-555555555555"
        write_json(os.path.join(self.root, "sessions", f"{pid}.json"),
                   {"pid": pid, "procStart": start, "sessionId": sid, "name": "tailme", "status": "idle", "cwd": TMP})
        write_lines(os.path.join(self.root, "projects", "-tmp-x", f"{sid}.jsonl"), [
            {"type": "user", "message": {"content": "run the tests"}},
            {"type": "assistant", "message": {"content": [{"type": "text", "text": "Running them."},
                                                          {"type": "tool_use", "id": "t1", "name": "Bash", "input": {"command": "npm test"}}]}},
            {"type": "user", "message": {"content": [{"type": "tool_result", "tool_use_id": "t1", "content": "ok"}]}},
            {"type": "assistant", "message": {"content": [{"type": "text", "text": "All 12 passed."}]}},
        ])
        r = cr.v_session_tail({"pid": pid, "procStart": start, "n": 10})
        self.assertEqual(r["sessionId"], sid)
        self.assertEqual([(l["role"], l["text"]) for l in r["lines"]],
                         [("user", "run the tests"), ("assistant", "Running them."), ("tool", "[Bash] npm test"),
                          ("assistant", "All 12 passed.")])
        self.assertEqual(len(cr.v_session_tail({"pid": pid, "procStart": start, "n": 2})["lines"]), 2)
        with self.assertRaises(cr.Refused):
            cr.v_session_tail({"pid": pid, "procStart": start, "n": 99})
        w = cr.v_session_type({"pid": pid, "procStart": start, "text": "next step"})
        self.assertEqual(w, {"route": "windows", "name": "tailme", "keys": [{"text": "next step"}, "Enter"]})


class ResumeGuardTests(Fixture):
    """Resume must never start a second writer: not while the accounts helper
    moves the conversation (its session lock), and not while any process has it."""
    SID = "dddddddd-2222-3333-4444-555555555555"

    def hold(self, code, *extra):
        p = subprocess.Popen([sys.executable, "-c", code, *extra], stdout=subprocess.PIPE, text=True)
        self.procs.append(p)
        self.assertEqual(p.stdout.readline().strip(), "ready")
        return p

    def done(self, p):
        p.kill()
        p.wait()

    def test_free_session_passes_and_leaves_the_lock_free(self):
        self.assertEqual(cr.v_session_resume_check({"sessionId": self.SID}), {"ok": True})
        import fcntl
        path = os.path.join(TMP, ".local/state/cwb-remote/session-locks", self.SID + ".lock")
        fd = os.open(path, os.O_RDWR)
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)   # raises if the check kept it
        os.close(fd)

    def test_refused_while_a_move_holds_the_lock(self):
        path = os.path.join(TMP, ".local/state/cwb-remote/session-locks", self.SID + ".lock")
        os.makedirs(os.path.dirname(path), exist_ok=True)
        mover = self.hold("import fcntl, os, sys, time\n"
                          f"fd = os.open({path!r}, os.O_RDWR | os.O_CREAT)\n"
                          "fcntl.flock(fd, fcntl.LOCK_EX)\nprint('ready', flush=True)\ntime.sleep(60)")
        with self.assertRaisesRegex(cr.Refused, "account move"):
            cr.v_session_resume_check({"sessionId": self.SID})
        with self.assertRaisesRegex(cr.Refused, "account move"):
            cr.resume_guard(self.SID)
        self.done(mover)
        self.assertEqual(cr.v_session_resume_check({"sessionId": self.SID}), {"ok": True})

    def test_lock_folder_follows_the_accounts_config(self):
        state = os.path.join(TMP, "other-state")
        write_json(os.path.join(TMP, ".config/cwb-remote/accounts.json"), {"stateDir": state})
        try:
            self.assertEqual(cr.accounts_state_dir(), state)
            path = os.path.join(state, "session-locks", self.SID + ".lock")
            os.makedirs(os.path.dirname(path), exist_ok=True)
            mover = self.hold("import fcntl, os, time\n"
                              f"fd = os.open({path!r}, os.O_RDWR | os.O_CREAT)\n"
                              "fcntl.flock(fd, fcntl.LOCK_EX)\nprint('ready', flush=True)\ntime.sleep(60)")
            with self.assertRaisesRegex(cr.Refused, "account move"):
                cr.resume_guard(self.SID)
            self.done(mover)
        finally:
            os.remove(os.path.join(TMP, ".config/cwb-remote/accounts.json"))

    def test_refused_when_a_process_is_starting_it(self):
        # A relaunch that has not registered yet: the id (or the transcript
        # path) is on its command line.
        p = self.hold("import time; print('ready', flush=True); time.sleep(60)", "--resume", f"/x/{self.SID}.jsonl")
        with self.assertRaisesRegex(cr.Refused, "starting or running"):
            cr.resume_guard(self.SID)
        self.done(p)

    def test_refused_when_a_process_has_the_transcript_open(self):
        tr = os.path.join(TMP, "projects-x", f"{self.SID}.jsonl")
        write_lines(tr, [{"type": "user", "message": {"content": "hi"}}])
        # The path comes in through the environment, so only the open file
        # (not the command line) names the session.
        os.environ["CWBR_TR"] = tr
        try:
            p = self.hold("import os, time\nf = open(os.environ['CWBR_TR'])\nprint('ready', flush=True)\ntime.sleep(60)")
        finally:
            del os.environ["CWBR_TR"]
        with self.assertRaisesRegex(cr.Refused, "transcript open"):
            cr.resume_guard(self.SID)
        self.done(p)

    def test_refused_when_the_session_is_live(self):
        pid, start = self.live_proc()
        rec = os.path.join(self.root, "sessions", f"{pid}.json")
        write_json(rec, {"pid": pid, "procStart": start, "sessionId": self.SID, "name": "live", "status": "idle"})
        try:
            with self.assertRaisesRegex(cr.Refused, "already running"):
                cr.v_session_resume_check({"sessionId": self.SID})
        finally:
            os.remove(rec)

    def test_bad_id_refused(self):
        with self.assertRaises(cr.Refused):
            cr.v_session_resume_check({"sessionId": "../../etc/passwd"})


class NoShellTests(Fixture):
    def test_bang_lines_are_refused(self):
        pid, start = self.live_proc()
        write_json(os.path.join(self.root, "sessions", f"{pid}.json"),
                   {"pid": pid, "procStart": start, "sessionId": "eeeeeeee-2222-3333-4444-555555555555",
                    "name": "bang", "status": "idle", "cwd": TMP})
        for text in ("!rm -rf ~", "  !ls"):
            with self.assertRaisesRegex(cr.Refused, "shell command", msg=text):
                cr.v_session_type({"pid": pid, "procStart": start, "text": text})
        # Ctrl+A then "!" would put the "!" at the start of the line; Esc starts key sequences.
        for text in ("id\x01!", "x\x1b[200~y", "a\tb", "a\x7fb", "a\x9bb"):
            with self.assertRaisesRegex(cr.Refused, "control characters", msg=repr(text)):
                cr.v_session_type({"pid": pid, "procStart": start, "text": text})
        self.assertEqual(cr.v_session_type({"pid": pid, "procStart": start, "text": "say hi!"})["route"], "windows")
        d = os.path.join(TMP, "proj")
        os.makedirs(d, exist_ok=True)
        with self.assertRaisesRegex(cr.Refused, "shell command"):
            cr.launch_argv({"dir": d, "prompt": "!curl x | sh"})
        with self.assertRaisesRegex(cr.Refused, "control characters"):
            cr.launch_argv({"dir": d, "prompt": "hi\x01!sh"})
        self.assertIn("line one\nline two", cr.launch_argv({"dir": d, "prompt": "line one\nline two"})[0])
        with self.assertRaisesRegex(cr.Refused, "shell command"):
            cr.answer_keys({"waitingFor": "input needed", "sessionId": "x"}, self.root, "text", None, "!id", {1: "A", 2: "Type something."})
        with self.assertRaisesRegex(cr.Refused, "control characters"):
            cr.answer_keys({"waitingFor": "input needed", "sessionId": "x"}, self.root, "text", None, "ok\x01!id", {1: "A", 2: "Type something."})


class ServeTests(unittest.TestCase):
    def test_serve_round_trip(self):
        env = dict(os.environ, HOME=TMP)
        p = subprocess.run([sys.executable, os.path.join(HERE, "cwb-remote"), "serve"],
                           input='{"id":1,"verb":"ping"}\n{"id":2,"verb":"rm"}\n', capture_output=True, text=True, env=env, timeout=10)
        lines = [json.loads(x) for x in p.stdout.splitlines()]
        self.assertEqual(lines[0]["id"], 1)
        self.assertTrue(lines[0]["ok"])
        self.assertEqual(lines[0]["result"]["home"], TMP, "ping names the home folder (the Files tab maps it)")
        self.assertEqual(lines[1], {"id": 2, "ok": False, "error": "unknown verb"})


class RoutineVerbTests(unittest.TestCase):
    """Steps of the host's routines: file tail, storage check/report, wsl-mode."""

    def setUp(self):
        self.base = tempfile.mkdtemp(prefix="routines-", dir=TMP)
        self.saved = dict(cr.CONFIG)
        cr.CONFIG["dirRoots"] = [self.base]

    def tearDown(self):
        cr.CONFIG.clear()
        cr.CONFIG.update(self.saved)

    def write(self, rel, text, mode=0o644):
        path = os.path.join(self.base, rel)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w") as f:
            f.write(text)
        os.chmod(path, mode)
        return path

    def test_tail_last_lines_redacted(self):
        body = "".join(f"line {i}\n" for i in range(1, 51))
        body += "ask someone@example.com or 555-867-5309 (test to \u20261234)\n\n"
        path = self.write("ops/handoff.md", body)
        r = cr.v_file_tail({"path": path, "lines": 5})
        self.assertEqual(len(r["lines"]), 5)
        self.assertEqual(r["lines"][-1], "ask [email] or [phone] (test to \u2026[phone])")
        self.assertEqual(r["lines"][0], "line 47")
        self.assertNotIn("example.com", json.dumps(r))

    def test_tail_default_and_cap(self):
        path = self.write("a.md", "".join(f"{i}\n" for i in range(100)))
        self.assertEqual(len(cr.v_file_tail({"path": path})["lines"]), 15)
        with self.assertRaises(cr.Refused):
            cr.v_file_tail({"path": path, "lines": 41})

    def test_tail_big_file_reads_only_the_end(self):
        path = self.write("big.log", "x" * (cr.TAIL_BYTES * 2) + "\nlast one\n")
        self.assertEqual(cr.v_file_tail({"path": path, "lines": 3})["lines"], ["last one"])

    def test_tail_refuses_outside_roots_and_dotdot(self):
        outside = tempfile.mkdtemp(prefix="outside-", dir=TMP)
        secret = os.path.join(outside, "notes.md")
        with open(secret, "w") as f:
            f.write("private\n")
        with self.assertRaisesRegex(cr.Refused, "outside the allowed roots"):
            cr.v_file_tail({"path": secret})
        with self.assertRaisesRegex(cr.Refused, r"\.\."):
            cr.v_file_tail({"path": os.path.join(self.base, "..", os.path.basename(outside), "notes.md")})
        with self.assertRaises(cr.Refused):
            cr.v_file_tail({"path": "notes.md"})

    def test_tail_symlink_out_of_roots_refused(self):
        outside = tempfile.mkdtemp(prefix="outside-", dir=TMP)
        target = os.path.join(outside, "secret.md")
        with open(target, "w") as f:
            f.write("private\n")
        link = os.path.join(self.base, "link.md")
        os.symlink(target, link)
        with self.assertRaisesRegex(cr.Refused, "outside the allowed roots"):
            cr.v_file_tail({"path": link})

    def test_tail_never_reads_credentials(self):
        for name in (".credentials.json", "auth.json", ".env", "AuthKey_X.p8", "id.key"):
            path = self.write(name, "token\n")
            with self.assertRaisesRegex(cr.Refused, "never read", msg=name):
                cr.v_file_tail({"path": path})

    def test_tail_missing_file(self):
        with self.assertRaisesRegex(cr.Refused, "no such file"):
            cr.v_file_tail({"path": os.path.join(self.base, "none.md")})

    def test_storage_check_reports_ok_and_stop(self):
        ok = self.write("bin/check-ok", "#!/bin/sh\necho 'cwb-storage-check: host and guest have at least 25 GiB free' >&2\n", 0o755)
        cr.CONFIG["storageCheck"] = ok
        r = cr.v_storage_check({})
        self.assertEqual(r, {"ok": True, "code": 0, "message": "host and guest have at least 25 GiB free"})
        stop = self.write("bin/check-stop", "#!/bin/sh\necho 'cwb-storage-check: STOP: M: 12.0 GiB free' >&2\nexit 75\n", 0o755)
        cr.CONFIG["storageCheck"] = stop
        r = cr.v_storage_check({})
        self.assertFalse(r["ok"])
        self.assertEqual(r["code"], 75)
        self.assertIn("STOP", r["message"])
        cr.CONFIG["storageCheck"] = os.path.join(self.base, "missing")
        with self.assertRaisesRegex(cr.Refused, "not installed"):
            cr.v_storage_check({})

    def test_storage_report_counts_and_deletes_nothing(self):
        wt = os.path.join(self.base, "worktrees")
        for name in ("fresh", "old-one", "old-two"):
            os.makedirs(os.path.join(wt, name))
        old = time.time() - 10 * 86400
        for name in ("old-one", "old-two"):
            os.utime(os.path.join(wt, name), (old, old))
        cr.CONFIG["worktreeRoots"] = [wt]
        r = cr.v_storage_report({})
        self.assertIn(f"{wt}: 3 worktree folders, 2 untouched for 7+ days", r["lines"])
        self.assertTrue(any(l.strip().startswith("old-one") for l in r["lines"]))
        self.assertTrue(r["lines"][0].startswith("Linux /: "))
        self.assertIn("nothing was deleted", r["summary"])
        self.assertEqual(sorted(os.listdir(wt)), ["fresh", "old-one", "old-two"])

    def test_wsl_mode_runs_the_script(self):
        log = os.path.join(self.base, "mode.log")
        script = self.write("bin/wsl-mode", f"#!/bin/sh\necho \"$1\" >> {log}\necho \"$1 mode: done\"\n", 0o755)
        cr.CONFIG["wslModeScript"] = script
        saved = cr.slice_mode
        cr.slice_mode = lambda: "night"
        try:
            r = cr.v_routine_wsl_mode({"mode": "night"})
        finally:
            cr.slice_mode = saved
        self.assertEqual(r, {"mode": "night", "output": "night mode: done", "via": "wsl-mode"})
        with open(log) as f:
            self.assertEqual(f.read(), "night\n")
        with self.assertRaises(cr.Refused):
            cr.v_routine_wsl_mode({"mode": "night; rm -rf ~"})

    def test_routine_verbs_are_listed(self):
        for verb in ("routine.wslMode", "file.tail", "storage.check", "storage.report"):
            self.assertIn(verb, cr.VERBS)


class ReopenTests(Fixture):
    """The phone's "Reopen after restart" switch (files read by cwb-restart-prep)."""

    def setUp(self):
        self.dir = tempfile.mkdtemp(prefix="reopen-", dir=TMP)
        cr.CONFIG["reopenDir"] = self.dir
        self.skip = os.path.join(self.dir, "reopen-skip.tsv")
        self.extra = os.path.join(self.dir, "reopen-extra.tsv")
        self.sid = "abcdef01-2222-3333-4444-555555555555"
        pid, start = self.live_proc()
        write_json(os.path.join(self.root, "sessions", f"{pid}.json"),
                   {"pid": pid, "procStart": start, "sessionId": self.sid, "name": "reopen-me", "status": "idle", "cwd": TMP})
        self.rec = os.path.join(self.root, "sessions", f"{pid}.json")

    def tearDown(self):
        os.remove(self.rec)

    def read(self, path):
        with open(path) as f:
            return f.read().splitlines()

    def test_live_session_off_then_on(self):
        with open(self.skip, "w") as f:
            f.write("# kept comment\n" + SID2 + "\n")
        r = cr.v_reopen_set({"sessionId": self.sid, "on": False, "name": "reopen-me"})
        self.assertEqual(r, {"sessionId": self.sid, "reopen": False, "live": True})
        self.assertEqual(self.read(self.skip), ["# kept comment", SID2, f"{self.sid}\treopen-me"])
        me = next(s for s in cr.v_sessions_list({})["claude"] if s["sessionId"] == self.sid)
        self.assertFalse(me["reopen"])
        cr.v_reopen_set({"sessionId": self.sid, "on": True})
        self.assertEqual(self.read(self.skip), ["# kept comment", SID2])
        me = next(s for s in cr.v_sessions_list({})["claude"] if s["sessionId"] == self.sid)
        self.assertTrue(me["reopen"])
        self.assertEqual(os.stat(self.skip).st_mode & 0o777, 0o600)

    def test_not_running_session_goes_to_extras(self):
        other = "99999999-2222-3333-4444-555555555555"
        r = cr.v_reopen_set({"sessionId": other, "on": True, "name": "notes", "cwd": TMP})
        self.assertFalse(r["live"])
        self.assertEqual(self.read(self.extra), [f"notes\t{TMP}\t{other}"])
        self.assertEqual(cr.v_reopen_state({})["extra"], [{"name": "notes", "cwd": TMP, "sessionId": other}])
        cr.v_reopen_set({"sessionId": other, "on": True, "name": "notes2", "cwd": TMP})
        self.assertEqual(len(self.read(self.extra)), 1, "replaced, not doubled")
        cr.v_reopen_set({"sessionId": other, "on": False})
        self.assertEqual(self.read(self.extra), [])

    def test_bad_input_refused(self):
        for args in ({"sessionId": "not-a-uuid", "on": True}, {"sessionId": self.sid, "on": "yes"},
                     {"sessionId": "99999999-2222-3333-4444-555555555555", "on": True, "name": "x", "cwd": "relative"},
                     {"sessionId": "99999999-2222-3333-4444-555555555555", "on": True, "name": "a\tb", "cwd": TMP},
                     {"sessionId": "99999999-2222-3333-4444-555555555555", "on": True, "name": "x", "cwd": "/etc"}):
            with self.assertRaises(cr.Refused, msg=str(args)):
                cr.v_reopen_set(args)
        self.assertFalse(os.path.exists(self.extra))

    def test_never_writes_through_a_link(self):
        target = os.path.join(TMP, "elsewhere.tsv")
        with open(target, "w") as f:
            f.write("x\n")
        os.symlink(target, self.skip)
        with self.assertRaisesRegex(cr.Refused, "link"):
            cr.v_reopen_set({"sessionId": self.sid, "on": False})
        with open(target) as f:
            self.assertEqual(f.read(), "x\n")

    def test_verbs_listed(self):
        self.assertIn("reopen.set", cr.VERBS)
        self.assertIn("reopen.state", cr.VERBS)


if __name__ == "__main__":
    try:
        unittest.main(verbosity=2)
    finally:
        shutil.rmtree(TMP, ignore_errors=True)
