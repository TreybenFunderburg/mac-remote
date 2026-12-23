"""Switch-all: move every live session to the target account.

For each session (account spike, section 5):
1. wait until it is idle (a turn is never cut; `waiting` on a permission
   prompt or question counts as idle and the continue prompt asks again);
2. SIGTERM the exact pid (checked against its start time) and wait for it to
   exit and for its registry record to go;
3. check that nothing else has the conversation open (two-writer guard);
4. start it again IN THE SAME TAB (tab keeper hand-off, the same tmux pane,
   or by adopting the tab's terminal; a new tab only when none of those
   fit) with the target account, `--resume <absolute transcript>`, the same
   model and permission mode, `--remote-control <name>` (native accounts),
   and a short continue prompt;
5. verify it is back: the process is up on the target account, the
   transcript is growing again, and Remote Control is registered (its
   record carries a Remote Control session id). If Remote Control does not
   come back by itself, `/remote-control <name>` is typed into the session
   once it is idle (keeper and tmux sessions only).

Busy sessions are never cut: the rest move first, and a busy one is tried
again every pass and moves the moment its turn ends (for up to
`busyRetryMinutes`; "Move anyway" cuts it after Face ID).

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

from . import claudecfg, keeper, registry, util
from .config import Account, Config
from .launcher import LaunchError, LaunchSpec, launch, plan_for, write_script

MOVED = "moved"
DONE_STATES = ("moved", "gone", "failed", "skipped", "cancelled", "left-busy")
RC_URL_RE = re.compile(r"^session_[A-Za-z0-9]{8,64}$")


def remote_control_url(bridge) -> str | None:
    """The claude.ai link of a Remote Control session id (opens in the
    Claude app when it is installed)."""
    if isinstance(bridge, str) and RC_URL_RE.match(bridge):
        return "https://claude.ai/code/" + bridge
    return None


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


def _stays_stopped(pid: int, seconds: float = 0.4) -> bool:
    """The process is paused (T) now and through `seconds` of checks."""
    if not util.wait_until(lambda: util.proc_state(pid) == "T", 1.0, 0.01):
        return False
    end = util.now() + seconds
    while util.now() < end:
        if util.proc_state(pid) != "T":
            return False
        time.sleep(0.01)
    return True


def _size(path: str) -> int:
    try:
        return os.stat(path).st_size
    except OSError:
        return -1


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
                 pct: float | None = None, lock: util.FileLock | None = None, auto_target: bool = False,
                 undo_of: dict | None = None):
        super().__init__(daemon=True, name=f"switch-{provider}")
        self.svc = svc
        self.cfg: Config = svc.cfg
        self.provider = provider
        self.target = target
        self.reason = reason
        self.initiator = initiator
        self.pct = pct
        self.lock = lock
        # The helper picked the target (auto-switch, "best"): a target whose
        # login fails its check is skipped for the next best one.
        self.auto_target = auto_target
        self.undo_of = undo_of
        self.cancel_event = threading.Event()
        self.forced: set[str] = set()
        self.items: dict[str, dict] = {}
        self.order: list[str] = []
        self.state = "planning"
        self.started = util.now()
        self.finished: float | None = None
        self.from_ids: set[str] = set()
        self.previous_active: str | None = None
        self.prearm: dict | None = None
        self._mu = threading.Lock()

    # ---- public view ----
    def public(self) -> dict:
        with self._mu:
            items = [dict(self.items[k]) for k in self.order]
        return {
            "provider": self.provider, "state": self.state, "reason": self.reason,
            "initiator": self.initiator, "to": self.target.id, "toLabel": self.target.label,
            "from": sorted(self.from_ids), "previous": self.previous_active,
            "startedAt": util.iso(self.started), "finishedAt": util.iso(self.finished),
            "prearm": self.prearm, "undo": bool(self.undo_of),
            "counts": {s: sum(1 for i in items if i["state"] == s) for s in
                       ("queued", "waiting-turn", "waiting-background", "still-busy", "moving") + DONE_STATES},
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
            if not it or it["state"] in DONE_STATES:
                return False
            self.forced.add(session_id)
            if it["state"] == "still-busy":
                it["state"] = "queued"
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
                               "queuedAt": util.now(), "checks": {}}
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

    def _prearm(self) -> bool:
        """Prove the target's login works before anything moves. With an
        auto-picked target, a failing one is skipped for the next best."""
        tried: set[str] = set()
        while True:
            self.state = "checking"
            self._emit()
            res = self.svc.prearm_check(self.provider, self.target)
            self.prearm = {"account": self.target.id, "label": self.target.label, **res}
            self._emit()
            if res.get("ok"):
                return True
            tried.add(self.target.id)
            self.svc.log(f"switch {self.provider}: {self.target.id} failed its sign-in check ({res.get('error')})")
            if not self.auto_target or self.cancel_event.is_set():
                return False
            nxt = self.svc.best(self.provider, skip=tried | self.svc.prearm_failed_ids(self.provider))
            if not nxt:
                return False
            acct = self.cfg.account(self.provider, nxt.id)
            if acct is None:
                return False
            self.target = acct

    def _run(self):
        sw = self.cfg.switch
        self.previous_active = self.svc.state.read()[self.provider]["active"]
        if not self._prearm():
            self.state = "failed"
            return
        self.svc.set_active(self.provider, self.target.id, why=f"switch ({self.reason})")
        live = self._scan()
        for s in live.values():
            if self._movable(s) is None:
                self._add(s)
        self.state = "running"
        self._emit()
        idle_wait = float(sw["idleWaitMinutes"]) * 60
        busy_cap = max(idle_wait, float(sw.get("busyRetryMinutes", 120)) * 60)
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
                    if waited > busy_cap:
                        self._set(key, state="left-busy", status=s.status,
                                  note=f"still {s.status} after {busy_cap / 60:.0f} min; left on {s.account.label}")
                    elif waited > idle_wait:
                        # The rest have moved on; this one is retried every
                        # pass and moves the moment its turn ends.
                        if it["state"] != "still-busy" or it.get("status") != s.status:
                            self._set(key, state="still-busy", status=s.status,
                                      note=f"still {s.status} after {idle_wait / 60:.0f} min; it moves when its turn ends"
                                           " (or tap Move anyway)")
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
                if result.get("state") == "waiting-turn":
                    # A turn started right before the stop: back in the queue.
                    result["state"] = "waiting-turn" if util.now() - it["queuedAt"] <= idle_wait else "still-busy"
                self._set(key, **result)
            if self.cancel_event.wait(1.0):
                continue
        items = [self.items[k] for k in self.order]
        bad = [i for i in items if i["state"] in ("failed", "left-busy")]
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
        limit = (float(sw["exitWaitSeconds"]) + 2 * float(sw["verifySeconds"])
                 + float(sw.get("remoteControlSeconds", 45)) + 150)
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
            gone = not util.proc_alive(s.pid, s.proc_start)
            res = {"state": "failed", "note": (f"stopped, but could not start it again ({e}); resume it from the phone"
                                               if gone else f"left running: {e}")}
        finally:
            lock.release()
        res["seconds"] = round(util.now() - t0, 1)
        self.svc.log_move({
            "ts": util.iso(util.now()), "provider": self.provider, "session": s.name,
            "sessionId": s.session_id if self.provider == "claude" else s.thread_id,
            "from": s.account.id, "to": self.target.id, "reason": self.reason, "initiator": self.initiator,
            "oldPid": s.pid, "newPid": res.get("newPid"), "statusBefore": s.status, "forced": forced,
            "result": res["state"], "note": res.get("note"), "launch": res.get("launch"),
            "checks": res.get("checks"), "seconds": res["seconds"],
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
        try:
            plan = plan_for(self.cfg, s.pid, socket, pane)
        except LaunchError as e:
            return {"state": "failed", "note": f"left running: {e}"}
        if plan.mode == "tmux":
            # The pane the plan found (maybe from the tab's shell) is where
            # the next session starts, and where a failed move goes back to.
            socket, pane = plan.tmux_socket, plan.tmux_pane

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
        spec = LaunchSpec(argv, env, s.cwd, s.name, socket, pane)
        size_before = _size(transcript)
        keeper_pid = None
        if plan.mode == "handoff":
            # The keeper starts the next session in this tab the moment the
            # old one exits.
            script = write_script(self.cfg, spec, keep_shell=False)
            keeper.write_handoff(self.cfg.state_dir, plan.keeper_pid, script, s.session_id)
            keeper_pid = plan.keeper_pid
            if not self._stop(s.pid, s.proc_start, s.record_path):
                return {"state": "failed", "note": "did not exit within the wait; it starts on the new account when it exits"}
            how = {"mode": "handoff", "where": "same tab"}
        elif plan.mode == "adopt":
            how, err = self._adopt(s, transcript, plan, spec)
            if err and how.get("stoppedOld"):
                why = self._still_open_claude(s.session_id, transcript)
                if why:
                    return {"state": "failed", "note": f"not restarted: {why} (two-writer guard)"}
                how = launch(self.cfg, spec)
                how["note"] = err + "; started in a new tab"
            elif err:
                return {"state": "failed", "note": err}
            keeper_pid = how.pop("keeperPid", None)
        else:
            if not self._stop(s.pid, s.proc_start, s.record_path):
                return {"state": "failed", "note": "did not exit within the wait; left running on the old account"}
            why = self._still_open_claude(s.session_id, transcript)
            if why:
                return {"state": "failed", "note": f"not restarted: {why} (two-writer guard)"}
            how = launch(self.cfg, spec)
        new = self._verify_claude(s.session_id, transcript, self.target)
        if new:
            checks = self._check_back(new, transcript, size_before, plan, keeper_pid, s.name)
            note = trust_note if self.target.native else "pool account: Remote Control is not available"
            if self.target.native and not checks.get("remoteControl"):
                rc = "Remote Control did not come back; type /remote-control in the session"
                note = f"{note}; {rc}" if note else rc
            return {"state": MOVED, "newPid": new.pid, "launch": how, "note": note, "checks": checks,
                    "remoteControlUrl": checks.pop("url", None), "account": self.target.id,
                    "accountLabel": self.target.label}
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

    def _adopt(self, s, transcript: str, plan, spec: LaunchSpec) -> tuple[dict, str | None]:
        """Pause the tab's shell, stop the session, and run the next one in
        the same tab through a keeper. The shell is never left paused when
        something fails."""
        try:
            os.kill(plan.stop_pid, signal.SIGSTOP)
        except (ProcessLookupError, PermissionError):
            return {}, "left running: could not pause the tab's shell"
        ok = False
        try:
            # Something may resume it at once (tmux does that to its panes):
            # then the shell and the new session would both read the tab.
            # It must stay paused for a moment before the session is stopped.
            if not _stays_stopped(plan.stop_pid):
                return {}, "left running: the tab's shell would not stay paused (tmux or a job-control parent resumes it)"
            if not self._stop(s.pid, s.proc_start, s.record_path):
                return {}, "did not exit within the wait; left running on the old account"
            if not _stays_stopped(plan.stop_pid, 0.2):
                # The session is down and the shell has the tab back: start
                # it in a new tab instead (below).
                return {"stoppedOld": True}, "the tab's shell was resumed when the session stopped"
            why = self._still_open_claude(s.session_id, transcript)
            if why:
                return {}, f"not restarted: {why} (two-writer guard)"
            script = write_script(self.cfg, spec, keep_shell=False)
            env = dict(os.environ)
            env.update(plan.term_env)
            env.setdefault("TERM", "xterm-256color")
            kpid = keeper.spawn_keeper(self.cfg.state_dir, plan.tty, script, plan.stop_pid, plan.stop_start,
                                       env, self.cfg.path)
            ok = True
            return {"mode": "adopt", "where": "same tab", "keeperPid": kpid}, None
        finally:
            if not ok:
                keeper.resume_shell(plan.stop_pid, plan.stop_start)

    def _check_back(self, new, transcript: str, size_before: int, plan, keeper_pid: int | None,
                    name: str) -> dict:
        """After the new process registered: is the transcript growing, and
        is Remote Control on? Types /remote-control once if it did not come
        back by itself (only where the helper can type: keeper or tmux)."""
        sw = self.cfg.switch
        checks = {"process": True, "transcript": False, "remoteControl": False}
        want_rc = self.target.native and self.cfg.section("claude").get("remoteControl", True)
        rc_wait = float(sw.get("remoteControlSeconds", 45))
        end = util.now() + max(rc_wait, float(sw["verifySeconds"]))
        typed = False
        while True:
            if not checks["transcript"] and _size(transcript) > size_before:
                checks["transcript"] = True
            rec = util.read_json(new.record_path) or {}
            url = remote_control_url(rec.get("bridgeSessionId"))
            if url:
                checks["remoteControl"] = True
                checks["url"] = url
            done = checks["transcript"] and (checks["remoteControl"] or not want_rc)
            if done or not new.alive():
                break
            if util.now() >= end:
                if want_rc and not checks["remoteControl"] and not typed:
                    typed = True
                    if self._type_remote_control(new, plan, keeper_pid, name):
                        checks["typedRemoteControl"] = True
                        end = util.now() + 20
                        continue
                break
            time.sleep(0.5)
        if not want_rc:
            checks.pop("remoteControl", None)
        return checks

    def _type_remote_control(self, new, plan, keeper_pid: int | None, name: str) -> bool:
        """Type `/remote-control <name>` into the session, only while it is
        idle at its prompt and still has no Remote Control (typed into a
        connected session it would open the status panel instead)."""
        safe = "".join(c for c in name if c.isalnum() or c in " ._-")[:40].strip()
        text = "/remote-control" + (f" {safe}" if safe else "")
        if not util.wait_until(lambda: (util.read_json(new.record_path) or {}).get("status") == "idle", 90, 0.5):
            return False
        rec = util.read_json(new.record_path) or {}
        if rec.get("bridgeSessionId") or rec.get("status") != "idle":
            return False
        if keeper_pid and util.proc_alive(keeper_pid, None):
            return keeper.write_inject(self.cfg.state_dir, keeper_pid, text)
        if plan.mode == "tmux" and plan.tmux_pane:
            from .launcher import _tmux
            r1 = _tmux(self.cfg, plan.tmux_socket, "send-keys", "-t", plan.tmux_pane, "-l", text)
            r2 = _tmux(self.cfg, plan.tmux_socket, "send-keys", "-t", plan.tmux_pane, "Enter")
            return r1.returncode == 0 and r2.returncode == 0
        return False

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
