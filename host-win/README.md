# WinRemoteHost (Windows host, protocol v2)

C#/.NET 10 host for the MacRemote iOS client. See `../PLAN-windows-ipad-iphone.md`.

Status: **M5 installed** on Trey's PC (tray, logon task, firewall rule);
**secure desktop written** (service + helper, unit- and loopback-tested, not
installed yet); **power tools** (sessions, actions, status; see below)
written and loopback-tested, not installed. Desktop Duplication of the
chosen monitor (primary by default) →
D3D11 video processor (BGRA → NV12 on the GPU) → Media Foundation hardware
H.264 (NVIDIA's NVENC MFT) → AVCC `videoFrame`s, SPS/PPS as `videoConfig`,
exactly as `shared/Protocol.swift` defines them. Transport is protocol v2:
TLS 1.3 (Schannel) with a self-signed ECDSA P-256 certificate pinned by the
client, then a 256-bit key challenge. It listens only on Tailscale addresses
(100.64.0.0/10) and loopback. `WinRemoteTray` runs it in the background with a
tray icon, and `install.ps1` starts the tray at logon.

Input (M2): mouse moves (absolute and trackpad-relative), clicks, wheel and
trackpad scrolling (with momentum after a flick; a pinch is Ctrl+wheel), keys
and typed text arrive as `SendInput` calls tagged with a fixed `dwExtraInfo`
so they are recognizable. Mac keycodes map to Windows virtual keys
(`KeyMap.cs`): Cmd and Control become Ctrl, Option becomes Alt, and modifier
bit 16 / keycode 0xF0 is the Windows key. A modifier sent as its own key-down
(the client's long-press latch) is held until its key-up. When a client
disconnects, every held key and button is released. The mouse pointer is drawn
into the video (DXGI pointer shape blended into the captured frame). UI
Automation watches the focused element; when it accepts typing (an editable
Edit, Document or ComboBox, or a caret in the foreground window) the host
sends `focusState` 1 and the iPhone/iPad raises its keyboard. Input runs as a
normal user process, so it cannot reach elevated windows (admin apps) or the
secure desktop on its own; the optional secure-desktop service below covers
the lock screen, UAC prompts and Ctrl+Alt+Del.

## Build and run (on Windows)

```powershell
dotnet build host-win.slnx -c Release
.\WinRemoteHost\bin\Release\net10.0-windows\WinRemoteHost.exe --write-pairing $env:LOCALAPPDATA\WinRemoteHost\pairing.txt
```

The pairing link (`mrw2://host:7788?k=<key>&pin=<cert pin>`) contains the key.
Keep it private, never commit it, and delete the file once the device is paired.
`--repair` generates a new certificate and key, which revokes every paired
device. The identity is stored with DPAPI in `%LOCALAPPDATA%\WinRemoteHost`.
For tests, `--identity-dir <dir>` (with `--no-secure`) uses a throwaway
identity in `<dir>`, so `--write-pairing` never exports the real key.

Options: `--fps 30`, `--mbps 6`, `--max-width 1920`, `--port 7788`,
`--loopback-only`, `--pair-host <name>` (host name written into the link),
`--write-pairing-qr <file.png>` (the same link as a QR code for the
iPhone/iPad's **Scan pairing QR**; it contains the key too),
`--constant-rate` (diagnostic: encode every interval even on an idle desktop),
`--dry-input` (log the `SendInput` records instead of injecting them),
`--input-log` (log each injected event; typed text is never logged),
`--scroll-factor 2.0` (wheel units per scroll point), `--pointer-scale 1.0`
(trackpad speed), `--no-focus` (no UI Automation), `--focus-selftest <pid>`
(print how each element of that process's window would be classified).

The first time it listens on the Tailscale address, Windows Firewall asks
whether to allow it. Allow **private networks only** (Tailscale is a private
network on this PC), or let `install.ps1` create the tailnet-only rule.

## Install, tray and uninstall (M5)

```powershell
dotnet publish WinRemoteHost -c Release -o publish
dotnet publish WinRemoteTray -c Release -o publish
powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1 -WhatIf   # shows every step, changes nothing
powershell -NoProfile -ExecutionPolicy Bypass -File .\install.ps1           # one UAC prompt
```

`install.ps1` (safe to run again; `-Source`, `-Port`, `-NoStart`; for power
tools and the Accounts page `-PowerToolsConfig <file>`, `-AccountsHelper
<linux path>`, `-AccountsConfig <linux path>`, `-WslDistro <name>`, which the
logon task passes on to the host):

1. stops a running copy (only processes started from the install folder; the
   tray first, so the host stops cleanly);
2. replaces `%LOCALAPPDATA%\WinRemoteHost\app` with the build and `uninstall.ps1`;
3. registers the logon task `WinRemoteHost`: runs `WinRemoteTray.exe` when this
   user signs in, as this user, **not elevated** (RunLevel Limited), restarted
   every minute if it fails to start, no time limit;
4. adds the inbound firewall rule `WinRemoteHost-Tailscale-In`: TCP on the port,
   for `WinRemoteHost.exe` only, remote addresses `100.64.0.0/10` and
   `fd7a:115c:a1e0::/48` only;
5. starts the task.

Only steps 3-5 run elevated (a temporary copy of the script, started with one
UAC prompt; its log goes to `logs\install-elevated.log`). It warns if an old
"Block" answer to Windows' firewall prompt would override the rule.

`uninstall.ps1` (also in the app folder; safe to run again) stops the copy,
removes the task and the rule (UAC only if either exists), and deletes the app
folder and logs (`-KeepLogs` keeps them). The pairing identity stays, so a
reinstall keeps paired devices; `-RemoveIdentity` deletes it.

**Tray** (`WinRemoteTray.exe`, icon: a blue monitor with a red pointer,
`Assets/app.ico`, drawn by `Assets/make-icon.py`). Windows 11 puts a new tray
icon under **^** (hidden icons) next to the clock; drag it onto the taskbar
to keep it in view. The first start shows a one-time notification saying so.
The tray calls `Shell_NotifyIconW` itself and logs each result to `host.log`
(`[tray] Shell_NotifyIcon NIM_ADD ok ...`), re-adds the icon when Explorer
restarts, and retries for a minute if the shell isn't ready at logon. It starts the host hidden with
`--quit-on-stdin-eof`, appends its output to `logs\host.log` (rolled to
`host.1.log` at 5 MB), and restarts it after a crash (1, 2, 4 ... 30 s apart,
reset after a minute up; exit code 64, bad options, is not retried). Menu:
status, **Show pairing QR** (a window that closes itself after 3 minutes; the
link is never logged), **Open log folder**, **Quit** (closes the host's input
so it releases held keys, then exits). One tray per user session. Arguments
given to the tray are passed to the host.

**Monitor picker:** after helloOK and after every switch the host sends
`displayList` (0x0B): the monitors attached to the desktop, primary first, then
left to right. The client shows a monitor menu when there are two or more;
`selectDisplay` (0x21) rebuilds capture on that monitor (keeping size, rate and
bitrate) and input maps onto it. The choice lasts while the host runs.

## Secure desktop: lock screen, UAC, Ctrl+Alt+Del, sign-in screen

Windows keeps the lock screen, UAC prompts and the Ctrl+Alt+Del screen on a
separate desktop (Winlogon) that a normal user process can neither capture
nor type into. `install.ps1` therefore also installs a small service, as
AnyDesk and TeamViewer do (skip it with `-NoSecureDesktop`):

- **WinRemoteSecure** (`WinRemoteSvc.exe`, LocalSystem, Automatic: starts at
  boot, before anyone signs in) keeps one helper running in the active
  console session: `WinRemoteHost.exe --secure-helper`, started as SYSTEM with
  `CreateProcessAsUser` on `winsta0\winlogon` (its own SYSTEM token, duplicated,
  `TokenSessionId` set to `WTSGetActiveConsoleSessionId()`). It restarts the
  helper when it exits (backoff 1, 2, 4 ... 60 s), when the console moves to
  another session, and when someone signs in or out. Both live in
  `%ProgramFiles%\WinRemoteHost\secure`, which only administrators can change.
- **The helper** serves `\\.\pipe\WinRemoteSecure-<session>` to the user's host
  only: owner SYSTEM, read/write for SYSTEM and the session's user, network
  logons denied, remote clients rejected, first instance only (the host also
  checks the owner is SYSTEM, so a squatting pipe can't pose as the helper).
  It opens no network port (except with `-SignInScreen`, below).
- **Who it works for.** For each phone connection the host asks the helper for
  the `authChallenge` nonce and passes the phone's `hello` HMAC back. The
  helper checks it against its own copy of the pairing key and certificate pin
  (`--provision-secure`, run elevated by `install.ps1`, copies it to
  `%ProgramData%\WinRemoteHost\secure`, SYSTEM and Administrators only) and
  only then issues a session token. Without a valid token it streams nothing
  and injects nothing, and even with one only while the input desktop is not
  the user's `Default` desktop. The token is revoked when the phone leaves.
  After a re-pair the copy is stale: the helper refuses every phone (the host
  logs why) until `install.ps1` runs again.
- **Handoff.** The helper reports the input desktop's name every time it
  changes. On `Winlogon` (Win+L, idle lock, UAC, Ctrl+Alt+Del) the user host
  stops its own capture and relays the helper's video and the phone's input
  over the pipe; on `Default` it takes them back and sends a fresh keyframe.
  The phone keeps its one connection. `hostStatus` says 1 (locked) or 3 (secure
  desktop) and 2 when it's over; on the lock screen `focusState` 1 raises the
  phone's keyboard for the PIN. Typed ASCII goes in as real keys there.
- **Ctrl+Alt+Del.** Ctrl and Alt (held, or as modifiers) plus Del from the
  phone, or the new message `secureAttention` (0x26, not in the client yet),
  never reach SendInput: the helper asks the service, which checks the caller
  is the helper it started and calls `SendSAS`. Windows honors that only if the
  policy value `SoftwareSASGeneration` allows services (1 or 3); `install.ps1`
  sets it (and only it), recording the old value for `uninstall.ps1`.
- **`-SignInScreen` (off by default).** After a reboot nobody is signed in, so
  there is no user host. With this switch the helper itself serves the phone
  while nobody is signed in to the console: same port, same certificate and
  key (the phone sees the same PC), Tailscale and loopback only, plus a second
  Tailscale-only firewall rule for the Program Files copy. It closes the port
  as soon as someone signs in, and the user's host takes over.
- **Logs:** `%ProgramData%\WinRemoteHost\logs\secure-service.log` and
  `secure-helper.log` (readable by Users; never typed text or keys).

Known limit: the user's own host holds the pairing key (it authenticates the
phone), so malware already running as this user could read it and drive the
secure desktop through the helper, including clicking Yes on a UAC prompt.
Moving the key into the SYSTEM side only (the host would ask the helper to
check every phone, and the tray would get its pairing QR from the helper)
closes that; not done yet.

Tests without installing anything (`Tests` project, and the helper in test
mode as the signed-in user, which pretends the input desktop is Winlogon):

```powershell
dotnet build host-win.slnx -c Release
.\Tests\bin\Release\net10.0-windows\Tests.exe              # unit tests, exit 0 = all passed
# end to end: helper (test mode) + host + Probe on loopback, input dry-run
.\WinRemoteHost\...\WinRemoteHost.exe --secure-helper --test-user --test-desktop Winlogon --test-desktop-flip 25 --secure-pipe T1 --dry-input
.\WinRemoteHost\...\WinRemoteHost.exe --loopback-only --port 7790 --secure-pipe T1 --secure-test-pipe --dry-input --no-focus --write-pairing pair.txt
.\Probe\...\Probe.exe 127.0.0.1 --port 7790 --pair pair.txt --seconds 38 --script script.txt
```

### Test plan on the real PC (after `install.ps1`, with Trey)

Watch `secure-service.log`, `secure-helper.log` and `host.log` while testing.

1. **Install.** `install.ps1` (one UAC prompt). Expect in `secure-service.log`:
   `SoftwareSASGeneration = 1`, `helper started in session N on
   winsta0\winlogon`; in `secure-helper.log`: `input desktop: Default`, then
   `host connected over the pipe`; in `host.log`: `secure desktop: connected to
   the helper`. Connect from the phone: `helper confirmed the phone`.
2. **Lock, then unlock from the phone.** Win+L on the PC (or let it idle-lock).
   Expect `handing video and input to the secure-desktop helper (... locked)`;
   the phone shows the lock screen. Tap it, type the PIN or password, press
   return: the desktop comes back and `taking video and input back`.
3. **UAC.** Start something that asks for elevation (for example Task Manager
   > Run new task > tick "administrator"). The phone shows the dimmed UAC
   prompt (`secure desktop`); tap **Yes**. Also try **No**.
4. **Ctrl+Alt+Del.** On the phone hold Ctrl and Alt (long-press each) and tap
   Del. Expect `SendSAS (Ctrl+Alt+Del) for helper pid ...` and the Ctrl+Alt+Del
   screen on the phone; tap Cancel.
5. **Reboot to the sign-in screen** (only after `install.ps1 -SignInScreen`).
   Restart the PC; don't sign in at the PC. The service starts at boot; when
   Tailscale is up, `secure-helper.log` says `nobody is signed in: serving the
   sign-in screen`. Connect from the phone, sign in with PIN or password. Expect
   `someone signed in: closing the sign-in screen listener`, the helper
   restarted for the new session, and the phone reconnecting to the user's
   host within a few seconds.
6. **Re-pair warning.** After "Re-pair" (`--repair`) the helper refuses the
   phone (`helper refused this phone`) until `install.ps1` runs again.

## Away-ready (push alerts, wake, health, self-update, before-trip checklist)

See [README-away.md](README-away.md): Claude-needs-you and PC pushes (APNs),
the Mac watchdog with Wake-on-LAN, the Health card, the Power page, the
before-trip checklist, and self-update through the WinRemoteSecure service
(`tools/stage-update.ps1`). Messages 0x70-0x75.

## Power tools (sessions, actions, status)

Plan: `../PLAN-power-tools.md` phases P1-P3. The phone sees the PC's Claude
and Codex sessions, answers a waiting prompt, starts or resumes a session,
and runs fixed, named actions. There is no shell and no free command box.

**Control channel.** A phone that sets bit 0 of hello's `clientCaps`
authenticates as usual, but the host starts no video and displaces nobody.
Two control connections can sit next to one video connection. The control
tab works on cellular with no video data. `helloOK` says `channel:"control"`;
every helloOK lists `features` (`actions`, `status`, `sessions`).

**Messages** (JSON, host-tools range 0x40-0x5F; accounts use 0x60-0x6F):

| Id | Dir | Payload |
|---|---|---|
| 0x40 actionRequest | c→h | `{id, action, params, confirm?, nonce?, proof?}` |
| 0x41 actionInput | c→h | `{id, text}` (reserved for sign-in flows) |
| 0x42 statusSubscribe | c→h | `{on, sections:["status","sessions"]}` |
| 0x50 actionCatalog | h→c | after the first helloOK: actions with params and risk, `quickGrid`, `dirs`, `accounts`, `apps` |
| 0x51 statusSnapshot | h→c | every 2 s while subscribed and changed: `pc`, `gpu`, `disks`, `wsl`, `storageOk`, `tailscale`, `windowsUpdate`, `mac`, `alerts` |
| 0x52 actionUpdate | h→c | `{id, action, state, nonce?, summary?, lines?, result?, error?}`; states `accepted`, `needsConfirm`, `progress`, `done`, `failed` |
| 0x53 sessionList | h→c | when it changes while subscribed: `{wsl, claude:[...], codex:[...]}` |
| 0x54 displayInfo | h→c | after every displayList: `{display, width, height, scale, taskbar:{edge, px, frac} or null}`; the phone sizes its taskbar shelf from it |

A Claude session in the list: `ref` (pass it back as `session`), `account`
(the config label), `name`, `cwd`, `status` (`busy`, `idle`, `shell`,
`waiting`, or `unknown`, never hidden), `waitingFor` (`permission prompt` or
`input needed`), `statusUpdatedAt`, `tmux`, `remoteControl`, `lastLine`
(160 characters), and for a waiting session `pending`: the tool and a short
preview from the transcript, and for tmux sessions `choices` (the numbered
options on its screen) and the `question`. Codex sessions show busy or idle
from the rollout file; Codex approval prompts can't be seen from files.

**Actions.** Sessions: `claude.new` (folder, name, account, first prompt),
`claude.resume` (refused if that session is already running anywhere, is
starting, or is being moved to another account: the helper checks the
accounts helper's session lock before the tab opens and again in the tab,
right before `claude` starts),
`claude.recent`, `claude.focus` (Show on PC; the video follows to that
monitor), `claude.answer`, `claude.send` (one line of text, 4000 characters
at most, with or without Enter; refused while the session waits on a
prompt), `claude.tail` (the last 1-40 transcript lines), `claude.stop` (idle
sessions only), `term.open`.
Screen: `upright.on` (the focused Windows Terminal window, or a session's
window, becomes a tall phone-shaped window), `upright.off` (puts it back).
WSL: `wsl.mode` (game/night), `wsl.restart` (runs the restart task and streams
its log), `proc.top`, `proc.kill`. PC: `text.send`, `clip.pull`, `clip.push`,
`app.open`, `pc.lock`, `pc.signout`, `pc.restart`, `pc.shutdown`. Also
`mac.check`, `audit.tail`.

**Answering a prompt.** The phone's 1 Yes / 2 Always / 3 No become
`choice: yes | always | no`; a question takes `option: n` or `text`. The
phone also sends the `statusUpdatedAt` it saw: if the prompt changed since,
nothing is typed. The prompt's own numbers vary (No was 4 in the spike), so
the host never sends the phone's digit as is: Yes = `1`, No = `Esc`, Always
only when the screen (tmux) shows an "always" option, typed text through
"Type something else". Sessions the phone starts run inside tmux (socket
`cwb`), so their answers go in with `tmux send-keys`: no focus needed, works
while the PC is locked. Other sessions get the Windows Terminal route: the
host finds the one tab with that name (refused if none or two), selects it,
brings the window forward, moves the keyboard into the terminal, checks the
prompt once more, checks the window and tab again, then types. Not while the
PC is locked.

**Risk levels.** Low: one tap. Medium (`claude.stop`): the request needs
`confirm:true` (slide to confirm). High (`wsl.restart`, `proc.kill`,
`pc.signout`, `pc.restart`, `pc.shutdown`): the host answers `needsConfirm`
with a nonce, and the phone sends the same request again with
`proof = HMAC(confirmKey, nonce, id, action, params)`, where `confirmKey =
HKDF(pairing key, "cwb-confirm")` (`ConfirmProof` in `shared/Protocol.swift`
and `Shared/PowerProtocol.cs`). The phone keeps `confirmKey` in its own
Keychain item that opens only with Face ID or the passcode, and reads it with
the Face ID check the user just passed, so there is one prompt and no proof
without it. Text the phone types into a session (`claude.send`, a typed
answer, a first prompt) may not start with `!`: in Claude that runs a shell
command.
A nonce works once, for 90 s, for that id, action and those params. One high
action runs at a time. The host keeps the last 200 request ids: a retry after
a reconnect gets the latest update again and never runs twice.

**Audit log.** `%LOCALAPPDATA%\WinRemoteHost\audit\YYYY-MM.jsonl`, one line
per action (time, connection, action, params, result, duration). Typed text,
prompts and clipboard text are written as their length only. Accounts
requests that change something (`accounts.switchAll`, `accounts.forceMove`,
`accounts.setActive` ...) get a line too, with the helper's answer; a pasted
sign-in code is written as its length only. Each session's move result is in
the helper's `moves.jsonl`.

**Settings.** `%LOCALAPPDATA%\WinRemoteHost\power-tools.json`; start from
`power-tools.example.json`. Account labels ("Claude 1", "Codex 1", ...) are
set there. Without the file the host offers only the PC actions. The host
refuses a file that someone other than you, SYSTEM or Administrators can
change. Host options: `--power-tools <file>`, `--no-power-tools`,
`--dry-actions` (log PC, power, WSL mode/restart, app and kill actions
instead of running them), `--audit-dir <dir>`.

**WSL helper** (`wsl/cwb-remote`, Python 3, standard library only). The host
starts `wsl.exe -d <distro> -e /usr/bin/python3 <helperPath> serve` once and
talks JSON lines over stdin/stdout; if it dies it restarts with backoff,
except while the WSL restart task is running. Fixed verbs only:
`sessions.list`, `sessions.recent`, `session.answer`, `session.check`,
`session.type`, `session.tail`, `session.stop`, `dir.check`, `wsl.mode`, `stats`, `proc.top`, `proc.kill`,
`mac.check`. New tabs run `cwb-remote launch <base64 spec>`, so names,
folders and prompts never pass through wt.exe's own parser. The helper drops
the session records' `peerToken`, never opens `.key` files, and never reads
credentials. Install: copy `wsl/cwb-remote` into WSL (for example
`~/.local/bin/cwb-remote`, mode 755) and put that path in `helperPath`.

Tests:

```powershell
.\Tests\bin\Release\net10.0-windows\Tests.exe           # includes the power-tools tests
.\WinRemoteHost\...\WinRemoteHost.exe --loopback-only --port 7795 --identity-dir test-identity --write-pairing pair.txt --power-tools test.json --audit-dir audit --dry-actions --dry-input --no-focus --no-secure
.\Probe\...\Probe.exe 127.0.0.1 --port 7795 --pair pair.txt --control --actions steps.txt
```

```bash
python3 -I host-win/wsl/test_cwb_remote.py    # in WSL; fake home, private tmux server
```

`Probe --control --actions <file>` runs steps (see `Probe/ControlScript.cs`):
subscribe, wait for a session state, send an action and check the result,
answer `needsConfirm` with the right proof or a wrong one. Accounts steps:
`{"accountsSubscribe":true}`, `{"waitAccounts":{"provider":"claude","count":2}}`,
and `{"accounts":{"id","op",...},"prove":true|"bad"|false,"expect":"ok"|"error"|"needsConfirm","error":"text"}`
(for `forceMove` the proof covers `provider` and `sessionId`). Use a test
`wtWindow` and test session names, and close that window afterwards. For
the accounts steps, point `--accounts-config` at a throwaway config whose
`bins` are the fakes in `wsl/tests/fakes`.

## Accounts page (usage and switch-all)

`--accounts-helper <Linux path of wsl/cwb-accounts>` (with optional
`--accounts-config <path>` and `--wsl-distro <name>`, default Ubuntu) starts
the WSL accounts helper once through `wsl.exe` and restarts it if it exits.
The phone's Accounts page then shows each Claude and Codex account's 5-hour
and weekly use. It can sign in an account and move every session to another
account; each session continues its conversation and gets Remote Control
back. Requests are checked by the host (fixed operations, typed fields)
before the helper sees them. Without the option the page says the PC has no
accounts helper. Details, setup and the message table:
[wsl/README-accounts.md](wsl/README-accounts.md).

## Routines (one-tap sequences)

The phone's Actions tab lists routines: Away mode, Game mode, Morning check,
Restart stuck session, Clean up and Wake screen. The host runs each one's
steps in order and pushes live progress (`routineUpdate`, 0x85) and a summary;
a failed step doesn't stop the rest unless its `onFail` is `stop`. The
routines come from `%LOCALAPPDATA%\WinRemoteHost\routines.json` (next to
`power-tools.json`); without it the host offers the built-in set. Copy
[routines.example.json](routines.example.json) to change them; the host
re-reads the file when it changes, and refuses a file anyone but this user,
SYSTEM or Administrators can change, as it does `power-tools.json`.

Steps are an allow-list (`StepTypes.All` in `WinRemoteHost/Power/Routines.cs`):
`wsl.mode` (runs `~/.local/bin/wsl-mode game|night`), `check.disks`,
`check.sessions`, `check.tailscale`, `check.accounts`, `pc.lock`,
`display.wake`, `report.sessions`, `report.accounts`, `report.disks`,
`file.tail` (last lines of a file under `dirRoots`, phone numbers and emails
hidden, credential files never read), `storage.check`
(`~/.local/bin/cwb-storage-check`), `storage.report` (free space and old
worktree folders; never deletes), `session.restart`. The phone sends only a
routine id and its declared params, never a step or a command. A routine's
risk is at least its riskiest step: medium needs the slide, high needs the
Face ID proof (`action` = `routine.<id>`). `session.restart` waits for the
accounts helper's restart path, so Restart stuck session is listed as
unavailable until then. Every run is in the audit log as `routine.<id>`.

**Restart WSL + reopen** (high risk, Face ID) runs the Windows scheduled
task named by `wslRestartTask` (default `CWB WSL restart`), the same one as
the Restart WSL action, and follows `wslRestartLog` until it says `done:`.
That task calls `cwb-restart-prep` ([wsl/cwb-restart-prep](wsl/cwb-restart-prep))
just before `wsl --shutdown` to write the list of sessions to reopen: every
live Claude session, plus `~/.cwb/reopen-extra.tsv` (name, folder, session id:
sessions that aren't running), minus the session ids in
`~/.cwb/reopen-skip.tsv`. Each session's page in the app has a **Reopen after
restart** switch (action `session.reopen`, helper verb `reopen.set`) that
edits those two files. First prompts per folder and the Windows copy of the
list are set in `~/.config/cwb-remote/reopen.json` (see the script's header).

## Network behavior (M3)

- **Heartbeat:** the host pings every second (`[u64 µs][u32 RTT µs][u32
  bitrate]`); the client answers with `pong`. A client silent for 10 s is
  dropped and its keys and buttons are released. The client reconnects after
  4 s without data (1.5 s right after it changed networks) with backoff
  0.5, 1, 2, 4, 8 s for up to 2 minutes, keeping the last frame on screen.
  A new connection displaces the old session.
- **Adaptive bitrate:** every 500 ms the host compares its send queue and RTT
  with the current bitrate. More than 150 ms queued, or RTT 250 ms above its
  30 s floor: ×0.7 and half the capture rate. More than 1 s queued: queued
  video is dropped, ×0.5, and a new keyframe follows. After 3 clean seconds:
  ×1.1 per second up to the ceiling. Below 1.5 and 0.6 Mbit/s the picture steps
  down to 1280 and 960 wide (back up above 2.0 and 0.9). The socket send buffer
  follows the bitrate (about 150 ms of video) so the kernel can't hide lag.
- **Ceilings** come from the client (`setQuality2`): Wi-Fi 12 Mbit/s, 60 fps,
  1920 wide (iPad 2560); cellular 4 / 30 / 1600; Low Data Mode or Data saver
  1.5 / 24 / 1280. The fixed presets (`setQuality`) turn adaptation off.
- **Clipboard:** text only, on request: `clipboardRequest` (0x23) answers with
  the PC's clipboard text (0x24); the client sends 0x24 to set it. Contents are
  never logged.
- **Pointer:** `cursorPos` (0x0A) reports where the pointer is, so the client's
  trackpad-overlay mode can pan to follow it.

## Probe

```powershell
.\Probe\bin\Release\net10.0-windows\Probe.exe 127.0.0.1 --pair pairing.txt --frames 60 --dump out.h264 --frame key.h264
.\Probe\...\Probe.exe 127.0.0.1 --pair pairing.txt --wrong-key     # expect helloFail and no video bytes
```

`--throttle-kbps 1500 --throttle-after 12 --throttle-for 30` reads slowly for a
while to watch the host adapt (run the host with `--test-all-keyframes` so a
still desktop still makes a full-bitrate stream). `--select-display 2` switches to monitor 2 three seconds after the display
list arrives (prints both lists). `--clipboard-get` prints the
size of the PC's clipboard text. The host's `--test-stall 45,6` pauses one
session for 6 s at 45 s, like a dead network path, to test reconnects.

An idle desktop sends frames only when something changes; use `--seconds 10`
to report what arrives, or run the host with `--constant-rate` to measure
throughput.

### Scripted input tests

`Probe --script input.txt --snap-dir <dir>` sends input once video is flowing
(commands are listed in `Probe/InputScript.cs`) and prints every `focusState`.
`snap <name>` writes `<dir>/<name>.h264`; `ffmpeg -i name.h264 -update 1 name.png`
gives the picture at that moment.

`InputTarget` is a throwaway test window (a text box, a button and a long
list) that logs each key, character, click and wheel event it receives, marks
the ones carrying the host's tag, and writes its controls' screen rectangles
so a script can aim at them. Run input tests against it, not against real
apps: it saves nothing, and it is closed by PID afterwards.

```powershell
$t = Start-Process .\InputTarget\...\InputTarget.exe -ArgumentList '--log','target.log','--rects','rects.txt' -PassThru
.\WinRemoteHost\...\WinRemoteHost.exe --loopback-only --input-log --write-pairing pairing.txt   # in another window
.\Probe\...\Probe.exe 127.0.0.1 --pair pairing.txt --script live.txt --snap-dir snaps
$t.CloseMainWindow()
```

Use `--dry-input` for system shortcuts (Win, Win+D, Win+Tab, Win+Ctrl+arrows,
Alt+Tab): live, they change the real desktop.
