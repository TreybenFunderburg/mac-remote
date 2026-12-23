"""Tests for cwb-restart-prep: which sessions the WSL restart reopens.

Run: python3 -I host-win/wsl/test_cwb_restart_prep.py
"""
import importlib.machinery
import importlib.util
import io
import json
import os
import shutil
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
_loader = importlib.machinery.SourceFileLoader("restart_prep", os.path.join(HERE, "cwb-restart-prep"))
_spec = importlib.util.spec_from_loader("restart_prep", _loader)
rp = importlib.util.module_from_spec(_spec)
_loader.exec_module(rp)

A = "aaaaaaaa-0000-0000-0000-000000000001"
B = "bbbbbbbb-0000-0000-0000-000000000002"
C = "cccccccc-0000-0000-0000-000000000003"
D = "dddddddd-0000-0000-0000-000000000004"


class PrepTests(unittest.TestCase):
    def setUp(self):
        self.home = tempfile.mkdtemp(prefix="prep-")
        self.procs = {}
        self.work = os.path.join(self.home, "work")
        os.makedirs(self.work)

    def tearDown(self):
        shutil.rmtree(self.home, ignore_errors=True)

    def proc(self, pid):
        return self.procs.get(pid)

    def session(self, cfg, pid, sid, name, cwd=None, alive=True, transcript=True):
        cwd = cwd or self.work
        d = os.path.join(self.home, cfg, "sessions")
        os.makedirs(d, exist_ok=True)
        with open(os.path.join(d, f"{pid}.json"), "w") as f:
            json.dump({"pid": pid, "procStart": str(1000 + pid), "sessionId": sid, "cwd": cwd, "name": name}, f)
        if alive:
            self.procs[pid] = ([b"/usr/bin/claude", b"--resume"], str(1000 + pid))
        if transcript:
            p = os.path.join(self.home, cfg, "projects", rp.project_key(cwd))
            os.makedirs(p, exist_ok=True)
            with open(os.path.join(p, sid + ".jsonl"), "w") as f:
                f.write("{}\n")

    def write(self, rel, text):
        path = os.path.join(self.home, rel)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w") as f:
            f.write(text)

    def run_prep(self):
        out = io.StringIO()
        import contextlib
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(io.StringIO()):
            rc = rp.main([], home=self.home, proc=self.proc)
        self.assertEqual(rc, 0)
        with open(os.path.join(self.home, ".cwb", "reopen-list.tsv")) as f:
            return [line.rstrip("\n").split("\t") for line in f]

    def test_live_sessions_and_extras_are_listed(self):
        self.session(".claude", 101, A, "api")
        self.session(".claude-acct2", 102, B, "ios")
        self.session(".claude", 103, C, "dead", alive=False)
        self.write(".cwb/reopen-extra.tsv", f"# name\tcwd\tid\nnotes\t{self.work}\t{D}\n")
        rows = self.run_prep()
        self.assertEqual([r[2] for r in rows], [A, B, D])
        self.assertEqual(rows[0][:2], ["api", self.work])
        self.assertEqual(len(rows[0]), 4, "name, cwd, id, prompt")
        # account 2's transcript is copied into account 1 for --resume
        self.assertTrue(os.path.exists(os.path.join(self.home, ".claude", "projects", rp.project_key(self.work), B + ".jsonl")))

    def test_skip_list_leaves_sessions_out(self):
        self.session(".claude", 101, A, "api")
        self.session(".claude", 102, B, "ios")
        self.write(".cwb/reopen-extra.tsv", f"notes\t{self.work}\t{D}\n")
        self.write(".cwb/reopen-skip.tsv", f"# switched off on the phone\n{B}\tios\n{D}\n")
        rows = self.run_prep()
        self.assertEqual([r[2] for r in rows], [A])

    def test_a_process_reusing_the_pid_is_not_the_session(self):
        self.session(".claude", 101, A, "api")
        self.procs[101] = ([b"/usr/bin/python3"], "1101")
        self.session(".claude", 102, B, "ios")
        self.procs[102] = ([b"/usr/bin/claude"], "999")
        self.assertEqual(self.run_prep(), [])

    def test_prompts_and_windows_copy_from_settings(self):
        self.session(".claude", 101, A, "api")
        other = os.path.join(self.home, "other")
        os.makedirs(other)
        self.session(".claude", 102, B, "misc", cwd=other)
        win = os.path.join(self.home, "win-list.tsv")
        self.write(".config/cwb-remote/reopen.json", json.dumps({
            "windowsList": win, "prompts": [{"cwdPrefix": self.work, "text": "Read your notes."}], "defaultPrompt": "Say back."}))
        rows = self.run_prep()
        self.assertEqual(rows[0][3], "Read your notes.")
        self.assertEqual(rows[1][3], "Say back.")
        with open(win) as f:
            self.assertEqual(len(f.read().splitlines()), 2)

    def test_default_prompt_without_settings(self):
        self.session(".claude", 101, A, "api")
        self.assertEqual(self.run_prep()[0][3], rp.DEFAULT_PROMPT)

    def test_no_transcript_is_left_out(self):
        self.session(".claude", 101, A, "api", transcript=False)
        self.assertEqual(self.run_prep(), [])


if __name__ == "__main__":
    unittest.main(verbosity=2)
