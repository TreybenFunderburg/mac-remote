"""The accounts service: usage snapshot, triggers, requests and events.

Events go out through `out(dict)` (one JSON line each in `serve`):
  snapshot  the whole Usage page (sent when it changes)
  reply     the answer to one request, by its id
  switch    a switch-all job's progress
  signIn    a sign-in flow's state (link and code while waiting)
  alert     something worth a notification (pre-arm, maxed, suggestion)
Logs go to `log(str)` (stderr in `serve`), never to the phone. No log line
holds an email, a token, a sign-in link or a code.
"""

from __future__ import annotations

import json
import os
import threading

from . import registry, rules, usage, util
from .config import PROVIDERS, AUTO_MODES, Account, Config, State
from .signin import SignInFlow
from .switcher import SwitchJob

LIMIT_TAIL = 64 * 1024
ALERT_KEEP_DAYS = 30
ALERT_KEEP_MAX = 300
OWNER_KEEP = 500       # Codex threads whose account history is kept
OWNER_HISTORY = 6      # account changes kept per thread


class OpError(Exception):
    pass


class Service:
    def __init__(self, cfg: Config, out=None, log=None):
        self.cfg = cfg
        self.state = State(cfg)
        self._out = out or (lambda ev: None)
        self._log = log or (lambda line: None)
        self._mu = threading.RLock()
        self.pool: dict = {}
        self.pool_at = 0.0
        self.auth: dict[str, dict] = {}
        self.auth_at = 0.0
        self.codex_usage: dict = {}
        self.claude_sessions: list = []
        self.codex_sessions: list = []
        self.limit_signals: dict[str, float] = {}
        self.jobs: dict[str, SwitchJob] = {}
        self.last_job_end: dict[str, float] = {}
        self.signins: dict[str, SignInFlow] = {}
        self.suggestions: dict[str, dict | None] = {p: None for p in PROVIDERS}
        self._last_snapshot = None
        self._last_snapshot_at = 0.0
        self._transcripts: dict[str, str] = {}
        self._pool_emails: dict[str, str | None] = {}   # memory only; never emitted or logged
        self.stop_event = threading.Event()
        # One refresh at a time: a second caller waits for the running one
        # instead of starting its own ccpool and auth checks.
        self._refresh_mu = threading.Lock()

    # ---- output ----
    def emit(self, ev: dict):
        try:
            self._out(ev)
        except Exception:
            pass

    def log(self, line: str):
        try:
            self._log(line)
        except Exception:
            pass

    def log_move(self, rec: dict):
        util.append_line(os.path.join(self.cfg.state_dir, "moves.jsonl"), rec)
        self.log(f"move {rec['provider']} '{rec['session']}' {rec['from']} -> {rec['to']}: {rec['result']}"
                 + (f" ({rec['note']})" if rec.get("note") else "") + f" in {rec['seconds']} s")

    def emit_switch(self, job: SwitchJob):
        self.emit({"type": "switch", **job.public()})

    def emit_signin(self, flow: SignInFlow):
        self.emit({"type": "signIn", **flow.public()})

    def alert(self, provider: str, kind: str, message: str, key: str | None = None, **extra):
        if key:
            seen = self.state.read()["alerts"]
            if seen.get(key):
                return

            def fn(s):
                s["alerts"][key] = util.iso(util.now())
                prune_alerts(s["alerts"])
            self.state.update(fn)
        self.log(f"alert {provider} {kind}: {message}")
        self.emit({"type": "alert", "provider": provider, "kind": kind, "message": message, **extra})

    # ---- data collection ----
    def refresh(self, force: bool = False):
        if not self._refresh_mu.acquire(blocking=False):
            # Another refresh is running: share its result.
            with self._refresh_mu:
                return
        try:
            self._refresh(force)
        finally:
            self._refresh_mu.release()

    def _refresh(self, force: bool):
        now = util.now()
        poll = float(self.cfg.data["pollSeconds"])
        if force or now - self.pool_at >= poll:
            if any(a.pool_id for a in self.cfg.accounts["claude"]):
                emails: dict = {}
                pool = usage.fetch_pool(self.cfg, emails)
                if "_error" in pool:
                    self.log(f"usage: {pool['_error']}")
                    # Keep the last good numbers; mark the source as failing.
                    self.pool = {**{k: v for k, v in self.pool.items() if not k.startswith("_")},
                                 "_error": pool["_error"], "_fetchedAt": self.pool.get("_fetchedAt")}
                else:
                    self._pool_emails = emails
                    self.pool = pool
            self._codex_usage_due = True
            self.pool_at = now
        if force or now - self.auth_at >= float(self.cfg.data["authCheckSeconds"]):
            for a in self.cfg.accounts["claude"]:
                self.auth[f"claude:{a.id}"] = usage.claude_auth_status(self.cfg, a)
            for a in self.cfg.accounts["codex"]:
                self.auth[f"codex:{a.id}"] = usage.codex_login_status(self.cfg, a)
            self.auth_at = now
        self.scan_sessions()
        if getattr(self, "_codex_usage_due", True):
            # After the scan, so each usage line goes to the account running
            # its thread now (or when it was written).
            self.codex_usage = usage.codex_usage(self.cfg, self.state.read(), self.codex_sessions)
            self._codex_usage_due = False
            self._fast_signals()

    def scan_sessions(self):
        self.claude_sessions = registry.scan_claude(self.cfg)
        self.codex_sessions = registry.scan_codex(self.cfg)
        self._learn_codex_ids()
        self._learn_codex_owners()
        self._fast_signals()

    def note_codex_owner(self, thread_id: str, account_id: str, since: float | None):
        """Record that `account_id` runs this thread from `since` on: usage
        written after that belongs to it, even when the thread was created
        by another account."""
        if not thread_id or not account_id:
            return
        since = since or util.now()

        def fn(st):
            owners = st.setdefault("codexThreadOwner", {})
            hist = owners.get(thread_id) or []
            if hist and hist[-1].get("account") == account_id:
                return
            hist = (hist + [{"account": account_id, "since": since}])[-OWNER_HISTORY:]
            owners[thread_id] = hist
            if len(owners) > OWNER_KEEP:
                newest = sorted(owners.items(), key=lambda kv: kv[1][-1].get("since", 0) if kv[1] else 0)
                for k, _ in newest[:len(owners) - OWNER_KEEP]:
                    owners.pop(k, None)
        self.state.update(fn)

    def _learn_codex_owners(self):
        owners = self.state.read().get("codexThreadOwner", {})
        for s in self.codex_sessions:
            if not s.account:
                continue
            hist = owners.get(s.thread_id) or []
            if not hist or hist[-1].get("account") != s.account.id:
                self.note_codex_owner(s.thread_id, s.account.id, util.proc_start_epoch(s.pid))

    def _learn_codex_ids(self):
        learned = {}
        for s in self.codex_sessions:
            if not s.account:
                continue
            meta = registry.rollout_meta(s.rollout)
            started = util.proc_start_epoch(s.pid)
            # Only a thread this process created names this account (a resumed
            # thread names the account that started it).
            if meta.get("creator") and meta.get("at") and started and abs(meta["at"] - started) < 120:
                learned[s.account.id] = meta["creator"]
        if learned:
            st = self.state.read()
            if any(st["codexAccountIds"].get(k) != v for k, v in learned.items()):
                self.state.update(lambda s: s["codexAccountIds"].update(learned))

    def _fast_signals(self):
        """A usage-limit error in a live session's transcript, written after
        that session started on its current account, counts as maxed now."""
        window = float(self.cfg.switch["limitSignalMinutes"]) * 60
        sig: dict[str, float] = {}
        for s in self.claude_sessions:
            if not s.account:
                continue
            path = self._transcripts.get(s.session_id)
            if not path or not os.path.exists(path):
                path = registry.find_transcript(self.cfg, s.session_id)
                if path:
                    self._transcripts[s.session_id] = path
            f = registry.transcript_facts(path, LIMIT_TAIL)
            t = f.limit_error_at
            if t and (s.started_at is None or t >= s.started_at) and util.now() - t < window:
                key = f"claude:{s.account.id}"
                sig[key] = max(sig.get(key, 0), t)
        for a in self.cfg.accounts["codex"]:
            u = self.codex_usage.get(a.id)
            if u and u.get("limitReached") and u.get("at") and util.now() - u["at"] < window:
                sig[f"codex:{a.id}"] = u["at"]
        self.limit_signals = sig

    # ---- views ----
    def views(self, provider: str) -> list[rules.AccountView]:
        sec = self.cfg.section(provider)
        out = []
        counts: dict[str, int] = {}
        for s in (self.claude_sessions if provider == "claude" else self.codex_sessions):
            if s.account:
                counts[s.account.id] = counts.get(s.account.id, 0) + 1
        for a in self.cfg.accounts[provider]:
            auth = self.auth.get(f"{provider}:{a.id}", {})
            if provider == "claude":
                kind = "native" if a.native else "pool"
                p = self.pool.get(a.pool_id or "", {}) if a.pool_id else {}
                v = rules.AccountView(
                    id=a.id, label=a.label, provider=provider, kind=kind,
                    signed_in=auth.get("signedIn") if a.native else (p.get("status") == "ok" or p.get("setupTokenReady")),
                    status=p.get("status", "unknown") if a.pool_id else ("ok" if auth.get("signedIn") else "unknown"),
                    plan=p.get("plan") or auth.get("subscription"),
                    windows=p.get("windows", []), checked_at=p.get("checkedAt"),
                    others_using=p.get("othersUsing", 0), setup_token_ready=p.get("setupTokenReady", False),
                    login_expires_at=auth.get("loginExpiresAt"),
                    remote_control=a.native and bool(sec.get("remoteControl", True)),
                )
            else:
                u = self.codex_usage.get(a.id, {})
                v = rules.AccountView(
                    id=a.id, label=a.label, provider=provider, kind="codex",
                    signed_in=auth.get("signedIn"),
                    status="ok" if auth.get("signedIn") else "unknown",
                    windows=u.get("windows", []), checked_at=u.get("at"),
                )
            if provider == "claude" and a.native and a.pool_id:
                h_dir, h_pool = auth.get("emailHash"), (self.pool.get(a.pool_id) or {}).get("emailHash")
                v.wrong_account = bool(h_dir and h_pool and h_dir != h_pool)
            v.excluded = a.id in (sec.get("exclude") or [])
            v.sessions = counts.get(a.id, 0)
            v.limit_signal_at = self.limit_signals.get(f"{provider}:{a.id}")
            rules.evaluate(v, sec.get("blockingWindows") or ["5h", "week"], float(sec["threshold"]),
                           float(self.cfg.switch["limitSignalMinutes"]) * 60)
            out.append(v)
        return out

    def best(self, provider: str, views=None, exclude_active: bool = True) -> rules.AccountView | None:
        views = views if views is not None else self.views(provider)
        st = self.state.read()
        active = st[provider]["active"] if exclude_active else None
        return rules.pick_best(views, st[provider]["lastUsed"], exclude_id=active)

    def snapshot(self) -> dict:
        st = self.state.read()
        out = {"v": 1, "updatedAt": util.iso(util.now())}
        for p in PROVIDERS:
            sec = self.cfg.section(p)
            views = self.views(p)
            active = st[p]["active"]
            best_all = rules.pick_best(views, st[p]["lastUsed"])
            best_other = rules.pick_best(views, st[p]["lastUsed"], exclude_id=active)
            act = next((v for v in views if v.id == active), None)
            prov = {
                "active": active, "activeLabel": act.label if act else None,
                "autoSwitch": sec["autoSwitch"], "threshold": sec["threshold"], "preArm": sec["preArm"],
                "best": best_all.id if best_all else None,
                "next": best_other.id if best_other else None,
                "nextBack": rules.next_back(views),
                "accounts": [v.public(active, best_all.id if best_all else None) for v in views],
                "attention": sum(1 for v in views if v.chip in ("needsSignIn", "stale", "maxed")),
                "sessions": sum(v.sessions for v in views),
            }
            if p == "claude":
                prov["usageSource"] = {"name": "ccpool", "error": self.pool.get("_error"),
                                       "fetchedAt": util.iso(self.pool.get("_fetchedAt"))}
            else:
                prov["usageSource"] = {"name": "codex rollouts", "error": None, "fetchedAt": util.iso(self.pool_at or None)}
            out[p] = prov
        out["switch"] = {p: (self.jobs[p].public() if p in self.jobs else None) for p in PROVIDERS}
        out["suggestions"] = dict(self.suggestions)
        out["signIns"] = [f.public() for f in self.signins.values()]
        return out

    # A snapshot whose only change is a "fetched at" time is not sent again
    # until this many seconds have passed (the phone shows how old usage is).
    SNAPSHOT_HEARTBEAT = 300.0

    @staticmethod
    def _snapshot_key(snap: dict) -> str:
        body = {k: v for k, v in snap.items() if k != "updatedAt"}
        for p in PROVIDERS:
            src = (body.get(p) or {}).get("usageSource")
            if isinstance(src, dict):
                body[p] = {**body[p], "usageSource": {k: v for k, v in src.items() if k != "fetchedAt"}}
        return json.dumps(body, sort_keys=True)

    def emit_snapshot(self, force: bool = False):
        snap = self.snapshot()
        cmp = self._snapshot_key(snap)
        now = util.now()
        stale = now - self._last_snapshot_at >= self.SNAPSHOT_HEARTBEAT
        if force or cmp != self._last_snapshot or stale:
            self._last_snapshot = cmp
            self._last_snapshot_at = now
            self.emit({"type": "snapshot", **snap})
        return snap

    # ---- triggers ----
    def check_triggers(self):
        for p in PROVIDERS:
            sec = self.cfg.section(p)
            mode = sec["autoSwitch"]
            st = self.state.read()
            active = st[p]["active"]
            if not active:
                continue
            views = self.views(p)
            act = next((v for v in views if v.id == active), None)
            if not act:
                continue
            reset_key = act.back_at or act.resets_week or 0
            if act.maxed:
                if p in self.jobs:
                    continue
                if util.now() - self.last_job_end.get(p, 0) < float(self.cfg.switch["cooldownMinutes"]) * 60:
                    continue
                target = rules.pick_best(views, st[p]["lastUsed"], exclude_id=active)
                reason = "limit" if (act.limit_signal_at or (act.blocking_pct or 0) >= 100) else "threshold"
                if not target:
                    self.alert(p, "noTarget", f"{act.label} is maxed and no other {p.title()} account is free.",
                               key=f"noTarget:{p}:{active}:{reset_key}", account=active, label=act.label)
                    continue
                if mode == "off":
                    self.alert(p, "maxed", f"{act.label} is maxed. Auto-switch is off.",
                               key=f"maxed:{p}:{active}:{reset_key}", account=active, label=act.label)
                elif mode == "ask":
                    sug = {"provider": p, "from": active, "fromLabel": act.label, "to": target.id,
                           "toLabel": target.label, "reason": reason, "pct": act.blocking_pct,
                           "sessions": act.sessions, "at": util.iso(util.now())}
                    if (self.suggestions.get(p) or {}).get("to") != target.id:
                        self.suggestions[p] = sug
                        self.alert(p, "switchSuggested",
                                   f"{act.label} is maxed. Move {act.sessions} session(s) to {target.label}?",
                                   key=f"suggest:{p}:{active}:{target.id}:{reset_key}",
                                   account=active, label=act.label, target=target.id, targetLabel=target.label)
                else:
                    try:
                        self.start_switch(p, target.id, reason, "auto", pct=act.blocking_pct)
                        self.alert(p, "switchStarted", f"{act.label} is maxed. Moving sessions to {target.label}.",
                                   account=active, label=act.label, target=target.id, targetLabel=target.label)
                    except OpError as e:
                        self.log(f"auto-switch {p} not started: {e}")
            else:
                if self.suggestions.get(p) and self.suggestions[p]["from"] == active:
                    self.suggestions[p] = None
                if act.blocking_pct is not None and act.blocking_pct >= float(sec["preArm"]):
                    nxt = rules.pick_best(views, st[p]["lastUsed"], exclude_id=active)
                    self.alert(p, "preArm",
                               f"{act.label} is at {act.blocking_pct:.0f}%."
                               + (f" Next: {nxt.label}." if nxt else " No other account is free."),
                               key=f"preArm:{p}:{active}:{reset_key}", account=active, label=act.label,
                               target=nxt.id if nxt else None, targetLabel=nxt.label if nxt else None)

    # ---- actions ----
    def set_active(self, provider: str, account_id: str, why: str = "set from the phone"):
        def fn(s):
            s[provider]["active"] = account_id
            s[provider]["lastUsed"][account_id] = util.now()
        self.state.update(fn)
        acct = self.cfg.account(provider, account_id)
        self.log(f"active {provider} account: {acct.label if acct else account_id} ({why})")
        util.append_line(os.path.join(self.cfg.state_dir, "moves.jsonl"),
                         {"ts": util.iso(util.now()), "provider": provider, "event": "active",
                          "account": account_id, "why": why})

    def start_switch(self, provider: str, target_id: str | None, reason: str, initiator: str,
                     pct: float | None = None) -> SwitchJob:
        with self._mu:
            if provider in self.jobs:
                raise OpError(f"a {provider} switch is already running")
            views = self.views(provider)
            st = self.state.read()
            if target_id is None:
                t = rules.pick_best(views, st[provider]["lastUsed"], exclude_id=st[provider]["active"])
                if not t:
                    raise OpError(f"no other {provider} account is free")
                target_id = t.id
            acct = self.cfg.account(provider, target_id)
            if not acct:
                raise OpError("unknown account")
            v = next(v for v in views if v.id == target_id)
            if v.signed_in is False:
                raise OpError(f"{acct.label} is not signed in")
            lock = util.FileLock(os.path.join(self.cfg.state_dir, f"switch-{provider}.lock"))
            try:
                lock.acquire()
            except util.LockBusy as e:
                raise OpError(f"another switch is running ({e.holder or 'another process'})") from None
            job = SwitchJob(self, provider, acct, reason, initiator, pct=pct, lock=lock)
            self.jobs[provider] = job
            self.suggestions[provider] = None
        self.log(f"switch {provider} -> {acct.label} started ({reason}, by {initiator})")
        job.start()
        return job

    def switch_finished(self, job: SwitchJob):
        with self._mu:
            if self.jobs.get(job.provider) is job:
                del self.jobs[job.provider]
            self.last_job_end[job.provider] = util.now()
        c = job.public()["counts"]
        self.log(f"switch {job.provider} -> {job.target.label} {job.state}: "
                 + ", ".join(f"{k} {v}" for k, v in c.items() if v))
        self.emit({"type": "alert", "provider": job.provider, "kind": "switchDone",
                   "message": f"{job.provider.title()} switch to {job.target.label}: {job.state} "
                              f"({c.get('moved', 0)} moved"
                              + (f", {c.get('still-busy', 0)} still busy" if c.get('still-busy') else "")
                              + (f", {c.get('failed', 0)} failed" if c.get('failed') else "") + ")",
                   "target": job.target.id, "targetLabel": job.target.label, "state": job.state})
        self.emit_snapshot()

    def signin_finished(self, flow: SignInFlow):
        with self._mu:
            self.signins.pop(flow.id, None)
        self.log(f"sign-in {flow.acct.label}: {flow.state}" + (f" ({flow.error})" if flow.error else ""))
        self.auth_at = 0   # re-check sign-in state now
        self.refresh()
        self.emit_snapshot()

    # ---- requests ----
    def _provider(self, req) -> str:
        p = req.get("provider")
        if p not in PROVIDERS:
            raise OpError("provider must be claude or codex")
        return p

    def _account(self, provider: str, req, key: str = "account") -> Account:
        a = self.cfg.account(provider, str(req.get(key) or ""))
        if not a:
            raise OpError("unknown account")
        return a

    def handle(self, req: dict) -> dict:
        rid = req.get("id")
        op = req.get("op")
        try:
            result = self._dispatch(op, req)
            return {"type": "reply", "id": rid, "op": op, "ok": True, "result": result}
        except OpError as e:
            return {"type": "reply", "id": rid, "op": op, "ok": False, "error": str(e)}

    def _dispatch(self, op, req):
        # The page's data goes out as a snapshot event; the reply stays small.
        if op == "snapshot":
            return {"updatedAt": self.emit_snapshot(force=True)["updatedAt"]}
        if op == "refresh":
            self.refresh(force=True)
            return {"updatedAt": self.emit_snapshot(force=True)["updatedAt"]}
        if op == "setActive":
            p = self._provider(req)
            a = self._account(p, req)
            self.set_active(p, a.id)
            self.emit_snapshot()
            return {"active": a.id}
        if op == "switchAll":
            p = self._provider(req)
            target = req.get("target")
            if target is not None:
                target = self._account(p, req, "target").id
            job = self.start_switch(p, target, "manual", req.get("initiator") or "phone")
            return {"to": job.target.id, "toLabel": job.target.label}
        if op == "answerSuggestion":
            p = self._provider(req)
            sug = self.suggestions.get(p)
            if not sug:
                raise OpError("nothing to answer")
            if req.get("accept") is True:
                job = self.start_switch(p, sug["to"], sug["reason"], "phone", pct=sug.get("pct"))
                return {"to": job.target.id}
            self.suggestions[p] = None
            self.emit_snapshot()
            return {"dismissed": True}
        if op == "cancelSwitch":
            p = self._provider(req)
            job = self.jobs.get(p)
            if not job:
                raise OpError("no switch is running")
            job.cancel()
            return {"cancelling": True}
        if op == "forceMove":
            p = self._provider(req)
            job = self.jobs.get(p)
            if not job or not job.force(str(req.get("sessionId") or "")):
                raise OpError("that session is not part of a running switch")
            return {"forced": True}
        if op == "setAutoSwitch":
            p = self._provider(req)
            sec = self.cfg.section(p)
            new = dict(sec)
            if "mode" in req:
                if req["mode"] not in AUTO_MODES:
                    raise OpError("mode must be ask, auto or off")
                new["autoSwitch"] = req["mode"]
            for key in ("threshold", "preArm"):
                if key in req:
                    v = req[key]
                    if not isinstance(v, (int, float)) or isinstance(v, bool) or not 50 <= v <= 100:
                        raise OpError(f"{key} must be 50-100")
                    new[key] = v
            if new["preArm"] > new["threshold"]:
                raise OpError("preArm must not be above threshold")
            for key in ("autoSwitch", "threshold", "preArm"):
                sec[key] = new[key]
            self.cfg.save()
            self.log(f"auto-switch {p}: {sec['autoSwitch']}, threshold {sec['threshold']}, pre-arm {sec['preArm']}")
            self.emit_snapshot()
            return {k: sec[k] for k in ("autoSwitch", "threshold", "preArm")}
        if op == "rename":
            p = self._provider(req)
            a = self._account(p, req)
            label = str(req.get("label") or "").strip()
            if not 0 < len(label) <= 40 or "@" in label or any(ord(c) < 32 for c in label):
                raise OpError("label must be 1-40 characters and not an email")
            for raw in self.cfg.data[p]["accounts"]:
                if raw["id"] == a.id:
                    raw["label"] = label
            a.label = label
            self.cfg.save()
            self.emit_snapshot()
            return {"label": label}
        if op == "signIn":
            p = self._provider(req)
            a = self._account(p, req)
            with self._mu:
                if any(f.acct.id == a.id and f.acct.provider == p for f in self.signins.values()):
                    raise OpError("a sign-in for this account is already running")
                flow = SignInFlow(self, a, email=self._pool_emails.get(a.pool_id or "") if p == "claude" else None)
                self.signins[flow.id] = flow
            flow.start()
            return {"signInId": flow.id}
        if op == "signInInput":
            flow = self.signins.get(str(req.get("signInId") or ""))
            if not flow or not flow.send_input(str(req.get("text") or "")):
                raise OpError("that sign-in is not waiting for a code")
            return {"sent": True}
        if op == "signInCancel":
            flow = self.signins.get(str(req.get("signInId") or ""))
            if not flow:
                raise OpError("no such sign-in")
            flow.cancel()
            return {"cancelling": True}
        if op == "moves":
            n = req.get("n", 50)
            if not isinstance(n, int) or not 1 <= n <= 500:
                raise OpError("n must be 1-500")
            path = os.path.join(self.cfg.state_dir, "moves.jsonl")
            lines = registry.tail_lines(path, 512 * 1024)[-n:]
            out = []
            for l in lines:
                try:
                    out.append(json.loads(l))
                except ValueError:
                    pass
            return {"moves": out}
        raise OpError("unknown op")

    # ---- background loop ----
    def run_loop(self, tick: float = 5.0):
        """Rescan sessions every tick; usage on its own interval; triggers each pass."""
        while not self.stop_event.is_set():
            try:
                self.refresh()
                self.check_triggers()
                self.emit_snapshot()
            except Exception as e:
                self.log(f"poll error: {type(e).__name__}: {e}")
            self.stop_event.wait(tick)


def prune_alerts(alerts: dict) -> None:
    """Alert keys exist so one alert is sent once. Keep the last 30 days, and
    at most 300, so state.json does not grow for ever."""
    cutoff = util.now() - ALERT_KEEP_DAYS * 86400
    for k in [k for k, v in alerts.items() if (util.parse_iso(v) or 0) < cutoff]:
        alerts.pop(k, None)
    if len(alerts) > ALERT_KEEP_MAX:
        for k, _ in sorted(alerts.items(), key=lambda kv: util.parse_iso(kv[1]) or 0)[:len(alerts) - ALERT_KEEP_MAX]:
            alerts.pop(k, None)
