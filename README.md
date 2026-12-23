# MacRemote

Control this Mac from an iPhone over the local network. Two pieces:

- **`host/`** — `MacRemote Host.app`, a macOS menubar app. Captures the screen
  with ScreenCaptureKit, injects input with CGEvent, serves it over the LAN.
- **`client/`** — `MacRemote`, a SwiftUI iOS app. Discovers the host via Bonjour,
  renders the stream, maps touch to mouse/keyboard.
- **`shared/Protocol.swift`** — wire format, compiled into both targets.

## Two ways to run the host

TCC grants are keyed to a **bundle identity**, not to a user. That is why
granting Claude or Ghostty screen access did nothing for `MacRemote Host.app` —
it is its own identity with its own (empty) grants.

### A. Headless, inheriting another app's grants — works today

`host-cli/` builds a bare executable. A non-bundled binary is attributed to the
**responsible process** that launched it, so when it is started from a shell
inside an app that already holds Screen Recording and Accessibility, it inherits
both. Nothing new to approve.

```bash
cd host-cli && swift build -c release
./.build/release/macremotehost ABCD-1234   # pick any pairing code
```

Trade-off: the grant is borrowed. It dies when the launching session ends, it
will not survive a reboot, and a LaunchAgent cannot replace it — launchd holds
no grants of its own, so a relaunch from launchd produces a host that can see
nothing.

### B. The `.app`, granted properly — survives reboots

`host/` builds `MacRemote Host.app`. Enable it in System Settings → Privacy &
Security under **Screen Recording** *and* **Accessibility**. Without the first
there is no picture; without the second `CGEvent.post()` is silently dropped, so
you get a picture and taps do nothing. The app polls every 2s and starts serving
once both are on.

These toggles cannot be scripted — the TCC database is SIP-protected.

## First launch on the phone

Dev-signed builds need the developer certificate trusted once:
Settings → General → VPN & Device Management → trust your developer profile.
Enter the pairing code shown in the host's menu (or the one you passed to
`macremotehost`).

## Verifying

`host-cli` also builds a probe that connects, pulls frames and writes one to
disk — use it to tell "the host is broken" apart from "the phone can't reach it":

```bash
./.build/release/probe 127.0.0.1 ABCD-1234 /tmp/probe.jpg
```

## Architecture

Raw TCP over Network.framework, length-prefixed frames
(`[UInt32 BE length][UInt8 type][payload]`). No HTTP or WebSocket layer — both
ends are native, so a browser handshake would be dead weight.

**Transport security:** TLS-PSK, with the pairing code as the pre-shared key
(`CHACHA20_POLY1305_SHA256`). This authenticates the client *and* encrypts the
stream, so screen contents aren't readable by others on the Wi-Fi. A wrong code
fails as a TLS handshake error.

**Video:** ScreenCaptureKit → VideoToolbox H.264 (AVCC; SPS/PPS sent first as `videoConfig`). Frames are dropped rather
than queued when the client is slow, so latency doesn't accumulate. Idle screens
cost nothing — SCStream's unchanged-frame status is skipped.

## Laptop mode (iPhone Duo)

Fold the Duo into the laptop posture and the UI splits: Mac screen on the top
half, Magic-Trackpad surface on the bottom.

Detection uses SwiftUI's `onHingeChange` (iOS 27.1+), reading
`DeviceHinge.status` — `.partiallyOpen` is the laptop posture. `Status` is a
struct of static values, not an enum, so the code compares rather than switches.

Two things the API does not provide, and how they're handled:

- **No current-posture accessor.** `onHingeChange` reports transitions only, and
  there is no environment value for the present state, so launching while
  already folded reports nothing. A `UIHingeInteraction` is attached in parallel
  to catch an initial update, and the control bar has a manual laptop-mode
  toggle as a backstop.
- **No fold-region geometry.** UIKit exposes the hinge's status and angle but
  not where the fold falls, so the split is 50/50 via `GeometryReader`.

### Button bar

Under the trackpad: `⟨⟨ | Left | Right | ⟩⟩`. The chevrons switch virtual
desktops (Control+Arrow, the same command a three-finger swipe sends). Left and
Right are explicit clicks, so there is a path that doesn't depend on tap
heuristics.

### Automatic keyboard

The host watches the Mac's focused UI element through the Accessibility API —
the same permission input injection already needs — and sends `focusState` to
the phone when it changes. Click into a text field on the Mac and the phone's
keyboard rises on its own; move focus away and it drops.

Detection is in two tiers. Native controls are matched by role
(`AXTextField`, `AXTextArea`, `AXComboBox`). Web inputs and custom editors
report assorted roles, so those fall back to a behavioural test: a focused
element whose `AXValue` is *settable* and *is a string*. The string check
matters — sliders and steppers also have settable values.

It is polled every 0.6s rather than observed, because `AXObserver`
notifications are per-process and would mean attaching to every app the user
switches to, including ones launched mid-session. `AXUIElementSetMessagingTimeout`
is set to 0.25s so a beachballing app can't block the poll thread.

Known gap: apps that draw their own text views without exposing standard
accessibility attributes — some terminals, code editors and Electron apps — may
not be detected. The manual keyboard button covers those; it pins open and
ignores auto-dismiss until you close it.

### Trackpad gestures

| Gesture | Action | Delivered as |
|---|---|---|
| 1-finger drag | Move cursor | Relative `CGEvent` with real deltas |
| Tap | Left click | `mouseDown`/`Up` at cursor |
| Two-finger tap | Right click | `rightMouseDown`/`Up` |
| Tap-tap-hold + drag | Drag lock | Held `mouseDown` |
| Two-finger drag | Scroll | Phased `CGEvent` scroll |
| Pinch | Zoom | **Cmd+scroll** |
| 3/4-finger swipe ←→ | Switch Spaces | **Ctrl+←/→** |
| 3/4-finger swipe ↑ | Mission Control | **Ctrl+↑** |
| 3/4-finger swipe ↓ | App Exposé | **Ctrl+↓** |

**Why the bold entries are approximations:** macOS's native gesture events
(`NSEvent` magnify, rotate, swipe) cannot be synthesized — CoreGraphics exposes
no public `kCGEventGesture`. Those gestures are therefore sent as the documented
keyboard equivalents. The visible outcome matches, but apps that listen for
`NSEvent` gestures specifically (some drawing and CAD tools' rotate) will not
respond. Rotate is not mapped at all for this reason.

Scrolling *is* real trackpad scrolling: `kCGScrollWheelEventScrollPhase` (99)
plus the continuous flag means macOS applies momentum and rubber-banding rather
than treating it as a mouse wheel.

Pointer acceleration is velocity-dependent (`gain = 1.6 + 0.055·√speed`, capped
at 6×), matching how macOS trades precision at low speed for reach at high
speed. A flat multiplier feels either sluggish or uncontrollable.

Haptics use `UIImpactFeedbackGenerator`: `.rigid` on click-down, `.soft` on
release, `.light` on gesture recognition. Generators are prepared at init
because an unprepared one has a first-fire delay that reads as an unresponsive
trackpad.

## Touch mapping (handheld mode)

| Gesture | Action |
|---|---|
| 1-finger drag | Move cursor (holds left button when drag lock is on) |
| Tap / double tap | Left click / double click |
| Long press | Right click |
| 2-finger drag | Mac scroll wheel |
| Pinch | Zoom the phone's view |
| 3-finger drag | Pan while zoomed |
| 3-finger tap | Show/hide the control bar |

Two fingers is bound to scrolling rather than view-panning because scrolling a
web page is much more frequent than panning a zoomed screen.

## Rebuilding

```bash
cd host   && xcodegen generate && open MacRemoteHost.xcodeproj
cd client && xcodegen generate && open MacRemote.xcodeproj
```

Set `DEVELOPMENT_TEAM` and `bundleIdPrefix` in each `project.yml` to your own
before generating. Use the team ID (the cert's `OU` field), not the ID in the
identity's common name.

Reinstall to the phone:

```bash
cd client && xcodebuild -project MacRemote.xcodeproj -scheme MacRemote \
  -destination 'platform=iOS,id=<DEVICE_UDID>' \
  -allowProvisioningUpdates -derivedDataPath ./.dd build
xcrun devicectl device install app --device <DEVICE_UDID> \
  .dd/Build/Products/Debug-iphoneos/MacRemote.app
rm -rf .dd
```

### Simulator build (Xcode 26.0.x, no signing)

Xcode 26.0.x's SDK lacks the iOS 27.1 hinge symbols, so compile them out with
an untracked `client/Local.xcconfig` (copy `Local.xcconfig.example`):

```bash
cd client && xcodebuild -project MacRemote.xcodeproj -scheme MacRemote \
  -destination 'generic/platform=iOS Simulator' -xcconfig Local.xcconfig \
  -derivedDataPath ./.dd CODE_SIGNING_ALLOWED=NO build
rm -rf .dd
```

## TestFlight

`client/testflight.sh` archives the app (Release, automatic signing, Apple
Distribution) and exports an .ipa with `client/ExportOptions-AppStore.plist`;
`--upload` sends it to App Store Connect for internal TestFlight testing only.
The team ID and bundle ID live only in the untracked `client/Local.xcconfig`.
It needs an App Store Connect API key (`ASC_KEY_ID`, `~/.appstoreconnect`) and
the app record, which only the App Store Connect web UI can create. The app
icon in `client/Sources/Assets.xcassets` is a placeholder.

## Windows host

`host-win/` is a Windows host for the same client (protocol v2: pinned TLS 1.3
plus a key challenge, over Tailscale). See `host-win/README.md` and
`PLAN-windows-ipad-iphone.md`. In the app, tap **Scan pairing QR** and scan
the QR the host writes (`--write-pairing-qr`), or open **Windows PC** and paste
the `mrw2://` link. Connected hosts are saved under **Favorites** (secrets in
the Keychain, one item per favorite; the last working 100.x address is tried
if the name doesn't resolve).

With a Windows host the client also: shows Ctrl/Alt/Shift/Win and the extra
keys (long-press a modifier to hold it), maps swipes to Win+Ctrl+arrows,
Win+Tab and Win+D, reconnects by itself after a network change (last frame
stays up with a banner), sets a quality ceiling from the network (Auto or Data
saver in the dial menu), shows fps, Mbit/s, RTT and session MB, and moves
clipboard text both ways (clipboard menu on the key bar).

Layouts (all hosts), chosen per device type and orientation from the layout
menu and remembered: **Direct touch** (iPhone landscape puts the controls in
side rails beside the picture; iPad landscape puts them in a strip below),
**Split with trackpad** (picture at its natural height above a trackpad; the
default in portrait, and what the foldable's hinge selects), and **Trackpad
over picture** (the picture is a relative trackpad; pinch zooms this view and
it pans to follow the cursor). The app's own UI runs at 120 Hz on ProMotion
(`CADisableMinimumFrameDurationOnPhone`); the stream stays at 60 fps or less.

## Known limits

- Dev-signed builds expire in 7 days on a free account, 1 year on a paid one.
  Re-run the install commands above when it stops launching.
- One client at a time; a second connection displaces the first.
- Mac host: main display only. The Windows host has a monitor picker.
- No audio.

## Porting to other platforms (iPad, Windows, …)

What carries over unchanged:

- **The wire protocol** (`shared/Protocol.swift`) is plain TCP with
  `[UInt32 BE length][UInt8 type][payload]` frames. Every integer and float32
  is big-endian. Any language can speak it.
- **The whole iOS client** already targets iPad (`TARGETED_DEVICE_FAMILY: "1,2"`).
  It needs iPad layout polish, not a port. Laptop mode (Duo hinge) just never
  fires there.

What a Windows host needs to replace:

- **Capture + encode:** ScreenCaptureKit + VideoToolbox → e.g. Desktop
  Duplication API + Media Foundation H.264 (or NVENC/QuickSync). Send
  SPS/PPS as `videoConfig` before the first `videoFrame`, AVCC-framed.
- **Input:** `CGEvent` → `SendInput`. The Spaces/Mission Control shortcuts map
  to Win+Ctrl+←/→ and Win+Tab.
- **Focus detection** (auto keyboard): AX API → UI Automation
  (`IUIAutomation::GetFocusedElement`, check for the Value/Text pattern).
- **Transport security:** TLS 1.3 PSK with the pairing code as the key
  (`TLS_CHACHA20_POLY1305_SHA256`). Schannel has no external-PSK support, so use
  OpenSSL or similar on Windows. The PSK is the UTF-8 bytes of the pairing code
  and the PSK identity is `macremote` (see `Server.tlsOptions`).
- **Discovery:** Bonjour `_macremote._tcp` → DNS-SD/mDNS on Windows, or just
  type the IP in the client's manual-connect field.
