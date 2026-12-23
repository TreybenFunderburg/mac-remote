# WinRemoteHost (Windows host, protocol v2)

C#/.NET 10 host for the MacRemote iOS client. See `../PLAN-windows-ipad-iphone.md`.

Status: **M5 written** (M3 plus install scripts, tray and monitor picker; the
scripts have only been dry-run with `-WhatIf`). Desktop Duplication of the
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
normal user process, so it cannot reach elevated windows (UAC prompts, admin
apps) or the secure desktop: that is Windows policy.

## Build and run (on Windows)

```powershell
dotnet build host-win.slnx -c Release
.\WinRemoteHost\bin\Release\net10.0-windows\WinRemoteHost.exe --write-pairing $env:LOCALAPPDATA\WinRemoteHost\pairing.txt
```

The pairing link (`mrw2://host:7788?k=<key>&pin=<cert pin>`) contains the key.
Keep it private, never commit it, and delete the file once the device is paired.
`--repair` generates a new certificate and key, which revokes every paired
device. The identity is stored with DPAPI in `%LOCALAPPDATA%\WinRemoteHost`.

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

`install.ps1` (safe to run again; `-Source`, `-Port`, `-NoStart`):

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
