# WinRemoteHost (Windows host, protocol v2)

C#/.NET 10 host for the MacRemote iOS client. See `../PLAN-windows-ipad-iphone.md`.

Status: **M3** (picture, input, cursor, focus, adaptive bitrate, reconnect,
QR pairing, clipboard). Desktop Duplication of the primary monitor →
D3D11 video processor (BGRA → NV12 on the GPU) → Media Foundation hardware
H.264 (NVIDIA's NVENC MFT) → AVCC `videoFrame`s, SPS/PPS as `videoConfig`,
exactly as `shared/Protocol.swift` defines them. Transport is protocol v2:
TLS 1.3 (Schannel) with a self-signed ECDSA P-256 certificate pinned by the
client, then a 256-bit key challenge. It listens only on Tailscale addresses
(100.64.0.0/10) and loopback. The tray UI and the logon task come in M5.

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
network on this PC), or let `install.ps1` (M5) create the tailnet-only rule.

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
still desktop still makes a full-bitrate stream). `--clipboard-get` prints the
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
