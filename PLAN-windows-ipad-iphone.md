# Plan: Windows host + iPad mini / iPhone client

Draft, 2026-12-22. Design only: nothing here has been built. Goal: control the Windows 11 PC (RTX 4070, 3 monitors, primary 1080p at
239 Hz) from an iPad mini and an iPhone 13 Pro Max, at home and while traveling, over Tailscale. **This repo is public.** Commit no
team ID, pairing key, cert pin, tailnet name or IP. Those live only on the devices, in DPAPI on the PC, and in untracked local
files.

**Build vs. use something that exists.** Windows 11 Pro already has an RDP server, and the free Windows App on iOS uses it. Sunshine
+ Moonlight is free, uses NVENC, and runs as a service that can capture the lock screen and UAC prompts. Neither has CJ's trackpad,
auto-keyboard or touch model, and neither shares one client with the Mac. So we build the fork, and keep **RDP over Tailscale as the
fallback for the lock screen** (section 1.7).

## 0. Decisions at a glance

| Area | Decision | Main reason |
|---|---|---|
| Host stack | C#/.NET 10 (`net10.0-windows`; SDK 10.0.400 is installed), NuGet only | No MSVC/CMake/Rust on the PC |
| Capture | Desktop Duplication via Vortice.DXGI/Direct3D11, one output at a time | Sends frames only on change; no capture border |
| Encode | Media Foundation hardware H.264 MFT (NVIDIA's NVENC-backed MFT) | NVENC speed without marshalling the NVENC C API |
| Transport | **Protocol v2: TLS 1.3 via SslStream with a self-signed cert pinned by QR, plus a 256-bit key challenge**, bound to Tailscale addresses | Built-in Windows TLS, no OpenSSL, no low-entropy PSK |
| Runs as | Per-user tray app started by a logon Scheduled Task, non-elevated by default | A service can't capture the user's desktop |
| Client | Same iOS app; additive changes; v1 (TLS-PSK) kept for CJ's Mac host | Fork stays mergeable upstream |

## 1. Windows host (`host-win/`)

**1.1 Shape.** A WinForms tray app, `WinRemoteHost` (NotifyIcon only, no windows until asked), plus `Probe` (a console test client)
and `Protocol.cs`, a byte-for-byte mirror of `shared/Protocol.swift` with a header comment pointing to it. Manifest: PerMonitorV2
DPI awareness (needed by `DuplicateOutput1` and for pixel-exact input mapping). Packages, all pinned: `Vortice.Direct3D11`,
`Vortice.DXGI`, `Vortice.MediaFoundation`, `Microsoft.Windows.CsWin32` (build-time P/Invoke generator), `Interop.UIAutomationClient`
(a prebuilt COM interop assembly; `dotnet build` can't do `COMReference`), and `QRCoder`. Threads: capture+encode (AboveNormal
priority), network send, network receive, and a UIA thread (MTA).

**1.2 Capture.** Enumerate outputs with `IDXGIFactory1` (adapter, outputs, `DesktopCoordinates`, name), then call
`IDXGIOutput5.DuplicateOutput1` on the chosen one, default primary. `AcquireNextFrame(timeout 100 ms)`. The primary runs at 239 Hz,
so **cap to the target fps** (drop frames that arrive early) and skip frames that have no dirty rects. DD doesn't draw the mouse
pointer: get the shape from `GetFramePointerShape` and the position from `FrameInfo.PointerPosition`. Convert monochrome or
masked-color shapes to BGRA once per shape change, then blend the pointer as the second input stream of the D3D11 video processor.
That same `VideoProcessorBlt` scales BGRA to NV12 on the GPU, so frames never touch the CPU. On `DXGI_ERROR_ACCESS_LOST` (mode
change, display switch, lock, UAC, fullscreen game): tear down, send `hostStatus`, and retry every 500 ms.

**1.3 Encode.** Enumerate with `MFTEnumEx(MFT_CATEGORY_VIDEO_ENCODER, HARDWARE|ASYNC|SORTANDFILTER, H264)` and attach an
`IMFDXGIDeviceManager` so NV12 textures go in zero-copy. Settings: `CODECAPI_AVLowLatencyMode=1`, B-frames 0, CBR or low-delay VBR,
GOP = fps×4 (the same as the Mac host), and `CODECAPI_AVEncVideoForceKeyFrame` when a client joins or the send queue overflows.
Bitrate changes go through `CODECAPI_AVEncCommonMeanBitRate` at runtime. A resolution change rebuilds the encoder. Output is
Annex-B. Split it on start codes. NAL types 7 and 8 become `videoConfig` (`[u16 spsLen][sps][u16 ppsLen][pps]`, sent only when
changed and replayed to each new client, like `Server.swift`). Drop AUD (9). Prefix each remaining NAL with a 4-byte big-endian
length, and send `videoFrame = [isKey][AVCC]`. **Idle flush:** hardware MFTs can hold the last frame back, so if DD has nothing new
for 100 ms, resubmit the last texture until the output catches up. Fallbacks, only if measurements require them: the Microsoft
software MFT at 720p (emergency only), or raw NVENC through P/Invoke if MF adds more than one frame of latency.

**1.4 Input (SendInput).** *Mouse:* absolute moves use `MOUSEEVENTF_ABSOLUTE|VIRTUALDESK`. Map the normalized position into the
selected monitor's rectangle, then to 0..65535 across the virtual desktop. Relative moves (`mouseMoveRel`) are applied as absolute =
`GetCursorPos` + delta, clamped to the streamed monitor. This avoids stacking Windows "Enhance pointer precision" on top of the
client's acceleration. Scroll: accumulate points into `WHEEL`/`HWHEEL` units with a tunable factor; sub-120 deltas are allowed, and
the sign is the same as on macOS. `scrollPhased` phase 4 starts a host-side momentum decay of about 400 ms, because Windows has no
injectable touchpad phase. *Keys:* `text` becomes `KEYEVENTF_UNICODE` per UTF-16 unit (surrogate pairs included); `\n` becomes
Return. `key` maps the Mac keycode to a VK and sets `wScan` from `MapVirtualKey`, plus `EXTENDEDKEY` for arrows, Home, End, PgUp,
PgDn, Ins, Del, RCtrl, RAlt and Win. Modifier bits: 1 (⌘) → Ctrl, so ⌘C still copies; 8 (⌃) → Ctrl; 4 (⌥) → Alt; 2 → Shift; **new
bit 16 → Win**. A Mac modifier keycode (55/56/58/59) sent as its own key is held until its key-up, which is what makes Alt+Tab with
a held Alt work. **On disconnect, release every held button and key.** Ctrl+Alt+Del can't be sent this way (SAS needs a service);
use Ctrl+Shift+Esc instead.

| Mac keycode → VK | Mac keycode → VK | Mac keycode → VK |
|---|---|---|
| 36 Return → 0x0D | 48 Tab → 0x09 | 53 Esc → 0x1B |
| 51 Delete → 0x08 (Back) | 117 Fwd-delete → 0x2E | 49 Space → 0x20 |
| 123/124/125/126 ←→↓↑ → 0x25/0x27/0x28/0x26 | 115 Home → 0x24, 119 End → 0x23 | 116 PgUp → 0x21, 121 PgDn → 0x22 |
| F1-F12: 122,120,99,118,96,97,98,100,101,109,103,111 → 0x70-0x7B | 55 ⌘, 59 ⌃ → 0xA2 LCtrl; 58 ⌥ → 0xA4; 56 → 0xA0 | **0xF0 (new, v2 only) → 0x5B LWin** |
| Letters: kVK_ANSI_* (A=0,S=1,D=2,…) → 0x41-0x5A | Digits: kVK_ANSI_0-9 → 0x30-0x39 | ; = , - . / ` [ \ ] ' → 0xBA,BB,BC,BD,BE,BF,C0,DB,DC,DD,DE |

*Gestures:* the client picks per-OS keys from `hostInfo.os` (section 2), so the host never rewrites Ctrl+Arrow, which a user may
genuinely want for word jumps.

**1.5 Focus detection.** `IUIAutomation.AddFocusChangedEventHandler` is system-wide on Windows, so we use events instead of the
Mac's 0.6 s poll. Use a CacheRequest for ControlType, IsKeyboardFocusable, ValuePattern.IsReadOnly and the
TextPattern/TextEditPattern availability, and set `IUIAutomation2.ConnectionTimeout`/`TransactionTimeout` to 250 ms so a hung app
can't block us. Text input = Edit (50004), or Document (50030) or a ComboBox with a writable value or text pattern. Second check:
`GetGUIThreadInfo(foreground).hwndCaret != 0` catches legacy Win32 edits. The event is debounced 150 ms, and `focusState` is sent
only when it changes. Known gaps, same as the Mac: custom-drawn editors and some terminals. The manual keyboard button covers them.

**1.6 Transport and security.**

| Option | Verdict |
|---|---|
| A. Keep TLS-PSK through OpenSSL (prebuilt DLLs + P/Invoke on SSL_*/BIO) | **No.** We'd have to ship and patch native DLLs; interop with Apple's PSK stack is unproven; and TLS 1.3 PSK binders let anyone holding a captured handshake brute-force an 8-character code offline (32^8 ≈ 2^40, minutes on a GPU). That last point affects CJ's v1 on shared Wi-Fi too; worth telling him. |
| B. Plain TCP bound to Tailscale + HMAC challenge on the pairing code | Workable: WireGuard encrypts, and cryptokey routing stops anyone spoofing a tailnet source IP. But there's no encryption at all if it's ever bound to a LAN, and a fake host can harvest a response to brute-force. |
| **C. TLS 1.3 SslStream (Schannel), self-signed ECDSA P-256 cert pinned in the client, plus a 256-bit key challenge, bound to Tailscale** | **Recommended.** The crypto is built into both OSes. The pin rules out a fake host, so the key can't be harvested. A 256-bit key can't be brute-forced. And it's still safe if someone later enables LAN binding. |

Details for C. On first run the host generates the cert (`CertificateRequest.CreateSelfSigned`, then re-imported from PFX so
Schannel can use the key) and a 32-byte key, both stored with DPAPI under `%LOCALAPPDATA%\WinRemoteHost`. The tray's "Pair a device"
window shows a QR code: `mrw2://<magicdns-name>:7788?k=<base32 key>&pin=<sha256 of SPKI>`. The client checks the pin with
`sec_protocol_options_set_verify_block` and requires TLS 1.3. After TLS: host → `authChallenge(nonce32)`, then client →
`hello[v=2][HMAC-SHA256(key, "mrw2"‖nonce‖pin)]`. The host compares in constant time, then sends `helloOK` + `videoConfig` + an IDR
frame. Before authentication the host accepts only `hello` (frames of 1 KB or less) and closes after 5 s. Failed attempts back off
per source IP. **A new client displaces the old one only after it authenticates**, so an unauthenticated connection can't kick Trey
off. The listener binds only to the 100.64.0.0/10 and fd7a:115c:a1e0::/48 addresses plus 127.0.0.1. It re-binds on
`NetworkAddressChanged`, and retries every 5 s while Tailscale starts. A "Allow LAN" tray toggle stays off by default. Logs record
events, never typed text. Revoking a device = "Re-pair" (new key).

**1.7 Logon, lock screen, UAC.** A Scheduled Task, created once by `install.ps1` (one UAC prompt): trigger *At log on* for Trey,
*Run only when user is logged on*, `RunLevel Limited`, plus a 5-minute repetition with `MultipleInstances=IgnoreNew`, which acts as
a crash watchdog. A service can't do this: services run in session 0 and can't duplicate the interactive desktop or inject into it.
*Limits:* when the PC locks (Win+L or idle), or a UAC prompt opens on the secure desktop, the input desktop becomes Winlogon, and DD
and SendInput both stop. The host watches `WTSRegisterSessionNotification` and sends `hostStatus=locked`, and the client shows "PC
is locked" instead of a frozen picture. Running elevated doesn't fix UAC either: consent.exe sits above UIPI. A non-elevated host
can't drive elevated windows (Task Manager, admin shells). An optional second task, "Run with highest privileges", fixes that, at
the cost of a network-facing elevated process. **Off by default.** Lock-screen fallback: enable RDP limited to tailnet addresses and
unlock with the Windows App. To give the session back to the console afterward, run an admin shortcut doing `tscon <session>
/dest:console`, then reconnect with this app. Real lock-screen and UAC capture needs a SYSTEM service that launches a helper on
Winlogon, the way Sunshine works. *Update 12-22: built as the WinRemoteSecure service, see
host-win/README.md "Secure desktop".*

**1.8 Budget (targets, measured in M1/M3).** With no client: listening socket only, about 0% CPU, under 60 MB working set; the D3D
device and encoder are released 30 s after the last client leaves (that grace period also makes reconnects instant). Streaming
1080p30: under 5% CPU (all pixel work is on the GPU), under 150 MB private bytes, NVENC ASIC + about 2% 3D engine, 1-12 Mbit/s
upload. Settings: workstation non-concurrent GC, `GCHeapHardLimit` 256 MB, `ArrayPool` for frame buffers, no per-frame allocations.
`Socket.SendBufferSize` 256 KB, so congestion shows up in our queue instead of piling up in the kernel.

**1.9 Build, install, update.** Build on Windows, not under `\\wsl$`. Keep a separate clone at `C:\src\mac-remote` and run `dotnet
publish host-win -c Release -r win-x64 --self-contained false` (framework-dependent: about 5 MB; the Desktop runtime is installed).
`install.ps1` copies the build to `%LOCALAPPDATA%\Programs\WinRemoteHost\<version>\`, points `current` at it, creates the firewall
rule (1.6 addresses only, TCP 7788) and the task, and starts it. `update.ps1` does `git pull`, publishes, stops the task, swaps
`current`, starts it again, and keeps the previous version for rollback. No self-update over the network. Run
`~/.local/bin/cwb-storage-check` first (a machine-wide disk rule). A local build has no Mark-of-the-Web, so SmartScreen won't
prompt.

## 2. Client changes (`client/`)

- **Connect screen:** Favorites (name, host, port, kind `mac-v1`/`win-v2`, optional last 100.x IP as a fallback when MagicDNS
  fails), saved in UserDefaults on the device. Keys and pins go in the Keychain, one item per favorite (this generalizes the
  single-token `Keychain`). Add a favorite with **Scan pairing QR** (VisionKit `DataScannerViewController`; needs
  `NSCameraUsageDescription`) or **Manual**: host name/IP field using `.URL` keyboard (not `.decimalPad`) + code, for Mac v1 hosts.
  The Bonjour section stays for Macs on the LAN.
- **RemoteClient:** one `ConnectionProfile` per kind builds the NWParameters (v1 PSK unchanged; v2 pinned TLS + auth). Status
  becomes `.connected` on `helloOK` (both kinds; the Mac host sends it after capture starts). Add `isIdleTimerDisabled = true` while
  connected.
- **Reconnect:** add a `.reconnecting(attempt)` state that keeps RemoteView up with the last frame frozen and a small banner.
  Triggers: `.failed`/`.waiting`, receive error, viability false for 2 s, no bytes for 4 s when the host pings (v2 pings every 1 s;
  v1 doesn't), `NWPathMonitor` path change, and return to the foreground. Backoff 0.5, 1, 2, 4, then 8 s up to 2 minutes, then
  ConnectView. The inner TCP rides the unchanged 100.x addresses, so Wi-Fi→cellular is a 1-5 s Tailscale re-handshake plus our
  reconnect. The host replays `videoConfig` and an IDR frame (it already does).
- **Adaptive bitrate:** the host adapts and the client sets the ceiling. Every 500 ms the host checks queued bytes and ping RTT. If
  the queue holds more than 150 ms of data: bitrate ×0.7, and skip capture frames, which is safe; never drop an encoded delta frame,
  because the next one would decode corrupt. If the queue holds more than 1 s, flush it and force an IDR. After 3 clean seconds:
  ×1.1. Below 1.5 and 0.6 Mbit/s, step down to 1280 and 960 wide, with hysteresis. Client ceilings from `NWPathMonitor`: Wi-Fi 12
  Mbit/s / 60 fps / 1920 (iPad: 2560); cellular (`isExpensive`) 4 / 30 / 1600; Low Data Mode (`isConstrained`) 1.5 / 24 / 1280. The
  quality menu gains **Auto** (default) and **Data saver**. The bar shows Mbit/s, RTT and session MB.
- **Per-OS input:** when `hostInfo.os == "windows"`, the modifier bars show Ctrl/Alt/Shift/Win, and extra keys add Del, Home/End,
  PgUp/PgDn and an F-key sheet. Long-press a modifier to latch it (sends a real key-down, used for Alt+Tab). Swipe ←/→ sends
  Win+Ctrl+→/← (virtual desktops); ↑ sends Win+Tab; ↓ sends Win+D. The laptop bar's chevrons use the same keys. Pinch on the
  trackpad sends ⌘+scroll, which the host turns into Ctrl+wheel (zoom). A **Paste** button sends `UIPasteboard` text through the
  existing `text` message, so no protocol change is needed. Auto-keyboard (`focusState`) is wired into the handheld layout too;
  today only laptop mode uses it.
- **Layouts** (points: iPhone 13 Pro Max 926×428 @3x; iPad mini 1133×744 @2x, 60 Hz):

| Device / orientation | Default mode | Layout |
|---|---|---|
| iPhone landscape | Direct touch + zoom | A 16:9 picture is 761 pt wide, leaving about 82 pt letterbox on each side. Put the controls in **side rails** there (this also hides the notch), not over the picture. |
| iPhone portrait | **Split** | Picture on top (428×241), trackpad + click bar + key row below (about 650 pt). |
| iPad landscape | Direct touch | Picture 1133×637; about 100 pt control strip below it. A 1080p Windows UI at 0.59× is tappable. |
| iPad portrait | Split | Picture 744×418; large trackpad; the software keyboard fits under it. |

  Add a third mode, **Trackpad overlay**: the whole picture is a relative trackpad, and the zoomed view auto-pans to follow the
  cursor. On the phone, 24 px Windows targets come out around 10 pt, so this is the precise mode there. The mode is chosen per
  device and orientation, and remembered. Set `CADisableMinimumFrameDurationOnPhone` so the app's own UI and haptics run at 120 Hz
  on ProMotion; the stream stays at 60 fps or less. Rotating mid-session must keep the connection and the decoder layer (the layer
  is already shared between views).
- **Laptop mode (CJ's foldable)** becomes **Split mode**. It's driven by portrait orientation or the manual toggle instead of the
  hinge, and the picture height = width ÷ aspect ratio instead of a 50/50 fold. Keep the hinge code as one more input for CJ.
  **Compile risk:** `DeviceHinge`, `onHingeChange` and `UIHingeInteraction` are iOS 27.1 symbols that Xcode 26.0.1's SDK lacks;
  `#available` can't hide a missing symbol. Wrap them in `#if !NO_HINGE_API` and set that flag only in Trey's local xcconfig, so
  CJ's build doesn't change.
- **Signing without secrets:** `project.yml`/pbxproj carry CJ's team `FYNU3A59XZ` and the `com.cjmiller` prefix. Don't commit Trey's
  values. Add an optional untracked `client/Local.xcconfig` (gitignored: `DEVELOPMENT_TEAM`, `PRODUCT_BUNDLE_IDENTIFIER`,
  `SWIFT_ACTIVE_COMPILATION_CONDITIONS = NO_HINGE_API`), or pass the values on the `xcodebuild` command line. A team ID isn't secret
  (it's in every signed app), but it stays out of the public repo anyway. New Swift files need xcodegen (`brew install xcodegen`,
  small) or hand edits to the pbxproj. Pick one in M0. Build with `-derivedDataPath ./.dd` and `rm -rf .dd` afterwards, as the
  README does, when the Mac is idle (17 GiB free).

## 3. Protocol v2 (additive; CJ's Mac host and v1 clients unaffected)

Old peers already drop unknown types (`Framing.drain`), ignore unknown JSON keys and unknown modifier bits, and the Mac host ignores
`hello`. New fields are optional in `HostInfo`.

| Item | Dir | Payload / meaning |
|---|---|---|
| `0x07 authChallenge` | h→c | `[u8 version=2][32B nonce]` |
| `0x01 hello` (existing, unused) | c→h | `[u8 version=2][32B HMAC][u32 clientCaps]` |
| `0x08 hostStatus` | h→c | `[u8]` 1 locked, 2 unlocked, 3 secure desktop, 4 capture lost, 5 displays changed |
| `0x09 ping` / `0x25 pong` | h→c / c→h | `[u64 host µs]`, echoed. Measures RTT plus queueing; also the heartbeat |
| `0x21 selectDisplay` | c→h | `[u8 index]`; host answers with a new `helloOK`, `videoConfig` and IDR |
| `0x22 setQuality2` | c→h | `[u32 maxBps][u8 maxFps][u16 maxWidth][u8 flags: bit0 auto]` (v1 `setQuality` stays) |
| `HostInfo` JSON | h→c | adds `os`, `protocolVersion`, `displays[{index,name,width,height,primary}]`, `displayIndex` |
| Modifier bit 16 / keycode 0xF0 | c→h | Win modifier / Win key, sent only to `os=="windows"` |
| Later, if needed | | `keyHID` for hardware keyboards; client-drawn cursor (`cursorPos`/`cursorShape`); QUIC transport if TCP head-of-line blocking hurts on cellular (the framing carries over unchanged) |

Re-sending `helloOK` updates `contentSize` in the existing client, so a display switch needs no new client code path.

## 4. Milestones (smallest first; effort = focused days, rough)

**M0, baseline (0.5 d).** Signing via local xcconfig, `NO_HINGE_API` gate, choose xcodegen or hand edits. Build the unchanged client
and install it on both devices. *Test:* the app launches on both. Optional: run CJ's `host-cli` on the Mac and connect over
Tailscale by IP, which proves the client and tailnet path separately from the Windows host.

**M1, picture over Tailscale on home Wi-Fi (4-5 d).** Host: DD on the primary display, VideoProcessor to NV12 at 1920, MF encoder,
Annex-B→AVCC, v2 TLS + auth, Tailscale binding, console/tray stub, pairing QR. Client: v2 profile, QR scan, favorites (minimal).
*Test 1:* on Windows, `Probe.exe 127.0.0.1 --pair <file> --dump out.h264` prints helloOK, SPS/PPS sizes and "60 frames, N fps, M
Mbit/s", and out.h264 plays (ffplay/VLC). *Test 2:* iPhone on home Wi-Fi, Tailscale on, connect to `<pc-magicdns>`: desktop visible
in under 2 s; a dragged window follows with about 150 ms or less latency (photo of a stopwatch on both screens). *Negative:* wrong
key gives helloFail with no video bytes; the PC's LAN IP refuses connections; Task Manager shows the host under 150 MB with the GPU
"Video Encode" graph active.

**M2, input (2-3 d).** SendInput mouse/scroll/keys/text, the key table, held modifiers, pointer composite, release-all on
disconnect, UIA focus, Windows key bar and gestures, display picker. *Test:* a checklist: Notepad types `héllo 👍`;
Backspace/Enter/arrows; Ctrl+C/V; Alt+Tab with a latched Alt; Win opens Start; long-press right-click; Edge scroll both ways with
momentum; drag a window with drag lock; display 2 at different DPI scaling, taps land correctly; click the Edge address bar and the
keyboard rises, click the desktop and it drops; kill the app mid-drag, then the physical mouse and Ctrl behave normally.

**M3, cellular + reconnect (2-3 d).** Path monitor, reconnect state machine, ping/heartbeat, adaptive bitrate, ceilings, the 30 s
capture grace period, data counter. *Test:* Wi-Fi off on the iPhone (cellular over Tailscale): it streams. Toggle Wi-Fi mid-session:
back in under 5 s, no stuck keys. Network Link Conditioner (Developer settings) on "3G" and "Very Bad Network": bitrate drops,
latency stays under about 500 ms with no growing lag, and it recovers when the profile is removed. Background the app 30 s, then
foreground: it reconnects. Restart Tailscale on the PC: the client recovers. A 10-minute read-and-type session uses under 150 MB.
Check `tailscale ping` to see direct vs. DERP and note the rates for each.

**M4, layouts (2-4 d).** The section 2 table, side rails, Split/Direct/Trackpad-overlay modes, cursor follow, Paste, the
per-orientation memory. *Test:* screenshots of 2 devices × 2 orientations × 3 modes; rotate mid-stream with no reconnect; tap a
local HTML grid of 24 px targets: 10/10 on iPad at 1×, 10/10 on iPhone in trackpad-overlay mode.

**M5, install at logon (1-2 d).** Tray UI (status, Pair, displays, Allow LAN, Restart, logs), `install.ps1`/`update.ps1`, task with
watchdog repetition, `hostStatus` lock handling. *Test:* sign out and back in, connectable within 30 s; end the process in Task
Manager, back within 5 minutes; reboot and log in, it works; Win+L, the client shows "PC is locked", unlock at the PC and the stream
resumes; run `update.ps1`, the new `protocolVersion`/build shows in Probe.

**Total ≈ 12-18 focused days.** Riskiest unknowns, highest first: 1. The client may not compile on Xcode 26.0.1 (iOS 27.1 hinge
APIs). Hit it in M0. 2. The NVIDIA MF encoder driven from C#: the async event loop, D3D11 input, frames held back (idle flush),
runtime bitrate changes, and whether its SPS decodes on AVSampleBufferDisplayLayer. 3. TCP head-of-line blocking on cellular and
DERP-relayed paths: adaptive bitrate may not be enough, which would mean QUIC later (.NET `System.Net.Quic` is in Windows 11; it has
no datagrams). 4. How NWConnection behaves over Tailscale's utun during network switches. 5. Lock screen / UAC is a hard wall
without a SYSTEM service; RDP is the fallback. 6. A busy PC (heavy WSL load) starving the capture thread; mixed-DPI coordinate
mapping. 7. Schannel TLS 1.3 + iOS pinned verify block interop (low risk; test in M1).

## 5. What Trey does by hand

**PC (one time):** approve the one UAC prompt from `install.ps1` (firewall rule + logon task). If Windows shows its own firewall
prompt, click **Cancel**; the script's tailnet-only rule is the one we want. Tailscale admin: **disable key expiry for the PC**
(otherwise it drops off the tailnet mid-trip); on the PC, turn on *Run unattended* and start at boot. If anyone else is on the
tailnet, add an ACL limiting tcp:7788 on the PC to Trey's devices. Power: sleep **Never**; turning the display off is fine. Decide
on auto-lock: leaving the PC unlocked while away means anyone at the desk can use it, and that risk is Trey's to accept. Optional:
enable Remote Desktop (tailnet-only rule) as the lock-screen fallback. **Before each trip:** pause Windows Update (an update reboot
leaves the PC at the sign-in screen with no host running) and test from cellular once.

**Mac/iOS (one time per device):** in Xcode, sign in with an Apple ID that has a role on the Carwash Blitz team. Put the team ID and
a unique bundle ID in `client/Local.xcconfig`, never in Git. Note that the App ID and device registrations will appear in the
company team. Connect each device by cable once, tap *Trust This Computer*, and turn on **Developer Mode** (Settings → Privacy &
Security → Developer Mode, restart, confirm). If the first launch says "Untrusted Developer": Settings → General → VPN & Device
Management → trust the profile. Allow Camera (for the QR). Local Network only matters for Mac hosts. Pair each device by scanning
the tray QR at home. In the Tailscale app, enable VPN On Demand. **Yearly:** set a reminder to reinstall before the development
profile expires. Updates to the iOS app need the Mac, so do them at home; TestFlight internal testing in the company's App Store
Connect is the alternative if that becomes a pain.
