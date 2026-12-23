# Accounts: usage, one active account, switch everything

`cwb-accounts` runs in WSL. The Windows host starts it once
(`--accounts-helper`) and passes the phone's Accounts page through to it.
Python 3, standard library only.

It does four things:

1. **Usage page data.** For each account: 5-hour and weekly use, when they
   reset, signed in or not, and how many sessions run on it.
2. **One active account per tool.** New sessions use it.
3. **Switch everything.** When the active account is maxed (or you tap
   "Switch all now"), every session moves to the next best account and
   continues the same conversation, with Remote Control back on.
4. **Sign in from the phone.** Each account is signed in once, from the phone.
   The phone shows the sign-in link (Open, Copy, Share: whoever owns that
   account can approve it) and a field for the code. While the link is
   shown, the helper checks the account's status every 5 seconds, so a
   sign-in finished anywhere flips the row to Signed in by itself. Nothing
   opens on the PC. A login that ends within 10 days gets a warning.

## Why not just run /login in every session?

Because `/login` cannot do this job:

- It changes only the session you type it in. Other running sessions keep
  using the old account, even after the new login is saved on disk.
- It needs a person to approve it in a browser every time.
- Two accounts sharing one config folder fight over one credentials file.
  In a test, the old session blanked the file that held the new login.
- Remote Control belongs to the account that started it. When the account
  changes, every Remote Control session on the PC disconnects anyway.

So each account gets **its own config folder, signed in once**. A switch then
restarts each session in its own terminal with the next account's folder. The
conversation and Remote Control both carry on. Each session is down about
5-15 seconds. Nobody has to type anything.

## How one session moves

1. Wait until it is idle. A turn is never cut. A session waiting on a
   permission prompt or a question counts as idle, and it asks again after
   the move.
2. Check that no other process has the conversation open.
3. Send SIGTERM to its exact process (checked by start time). Wait for it to
   exit.
4. Start it again with:
   `CLAUDE_CONFIG_DIR=<next account> claude [same flags] --model <same>
   --permission-mode <same> --remote-control "<name>" --resume <absolute
   transcript> "<continue prompt>"`.
   Model and permission mode come from the transcript (the latest values).
5. Check that the session is back within 30 seconds. If it is not, start it
   again on the old account and report the failure.
6. Verify it, and show each check on the phone: **process** up (the
   registry record with the same conversation id), **transcript** growing
   (the continue prompt was written), and **Remote Control** registered (a
   `bridgeSessionId` within `remoteControlSeconds`, default 45). If Remote
   Control did not come back, the helper types `/remote-control <name>` once,
   only into an idle session with no Remote Control (typing it into a
   connected session would open its menu). The moved row then carries the
   session's link, `https://claude.ai/code/<bridgeSessionId>`.

Where it starts again (always the same tab):

- **tmux:** the same pane (typed into the shell that is left, or respawned).
  A pane is found from the session's `TMUX_PANE`, or from its shell's when
  the session was started with a cleaned environment. A tmux pane is never
  adopted: tmux resumes a paused pane process at once.
- **Tab started by CWB Remote** (`cwb-remote launch`) or already moved
  once: a hand-off. The helper writes `<stateDir>/keepers/<pid>.json`
  naming the next launch script, then stops the session; the process that
  started it (cwb-remote or the tab keeper) runs that script in the same
  tab. The file is used once, must be under 5 minutes old, and must name a
  script in `<stateDir>/launch/` owned by you and writable only by you.
- **Any other tab** (a shell in Windows Terminal): the tab keeper adopts it.
  The tab's shell is paused (SIGSTOP), the session is stopped, and a
  detached keeper (`cwb-accounts keep`) opens the same terminal and runs
  the new session in its own pseudo-terminal, passing keys, output and
  window size through. When the session ends for good, the keeper restores
  the terminal and resumes the shell (SIGCONT), so the tab is as it was. If
  the move fails, the shell is resumed at once. The shell must stay paused
  for a moment before the session is stopped; if something resumes it, the
  session is left running. (The kernel refuses typed input injection, so the
  keeper is the only same-tab way.)
- `"launcher": {"sameTab": false}` goes back to a new Windows Terminal tab
  in the same window.

The continue prompt says which account it moved from and why. It tells
Claude to redo the last step if the turn stopped on the usage limit. It also
says that background shells, subagents, Monitor watches and /loop timers
stopped, and to check the logs of detached launchers.

**What a move loses:** background shells, subagents, Monitor watches, `/loop`
timers and "allow for this session" grants. The first turn on the new account
reads the whole conversation again (the prompt cache is per account). The
Remote Control session is new: it shows up under the new account in the
Claude app.

A session that is still busy after the idle wait (`idleWaitMinutes`,
default 10, set on the phone) is shown as **still busy**: the rest move, and
it keeps being checked and moves by itself when its turn ends. After
`busyRetryMinutes` (default 120) it is left on the old account and reported.
It is never stopped unless you tap **Move anyway**.

Face ID: switching all, accepting a suggestion, Undo, changing the active
account and Move anyway need it. The PC first answers `needsConfirm` with a
nonce, and the phone sends the request again with a proof over
`accounts.<op>` and its params (the same proof as the PC's high-risk
actions): `provider` always, plus `target` ("" = best) for switchAll,
`account` for setActive, `accept` ("true") for answerSuggestion and
`sessionId` for forceMove.

**Pre-arm before the cutover:** before any session stops, the target
account's sign-in is checked with one tiny prompt (`claude -p` under its
folder, Haiku, no tools, no transcript; `prearmProbe`: message, status or
off). If it fails, nothing moves; an automatic switch tries the next
account with room instead. A good check is reused for 30 minutes; a failed
account is skipped for 30 minutes.

**Undo:** for `undoMinutes` (default 120) after a switch, the phone's banner
and the Usage page offer **Switch back**: a normal switch to the account it
came from. An undo cannot be undone again.

**Log:** `moves.jsonl` holds every switch (`switchStart`, `switchEnd`) and
every move with its checks. The phone's log sheet asks for the last 100
lines (op `log`).

Each move runs in its own process (`cwb-accounts move-one`, a new session
that ignores hang-ups). If the helper or the Windows host stops during a
move, the move still finishes; the result is written to
`<stateDir>/movers/` and `moves.jsonl`. `"detachedMoves": false` in the
config runs moves inside the helper instead (tests only).

## When it switches by itself

The helper checks usage every 60 seconds and live sessions every 5 seconds.

- **Maxed** = a 5-hour or weekly window at or over the threshold (default
  100%), or a "You've hit your limit" error in a live session's transcript.
  The error counts only if it came after the session started on its current
  account.
- **Pre-arm** at 95%: one notification naming the next account. The phone's
  auto-switch sheet sets the threshold (50-100%, in steps of 5) and keeps the
  pre-arm line at or below it; the helper refuses a pre-arm above the
  threshold.
- **Auto-switch** setting per tool:
  - `ask` (default): one notification, and the switch starts when you tap
    Yes.
  - `auto`: it starts at once.
  - `off`: notify only.
- **Best account** (the picker): signed in on the PC (pool-only accounts are
  never picked), 5-hour window not maxed, nobody else on it, at least
  `roomFloor` left (default 10%, 0-50), and its pre-arm did not just fail.
  Among those, the one whose **weekly window resets soonest** wins, because
  its unused allowance expires first. Ties: more room left (100 minus the
  fuller of its 5-hour and weekly windows), then the order you dragged on
  the phone. A **pinned** account (`pin`) wins whenever it qualifies. When a
  window's reset time passes it counts as empty again (full room) until the
  next reading. The phone shows the pick and why: "Next: Claude 4 (resets
  Fri 6 PM, 100% left)". `setAutoSwitch` takes `roomFloor` (whole number
  0-50) and `pin` (an account id; `""` or null clears it). On the phone: the
  pin button on each row of the order sheet, and "Skip accounts under" in
  the auto-switch settings.
- After a switch it waits 5 minutes before it checks again.

## Usage read on the PC (when the tracker is stale)

The shared tracker (`ccpool list --json`) is read-only to us and its login
for an account can go stale ("Needs sign-in", numbers days old). So for every
Claude account signed in on the PC, the helper also reads usage itself when
the freshest number it has is older than `pcUsageMinutes` (default 20; 0 =
off), and at every pre-arm check:

- It runs one tiny prompt under that account's own config dir:
  `claude -p --model haiku --tools "" --system-prompt ... --setting-sources
  project --strict-mcp-config --no-session-persistence --output-format
  stream-json`, from an empty folder. No user hooks, MCP servers or tools
  run and nothing is saved. Each probe is about 700 tokens.
- The CLI's own `rate_limit_event` gives utilization and reset time for the
  windows at or past a warning level (the 5-hour and weekly windows). A window
  it leaves out is under its warning level and keeps the tracker's number.
  Only those numbers are kept; no token is read or printed, and the CLI
  refreshes its login in its own dir (never a second copy of a token).
- For each window the fresher reading wins. Every window carries `from`
  (`pc` or `tracker`) and `at`; the account carries `usageFrom` (`pc`,
  `tracker` or `mixed`) and `checkedAt` (the oldest reading on the row). The
  phone shows "From the PC · 3m ago", "From the tracker · 2d ago" or both,
  in amber when a tracker number is over a day old.
- A fresh PC reading also clears the tracker's "Needs sign-in" for that row:
  the login on the PC works.

`claude -p "/usage"` gives the same weekly numbers without a model call, but
it also scans every local transcript (about 100 s of CPU for a big history),
so it is not used.

## Codex

- One `CODEX_HOME` per account. Each home links `sessions/` to the shared
  home, so a thread can be resumed from any account.
- Sign-in: `codex login --device-auth`. The phone shows the code large, with
  the link.
- Usage: the newest `token_count` event in the rollout files. It counts for
  the account the thread is running on now; after a move, the helper
  remembers which account ran each thread (last 500 threads). A thread
  nobody has seen running falls back to its `creator_account_id`.
- A move: SIGTERM when the thread's last event is `task_complete`. Then
  `CODEX_HOME=<next> codex resume [same flags] <thread id> "<continue
  prompt>"`.
- Codex usage will move to a broker op once one exists in claude-pool.

## One-time setup

```sh
cd host-win/wsl
./cwb-accounts init-config          # writes ~/.config/cwb-remote/accounts.json from the ccpool roster
./cwb-accounts check-config         # lists the accounts and their folders
```

Run `init-config` in a normal shell: it records that shell's PATH in the
config (plus the folder of `wt.exe`), because `wsl.exe -e` starts the helper
with a bare PATH that has no `claude`, `ccpool` or `codex` on it.

`init-config` makes Claude 1 = `~/.claude`, matched to the pool row it is
signed in to. Claude 2 and up get `~/.claude-accounts/claude-N`. Codex 1 =
`~/.codex`, and Codex 2-3 get `~/.codex-accounts/codex-N`. Labels default to
"Claude 1..11" and "Codex 1..3". Rename them in the config or from the phone.
**The config is local and untracked.** It must never hold an email, a token
or a password; `poolId` values can contain an email, so they stay in this
file only. See `accounts.example.json`.

Then sign in to each account once from the phone: **Accounts > Sign in**.
The helper makes the folder (mode 0700) and turns on
`remoteControlAtStartup`. It marks first-run setup done, so no theme picker
waits for a person. It links the shared CLAUDE.md, skills, commands and
agents. Then it runs `claude auth login`, prefilled with the account that
the usage row belongs to. If a folder is signed in to a different account
than its usage row, the card says "sign in again" and that account is never
a switch target.

Start the host with the helper (whoever installs the host does this):

```
WinRemoteHost.exe --accounts-helper /home/<user>/.../host-win/wsl/cwb-accounts [--accounts-config <path>] [--wsl-distro Ubuntu]
```

For the installed host, give the same values to `install.ps1`
(`-AccountsHelper`, `-AccountsConfig`, `-WslDistro`); the logon task passes
them on.

## Safety

- It never reads a token or a credentials file. Sign-in state comes from
  `claude auth status --json` and from the exit code of `codex login status`.
  Usage comes from `ccpool list --json`. Emails in that JSON are dropped at
  once. One is used only in memory, to prefill a sign-in.
- Sign-in links, device codes and pasted codes go to the phone or to the
  CLI's input only. They are never logged or written to disk.
- **Two writers:**
  - One switch per tool at a time, guarded by a lock file that also stops a
    second helper.
  - One `serve` per state folder.
  - One move per conversation at a time.
  - A Resume from the phone is refused while a move of that conversation
    holds its lock (`<stateDir>/session-locks/<id>.lock`); `cwb-remote`
    reads `stateDir` from the default config path.
  - No restart while any other process has the transcript open.
- At most 8 requests run at once; more get "the helper is busy; try again".
  A refresh that starts while another one runs waits for it.
- Writes to `.claude.json` (trust answers) take a lock file next to it, read
  it again, and replace it only if nobody changed it meanwhile; otherwise
  they try again. Claude's own writes are not lost.
- Alerts already sent are kept for 30 days, 300 at most.
- The Windows host checks every request against a fixed list of operations
  with typed, bounded fields. It rewrites the request before the helper sees
  it. Only an authenticated phone can send one.
- Moved sessions start with the token variables removed. A native account
  never inherits a pool token.
- A new account folder gets a project's trust answer only when the old
  account had already trusted that project.

## Files

| Path | What |
|---|---|
| `~/.config/cwb-remote/accounts.json` | The config (0600; refused if others can write it) |
| `~/.local/state/cwb-remote/state.json` | Active account per tool, last use, alerts already sent |
| `~/.local/state/cwb-remote/moves.jsonl` | Every move and every active-account change: time, session name, from, to, result, seconds |
| `~/.local/state/cwb-remote/launch/*.sh` | The relaunch scripts (no secrets; removed after a day) |
| `~/.local/state/cwb-remote/keepers/` | Hand-off files (`<pid>.json`), keeper info (`<pid>.info`) and `keeper.log` |
| `~/.local/state/cwb-remote/no-open/` | Do-nothing stand-ins for browser openers, first on PATH for sign-in and pre-arm, so nothing opens on the PC |

`./cwb-accounts moves -n 20` prints the last moves. `./cwb-accounts snapshot`
prints the Usage page data once. `./cwb-accounts switch-all --provider claude
--yes` switches from a terminal.

## New tabs start on the active account

`cwb-remote launch` with no account named uses the active Claude account
(the helper's `state.json` and `accounts.json`). A resume of a transcript
written under another account passes the transcript's path to `--resume`.
The Resume button no longer picks the account that wrote it. The session
list carries each session's `accountId` and `remoteControlUrl`.

## Remote Control and the Claude app

The Claude app lists a Remote Control session only while it is signed in to
the account that session runs on. The app has one account signed in at a
time. CWB Remote's **Remote Control** list shows every session's link and
names its account, so you know which account the Claude app needs. The
link opens in the Claude app or claude.ai.

## Messages (0x60-0x6F, 0x8C-0x8E)

| Id | Direction | Payload |
|---|---|---|
| 0x60 `accountsSubscribe` | phone to PC | `[u8 on]` |
| 0x61 `accountsRequest` | phone to PC | `{id, op, ...}`. The `op` is one of `snapshot`, `refresh`, `setActive{provider,account}`, `switchAll{provider,target?}`, `answerSuggestion{provider,accept}`, `cancelSwitch{provider}`, `forceMove{provider,sessionId}`, `setAutoSwitch{provider,mode?,threshold?,preArm?,idleWaitMinutes?}`, `setOrder{provider,order[]}`, `undoSwitch{provider}`, `prearm{provider,account}`, `rename{provider,account,label}`, `signIn{provider,account}`, `signInCancel{signInId}`, `moves{n?}` or `log{n?}`. |
| 0x62 `accountsSignInInput` | phone to PC | `{signInId, text}` |
| 0x68 `accountsSnapshot` | PC to phone | `{v, claude:{active, autoSwitch, threshold, preArm, best, next, nextBack, accounts[], attention, sessions, usageSource}, codex:{...}, switch:{claude, codex}, suggestions, signIns[]}`, or `{available:false, error}` when the host has no helper |
| 0x69 `accountsReply` | PC to phone | `{id, op, ok, result?, error?}`; for a first op that needs Face ID: `{ok:false, needsConfirm:true, nonce, summary}` |
| 0x6A `accountsSwitch` | PC to phone | `{provider, state (checking, running, done, partial, failed, cancelled), to, toLabel, previous, prearm, undo, counts, sessions[{name, from, state, note, checks{process, transcript, remoteControl}, remoteControlUrl, account}]}` |
| 0x6B `accountsSignIn` | PC to phone | `{signInId, provider, account, label, state, url?, code?, needsInput, expiresAt, error?}` |
| 0x6C `accountsAlert` | PC to phone | `{provider, kind, message, target?, targetLabel?}`. The `kind` is `preArm`, `maxed`, `noTarget`, `switchSuggested`, `switchStarted`, `switchDone` or `loginExpiring` (10 days ahead). |
| 0x8C `accountsRemoteLinks` | PC to phone | `{sessions[{sessionId, name, status, account, accountLabel, remoteControl, url}], accounts[]}`, on change and on subscribe |
| 0x8D `accountsLog` | PC to phone | `{entries[...]}`: the last lines of `moves.jsonl` (answer to `log`) |
| 0x8E `accountsBanner` | PC to phone | `{provider, kind (switched, autoSwitching, autoSwitched, switchedBack, switchFailed), to, toLabel, from?, moved?, canUndo, undoUntil?, message}` |

An account card holds `id`, `label`, `kind` (native, pool or codex),
`signedIn`, `status`, `plan`, `windows[{key, label, pct, resetsAt}]`,
`sessions`, `headroom` and `maxed`. It also holds `eligible`, `reason`,
`chip` (active, free, maxed, inUse, needsSignIn, stale, low or excluded),
`active`, `best`, `backAt`, `loginExpiresAt`, `loginWarn` (ends within 10
days), `hasRoom`, `rank` (place in the dragged order) and `remoteControl`.
A provider also holds `order`, `idleWaitMinutes`, `prearm` (the next
account's last sign-in check), `lastSwitch{from, to, moved, canUndo,
undoUntil}` and `loginWarnings`. The Swift models are in
`shared/Protocol.swift`.

## Tests

```sh
python3 -m unittest discover -s host-win/wsl/tests -v     # throwaway HOME, fake claude/codex/ccpool
```

On Windows, `dotnet run --project Tests -c Release` covers the host's
request checks. With
`CWB_ACCOUNTS_E2E="Ubuntu|<helper path>|<test config path>"` set, it also runs
the helper for real through `wsl.exe`.

## Not done yet

- **No live test across two real accounts.** This needs a second signed-in
  folder. Still unconfirmed: the real downtime with MCP servers.
- Pool-only accounts (no config folder) move through
  `ccpool use <id> -- --resume ...`. They have no Remote Control: a pool
  token cannot do it.
- Sign-in for pool and dashboard accounts (`setup-tokens.py --replace`,
  `add-account`) is not built. Only the native Claude and Codex sign-ins
  are.
- A Codex session waiting on an approval prompt looks idle, because Codex
  does not write that state to disk.
- Not tested: resuming a Codex thread across homes when the history and
  state SQLite files are not shared. Only `sessions/` is linked.
- A WSL restart still reopens every session on Claude 1. The restart script's
  `reopen-list.tsv` needs an account column for that to change.
