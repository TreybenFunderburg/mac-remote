"""Switch-all: move every live session to the target account.

For each session (account spike, section 5):
1. wait until it is idle (a turn is never cut; `waiting` on a permission
   prompt or question counts as idle and the continue prompt asks again);
2. SIGTERM the exact pid (checked against its start time) and wait for it to
   exit and for its registry record to go;
3. check that nothing else has the conversation open (two-writer guard);
4. start it again in the same pane or a new tab with the target account,
   `--resume <absolute transcript>`, the same model and permission mode,
   `--remote-control <name>` (native accounts), and a short continue prompt;
5. check that a live registry entry for the conversation appears.

One switch per tool at a time (a lock file held for the whole job), one move
per conversation at a time (a per-session lock), and every move is written to
`<stateDir>/moves.jsonl`.

Each move (stop, start again, verify, or put it back) runs in its own
detached process (`cwb-accounts move-one`, a new session that ignores
SIGHUP). Once a session is stopped, nothing that happens to `serve` (the
host quitting, wsl.exe killed) can leave it down: the mover finishes and
logs the result on its own.
"""

from __future__ import annotations

import json
import os
import re
import signal
import subprocess
import sys
import threading
import time

from . import claudecfg, registry, util
from .config import Account, Config
from .launcher import LaunchError, LaunchSpec, launch

MOVED = "moved"
DONE_STATES = ("moved", "gone", "still-busy", "failed", "skipped", "cancelled")


def reason_text(reason: str, from_label: str, pct: float | None) -> str:
    if reason == "limit":
        return f"{from_label} hit its usage limit"
    if reason == "threshold" and pct is not None:
        return f"{from_label} reached {pct:.0f}% of its usage"
    return "you switched accounts from the phone"


def continue_prompt(from_label: str, to_label: str, reason: str, pct: float | None,
                    status: str, forced: bool, ended_on_limit: bool) -> str:
    p = (f"[CWB Remote] This session moved from {from_label} to {to_label} because "
         f"{reason_text(reason, from_label, pct)}. It is the same conversation.")
    if ended_on_limit:
        p += " Your last turn stopped on the usage limit: redo the last step, then continue."
    elif status == "waiting":
        p += " A permission request or question was waiting for an answer: ask it again."
    elif forced and status not in registry.IDLE_STATUSES:
        p += " The move cut your last turn short: check what finished, then continue."
    else:
        p += " If you were in the middle of a task, continue it. If your last task was finished, reply only 'ready'."
    p += (" Background shells, subagents, Monitor watches and /loop timers from before the move have stopped:"
          " start again anything you still need, and read detached launchers' logs for their results.")
    return p


def _tmux_target(cfg: Config, s) -> tuple[str | None, str | None]:
    env = util.proc_env_keys(s.pid, ("TMUX", "TMUX_PANE"))
    socket = env.get("TMUX", "").split(",")[0] or None
    pane = env.get("TMUX_PANE")
    if not pane and getattr(s, "tmux", None):
        m = re.search(r"(%\d+)$", str(s.tmux))
        pane = m.group(1) if m else None
    return socket, pane


class SwitchJob(threading.Thread):
    def __init__(self, svc, provider: str, target: Account, reason: str, initiator: str,
                 pct: float | None = None, lock: util.FileLock | None = None):
        super().__init__(daemon=True, name=f"switch-{provider}")
        self.svc = svc
        self.cfg: Config = svc.cfg
        self.provider = provider
        self.target = target
        self.reason = reason
        self.initiator = initiator
        self.pct = pct
        self.lock = lock
        self.cancel_event = threading.Event()
        self.forced: set[str] = set()
        self.items: dict[str, dict] = {}
        self.order: list[str] = []
        self.state = "planning"
        self.started = util.now()
        self.finished: float | None = None
        self.from_ids: set[str] = set()
        self._mu = threading.Lock()

    # ---- public view ----
    def public(self) -> dict:
        with self._mu:
            items = [dict(self.items[k]) for k in self.order]
        return {
            "provider": self.provider, "state": self.state, "reason": self.reason,
            "initiator": self.initiator, "to": self.target.id, "toLabel": self.target.label,
            "from": sorted(self.from_ids), "startedAt": util.iso(self.started),
            "finishedAt": util.iso(self.finished),
            "counts": {s: sum(1 for i in items if i["state"] == s) for s in
                       ("queued", "waiting-turn", "waiting-background", "moving") + DONE_STATES},
            "sessions": items,
        }

    def _emit(self):
        self.svc.emit_switch(self)

    def _set(self, key: str, **kv):
        with self._mu:
            self.items[key].update(kv)
        self._emit()

    def cancel(self):
        self.cancel_event.set()

    def force(self, session_id: str) -> bool:
        with self._mu:
            it = self.items.get(session_id)
            if not it:
                return False
            self.forced.add(session_id)
            if it["state"] == "still-busy":
                it["state"] = "queued"
                it["queuedAt"] = util.now()
        self._emit()
        return True

    # ---- scanning ----
    def _scan(self):
        if self.provider == "claude":
            return {s.session_id: s for s in registry.scan_claude(self.cfg)}
        return {s.thread_id: s for s in registry.scan_codex(self.cfg)}

    def _movable(self, s) -> str | None:
        """None if movable, else why not."""
        if s.account is None:
            return "its config folder is not in the accounts config"
        if s.account.id == self.target.id:
            return "already on the target"
        if self.provider == "claude" and s.kind not in (None, "interactive"):
            return f"not an interactive session ({s.kind})"
        if s.name in self.cfg.data.get("excludeSessions", []):
            return "excluded in config"
        return None

    def _add(self, s):
        key = s.session_id if self.provider == "claude" else s.thread_id
        with self._mu:
            if key in self.items:
                return
            self.items[key] = {"sessionId": key, "name": s.name, "from": s.account.id,
                               "fromLabel": s.account.label, "state": "queued", "status": s.status,
                               "queuedAt": util.now()}
            self.order.append(key)
            self.from_ids.add(s.account.id)

    # ---- main loop ----
    def run(self):
        try:
            self._run()
        except Exception as e:  # never die silently
            self.state = "failed"
            self.svc.log(f"switch {self.provider} crashed: {type(e).__name__}: {e}")
        finally:
            self.finished = util.now()
            if self.lock:
                self.lock.release()
            self._emit()
            self.svc.switch_finished(self)

    def _run(self):
        sw = self.cfg.switch
        self.svc.set_active(self.provider, self.target.id, why=f"switch ({self.reason})")
        live = self._scan()
        for s in live.values():
            if self._movable(s) is None:
                self._add(s)
        self.state = "running"
        self._emit()
        idle_wait = float(sw["idleWaitMinutes"]) * 60
        spacing = float(sw["spacingSeconds"])
        last_move = 0.0
        while True:
            if self.cancel_event.is_set():
                with self._mu:
                    for it in self.items.values():
                        if it["state"] not in DONE_STATES:
                            it["state"] = "cancelled"
                self.state = "cancelled"
                return
            live = self._scan()
            # New sessions started on a source account during the switch.
            for s in live.values():
                if s.account and s.account.id in self.from_ids and self._movable(s) is None:
                    self._add(s)
            pending = [k for k in self.order if self.items[k]["state"] not in DONE_STATES]
            if not pending:
                break
            moved_one = False
            for key in pending:
                it = self.items[key]
                s = live.get(key)
                if s is None or not s.alive():
                    self._set(key, state="gone", note="ended before it was moved")
                    continue
                if s.account and s.account.id == self.target.id:
                    self._set(key, state="moved", note="already on the target")
                    continue
                forced = key in self.forced
                if not (s.idle or forced):
                    waited = util.now() - it["queuedAt"]
                    if waited > idle_wait:
                        self._set(key, state="still-busy", status=s.status,
                                  note=f"still {s.status} after {idle_wait / 60:.0f} min; tap Move anyway to cut it")
                    else:
                        st = "waiting-background" if s.status == "shell" else "waiting-turn"
                        if it["state"] != st or it.get("status") != s.status:
                            self._set(key, state=st, status=s.status)
                    continue
                if moved_one or util.now() - last_move < spacing:
                    continue   # pacing: one move per pass, spaced out
                self._set(key, state="moving", status=s.status)
                result = self.move(s, forced)
                last_move = util.now()
                moved_one = True
                self._set(key, **result)
            if self.cancel_event.wait(1.0):
                continue
        items = [self.items[k] for k in self.order]
        bad = [i for i in items if i["state"] in ("failed", "still-busy")]
        self.state = "partial" if bad else "done"

    # ---- one move ----
    def move(self, s, forced: bool) -> dict:
        """Runs the move in a detached `move-one` process and waits for its
        result. If this helper is stopping, it stops waiting; the mover
        finishes by itself."""
        if not self.cfg.path or not self.cfg.switch.get("detachedMoves", True):
            return self.move_inline(s, forced)
        key = s.session_id if self.provider == "claude" else s.thread_id
        run_dir = os.path.join(self.cfg.state_dir, "movers")
        os.makedirs(run_dir, mode=0o700, exist_ok=True)
        base = os.path.join(run_dir, f"{key}-{int(time.time() * 1000)}")
        spec = {"provider": self.provider, "target": self.target.id, "key": key, "pid": s.pid,
                "procStart": s.proc_start, "forced": forced, "reason": self.reason, "pct": self.pct,
                "initiator": self.initiator, "serverPid": os.getpid()}
        util.atomic_write_json(base + ".json", spec)
        pkg_parent = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
        env = dict(os.environ, PYTHONPATH=pkg_parent)
        with open(base + ".log", "ab") as log:
            child = subprocess.Popen([sys.executable, "-m", "cwbaccounts.cli", "--config", self.cfg.path,
                                      "move-one", base + ".json"],
                                     stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=log,
                                     env=env, cwd="/", start_new_session=True)
        sw = self.cfg.switch
        limit = float(sw["exitWaitSeconds"]) + 2 * float(sw["verifySeconds"]) + 60
        end = util.now() + limit
        result = None
        while util.now() < end:
            result = util.read_json(base + ".result")
            if isinstance(result, dict):
                break
            if child.poll() is not None:
                result = util.read_json(base + ".result")
                break
            if self.svc.stop_event.is_set():
                return {"state": "moving", "note": "the helper stopped; the move finishes on its own (see the moves log)"}
            time.sleep(0.2)
        if child.poll() is not None:
            # moves.jsonl has the record; the mover's files are done with.
            for ext in (".json", ".result", ".log"):
                try:
                    os.unlink(base + ext)
                except OSError:
                    pass
        if not isinstance(result, dict) or "state" not in result:
            return {"state": "failed", "note": "the mover gave no result; check the session on the PC"}
        return result

    def move_inline(self, s, forced: bool) -> dict:
        t0 = util.now()
        lock = util.FileLock(os.path.join(self.cfg.state_dir, "session-locks", f"{s.session_id if self.provider == 'claude' else s.thread_id}.lock"))
        try:
            lock.acquire()
        except util.LockBusy:
            return {"state": "failed", "note": "another move of this conversation is running"}
        try:
            if self.provider == "claude":
                res = self._move_claude(s, forced)
            else:
                res = self._move_codex(s, forced)
        except LaunchError as e:
            res = {"state": "failed", "note": f"could not start it again: {e}"}
        finally:
            lock.release()
        res["seconds"] = round(util.now() - t0, 1)
        self.svc.log_move({
            "ts": util.iso(util.now()), "provider": self.provider, "session": s.name,
            "sessionId": s.session_id if self.provider == "claude" else s.thread_id,
            "from": s.account.id, "to": self.target.id, "reason": self.reason, "initiator": self.initiator,
            "oldPid": s.pid, "newPid": res.get("newPid"), "statusBefore": s.status, "forced": forced,
            "result": res["state"], "note": res.get("note"), "launch": res.get("launch"),
            "seconds": res["seconds"],
        })
        return res

    def _stop(self, pid: int, start: str | None, record_path: str | None) -> bool:
        if not util.proc_alive(pid, start):
            return True
        try:
            os.kill(pid, signal.SIGTERM)
        except ProcessLookupError:
            return True
        except PermissionError:
            return False
        exit_wait = float(self.cfg.switch["exitWaitSeconds"])
        gone = util.wait_until(lambda: not util.proc_alive(pid, start), exit_wait)
        if gone and record_path:
            util.wait_until(lambda: not os.path.exists(record_path), 3)
        return gone

    def _still_open_claude(self, sid: str, transcript: str, except_pid: int | None = None) -> str | None:
        for other in registry.scan_claude(self.cfg):
            if other.session_id == sid and other.alive() and other.pid != except_pid:
                return f"pid {other.pid} also has this conversation"
        hits = [p for p in util.pids_with_file_open(transcript) if p != except_pid]
        if hits:
            return f"pid {hits[0]} has the transcript open"
        return None

    def _move_claude(self, s, forced: bool) -> dict:
        transcript = registry.find_transcript(self.cfg, s.session_id)
        if not transcript:
            return {"state": "failed", "note": "no transcript found; left running"}
        facts = registry.transcript_facts(transcript)
        argv_old = util.proc_cmdline(s.pid)
        carried, cf = registry.claude_carried_args(argv_old)
        model = facts.model or cf.get("model")
        pmode = facts.permission_mode or cf.get("permissionMode")
        socket, pane = _tmux_target(self.cfg, s)
        # Last look before stopping: never cut a turn that just started.
        rec = util.read_json(s.record_path) or {}
        status_now = str(rec.get("status") or s.status)
        if not forced and status_now not in registry.IDLE_STATUSES:
            return {"state": "waiting-turn", "status": status_now, "note": "a turn started; waiting again"}
        # Two-writer guard, before anything is stopped: no other process may
        # hold this conversation.
        why = self._still_open_claude(s.session_id, transcript, except_pid=s.pid)
        if why:
            return {"state": "failed", "note": f"left running: {why} (two-writer guard)"}
        if not self._stop(s.pid, s.proc_start, s.record_path):
            return {"state": "failed", "note": "did not exit within the wait; left running on the old account"}
        why = self._still_open_claude(s.session_id, transcript)
        if why:
            return {"state": "failed", "note": f"not restarted: {why} (two-writer guard)"}

        def build(target: Account, prompt: str | None) -> tuple[list[str], dict]:
            # Carried flags first (--add-dir takes several values), then
            # --resume last so the prompt is read as the prompt.
            args = list(carried)
            if model:
                args += ["--model", model]
            if pmode:
                args += ["--permission-mode", pmode]
            if cf.get("name"):
                args += ["-n", cf["name"]]
            if target.native:
                if self.cfg.section("claude").get("remoteControl", True):
                    args += ["--remote-control", s.name]
                args += ["--resume", transcript]
                if prompt:
                    args.append(prompt)
                return [self.cfg.bin("claude")] + args, target.env()
            args += ["--resume", transcript]
            # Pool-only account: ccpool passes a setup token, which cannot run
            # Remote Control; ccpool refuses --remote-control.
            if prompt:
                args.append(prompt)
            return [self.cfg.bin("ccpool"), "use", target.pool_id, "--"] + args, {}

        prompt = continue_prompt(s.account.label, self.target.label, self.reason, self.pct,
                                 status_now, forced, facts.ended_on_limit)
        trust_note = None
        if self.target.native:
            # No theme picker or trust question waiting for a person.
            claudecfg.mark_onboarded(self.target)
            trust_note = claudecfg.carry_trust(s.account, self.target, s.cwd)
        argv, env = build(self.target, prompt)
        how = launch(self.cfg, LaunchSpec(argv, env, s.cwd, s.name, socket, pane))
        new = self._verify_claude(s.session_id, transcript, self.target)
        if new:
            note = trust_note if self.target.native else "pool account: Remote Control is not available"
            return {"state": MOVED, "newPid": new.pid, "launch": how, "note": note}
        # Not up in time. A slow start (a new tab, MCP servers) can still be
        # coming up: if any process has the conversation on its command line
        # or open, starting it on the old account too would make two writers.
        late = self._still_open_claude(s.session_id, transcript) or self._resume_pending(transcript)
        if late:
            return {"state": "failed", "launch": how,
                    "note": f"slow to start on the new account; not restarted on the old one: {late} (two-writer guard)"}
        # Not up: put it back on its old account so the conversation stays open.
        back_prompt = (f"[CWB Remote] A move to {self.target.label} did not start, so this session is back on "
                       f"{s.account.label}. Continue where you left off.")
        try:
            argv, env = build(s.account, back_prompt)
            launch(self.cfg, LaunchSpec(argv, env, s.cwd, s.name, socket, pane))
            back = self._verify_claude(s.session_id, transcript, s.account)
        except LaunchError:
            back = None
        return {"state": "failed", "launch": how,
                "note": "did not start on the new account; " +
                        ("restarted on the old account" if back else "restart on the old account failed too")}

    def _resume_pending(self, transcript: str) -> str | None:
        """A live process of ours (not a zombie) that is starting this
        conversation and has not registered yet: the CLI itself (transcript
        on its command line) or the launch script that will run it."""
        me = os.getpid()
        launch_dir = os.path.join(self.cfg.state_dir, "launch") + os.sep
        for pid in util.own_pids():
            if pid == me or not util.proc_alive(pid, None):
                continue
            argv = util.proc_cmdline(pid)
            if transcript in argv:
                return f"pid {pid} is starting with this conversation"
            for a in argv[1:3]:
                if a.startswith(launch_dir) and a.endswith(".sh"):
                    try:
                        with open(a, encoding="utf-8", errors="replace") as f:
                            if transcript in f.read():
                                return f"pid {pid} is starting with this conversation"
                    except OSError:
                        pass
        return None

    def _verify_claude(self, sid: str, transcript: str, want: Account):
        """The conversation is live again on `want`. A copy that came back on
        another account (a wrapper that restarts the CLI when it exits) does
        not count as moved."""
        found = {}

        def up():
            for other in registry.scan_claude(self.cfg):
                if other.account is None or other.account.id != want.id:
                    continue
                if other.alive() and (other.session_id == sid or transcript in util.proc_cmdline(other.pid)):
                    found["s"] = other
                    return True
            return False
        util.wait_until(up, float(self.cfg.switch["verifySeconds"]), 0.5)
        return found.get("s")

    def _move_codex(self, s, forced: bool) -> dict:
        status_now = registry.rollout_state(s.rollout)
        if not forced and status_now != "idle":
            return {"state": "waiting-turn", "status": status_now, "note": "a turn started; waiting again"}
        carried = registry.codex_carried_args(s.argv)
        socket, pane = _tmux_target(self.cfg, s)
        hits = [p for p in util.pids_with_file_open(s.rollout) if p != s.pid]
        if hits:
            return {"state": "failed", "note": f"left running: pid {hits[0]} has the thread open (two-writer guard)"}
        if not self._stop(s.pid, s.proc_start, None):
            return {"state": "failed", "note": "did not exit within the wait; left running on the old account"}
        hits = util.pids_with_file_open(s.rollout)
        if hits:
            return {"state": "failed", "note": f"not restarted: pid {hits[0]} has the thread open (two-writer guard)"}
        prompt = continue_prompt(s.account.label, self.target.label, self.reason, self.pct,
                                 status_now, forced, False)
        argv = [self.cfg.bin("codex"), "resume"] + carried + [s.thread_id, prompt]
        how = launch(self.cfg, LaunchSpec(argv, self.target.env(), s.cwd, s.name, socket, pane))
        found = {}

        def up():
            for other in registry.scan_codex(self.cfg):
                if other.thread_id == s.thread_id and other.alive():
                    found["s"] = other
                    return True
            return False
        if util.wait_until(up, float(self.cfg.switch["verifySeconds"]), 0.5):
            self.svc.note_codex_owner(s.thread_id, self.target.id, util.proc_start_epoch(found["s"].pid))
            return {"state": MOVED, "newPid": found["s"].pid, "launch": how}
        return {"state": "failed", "launch": how,
                "note": f"did not start on the new account; run: codex resume {s.thread_id}"}


def run_move_one(cfg: Config, spec_path: str, log=None) -> int:
    """The detached mover (`cwb-accounts move-one <spec>`): one move, result
    written next to the spec. Ignores SIGHUP and SIGINT, so the end of
    `serve` or of its terminal never stops it half way."""
    from .service import Service
    for sig in (signal.SIGHUP, signal.SIGINT):
        signal.signal(sig, signal.SIG_IGN)
    spec = util.read_json(spec_path)
    result_path = spec_path[:-5] + ".result" if spec_path.endswith(".json") else spec_path + ".result"
    if not isinstance(spec, dict):
        util.atomic_write_json(result_path, {"state": "failed", "note": "bad mover spec"})
        return 2
    svc = Service(cfg, log=log)
    provider = spec.get("provider")
    target = cfg.account(provider, str(spec.get("target") or ""))
    if provider not in ("claude", "codex") or target is None:
        util.atomic_write_json(result_path, {"state": "failed", "note": "bad mover spec"})
        return 2
    job = SwitchJob(svc, provider, target, str(spec.get("reason") or "manual"), str(spec.get("initiator") or "phone"),
                    pct=spec.get("pct"))
    live = job._scan()
    s = live.get(spec.get("key"))
    if s is None or not s.alive() or s.pid != spec.get("pid"):
        util.atomic_write_json(result_path, {"state": "gone", "note": "ended before it was moved"})
        return 0
    res = job.move_inline(s, bool(spec.get("forced")))
    util.atomic_write_json(result_path, res)
    if os.getppid() != spec.get("serverPid"):
        # serve is gone (nobody will read the result); moves.jsonl has it.
        for path in (spec_path, result_path, spec_path[:-5] + ".log"):
            try:
                os.unlink(path)
            except OSError:
                pass
    return 0
