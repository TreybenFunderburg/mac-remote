import SwiftUI
import UIKit

/// Tracks the iPhone Duo's hinge.
///
/// `onHingeChange` only reports *transitions*, and there is no environment
/// value carrying the current posture, so a launch while already folded
/// reports nothing. A UIHingeInteraction is attached alongside to catch an
/// initial update, and a manual override backstops both.
@MainActor
final class HingeMonitor: ObservableObject {

    enum Posture: Equatable {
        case unknown
        case closed
        case laptop        // partially open — the "flex"/laptop posture
        case flat          // fully open

        var isLaptop: Bool { self == .laptop }
    }

    @Published var posture: Posture = .unknown
    @Published var angle: Double = 0
    /// nil = follow the hinge; true/false = user override.
    @Published var manualOverride: Bool?

    var useLaptopLayout: Bool {
        manualOverride ?? posture.isLaptop
    }

    /// True only when the hardware actually reported something, so the UI can
    /// distinguish "not folded" from "this device has no hinge".
    @Published var hingeAvailable = false

    // DeviceHinge, UIHingeInteraction and onHingeChange are iOS 27.1 SDK
    // symbols. `#available` can't hide a symbol the SDK doesn't declare, so a
    // build against an older SDK (Xcode 26.0.x) sets NO_HINGE_API in a local,
    // untracked xcconfig or on the xcodebuild command line. Without the flag
    // nothing changes; with it, laptop mode is reachable only by the manual
    // toggle.
    #if !NO_HINGE_API
    @available(iOS 27.1, *)
    func update(from hinge: DeviceHinge?) {
        guard let hinge else {
            posture = .unknown
            return
        }
        hingeAvailable = true
        angle = hinge.angle.degrees

        // DeviceHinge.Status is a struct of static values, not an enum, so this
        // compares rather than switches — there is no exhaustive case list.
        if hinge.status == .closed {
            posture = .closed
        } else if hinge.status == .partiallyOpen {
            posture = .laptop
        } else if hinge.status == .fullyOpen {
            posture = .flat
        } else {
            posture = .unknown
        }
    }
    #endif
}

/// Catches an initial hinge reading that `onHingeChange` would miss.
struct HingeProbe: UIViewRepresentable {
    let monitor: HingeMonitor

    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero)
        view.isUserInteractionEnabled = false
        #if !NO_HINGE_API
        guard #available(iOS 27.1, *) else { return view }

        let interaction = UIHingeInteraction { _, update in
            MainActor.assumeIsolated {
                guard let hinge = update.hinge else { return }
                monitor.hingeAvailable = true
                monitor.angle = hinge.angle
                if hinge.status == .closed {
                    monitor.posture = .closed
                } else if hinge.status == .partiallyOpen {
                    monitor.posture = .laptop
                } else if hinge.status == .fullyOpen {
                    monitor.posture = .flat
                }
            }
        }
        view.addInteraction(interaction)
        #endif
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {}
}

/// Applies `onHingeChange` where available. Wrapped in a modifier because the
/// API is iOS 27.1+ and the app's deployment target is lower.
struct HingeObserver: ViewModifier {
    @ObservedObject var monitor: HingeMonitor

    func body(content: Content) -> some View {
        #if NO_HINGE_API
        content
        #else
        if #available(iOS 27.1, *) {
            content.onHingeChange { _, newContext in
                monitor.update(from: newContext.hinge)
            }
        } else {
            content
        }
        #endif
    }
}

// MARK: - Laptop layout

/// Split layout: the picture on top, the trackpad and click buttons below.
/// Driven by portrait orientation (plan 2, layouts), the layout menu, or the
/// foldable's hinge. On a fold the split is 50/50, because the fold bisects
/// the panel and UIKit exposes no fold-region geometry; otherwise the picture
/// takes its natural height (width ÷ aspect ratio), at most 60% of the screen.
struct LaptopModeView: View {
    @EnvironmentObject var client: RemoteClient
    @ObservedObject var monitor: HingeMonitor
    @ObservedObject var modes: ModeStore
    let landscape: Bool

    @State private var keyboardUp = false
    /// Set when the user toggles the keyboard by hand, so auto-focus doesn't
    /// immediately override a deliberate choice. Cleared on the next change.
    @State private var keyboardPinnedByUser = false
    @State private var modifiers: UInt16 = 0
    @State private var showHints = true

    var body: some View {
        GeometryReader { geo in
            VStack(spacing: 0) {
                screenHalf
                    .frame(height: pictureHeight(geo.size))

                Divider().background(Color.black)

                // Everything below is laid out in sequence rather than stacked
                // over the trackpad. An overlaying VStack-with-Spacer was
                // covering the touch surface and swallowing taps.
                ZStack {
                    TrackpadSurface(client: client)
                    if showHints {
                        hintOverlay
                            .allowsHitTesting(false)
                            .transition(.opacity)
                    }
                }
                .frame(maxHeight: .infinity)

                clickBar
                bottomBar
            }
        }
        .background(Color.black)
        .ignoresSafeArea(.keyboard)
        // The Mac tells us when its focused element accepts typing, so clicking
        // into a text field raises the keyboard without a manual toggle.
        // A manual toggle still wins until focus next changes.
        .onChange(of: client.textInputFocused) { _, focused in
            guard !keyboardPinnedByUser else { return }
            withAnimation(.easeOut(duration: 0.2)) { keyboardUp = focused }
        }
        .statusBarHidden()
        .onAppear {
            // Hints are for the first few seconds only; a permanent legend on
            // a trackpad is clutter.
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
                withAnimation(.easeOut(duration: 0.6)) { showHints = false }
            }
        }
        .overlay(alignment: .bottom) {
            if keyboardUp {
                KeyboardCapture(
                    onText: { client.sendText($0) },
                    onBackspace: { client.sendKey(keyCode: MacKey.delete.rawValue,
                                                  modifiers: 0) },
                    onReturn: { client.sendKey(keyCode: MacKey.returnKey.rawValue,
                                               modifiers: 0) },
                    onSpecialKey: { code, mods in
                        client.sendKey(keyCode: code, modifiers: mods)
                    },
                    onDismiss: {
                        keyboardUp = false
                        keyboardPinnedByUser = false
                    },
                    isWindows: client.isWindowsHost)
                    .frame(height: 0)
            }
        }
    }

    private func pictureHeight(_ size: CGSize) -> CGFloat {
        if monitor.posture.isLaptop { return size.height / 2 }
        guard let info = client.hostInfo, info.displayWidth > 0 else { return size.height / 2 }
        let natural = size.width * CGFloat(info.displayHeight) / CGFloat(info.displayWidth)
        return min(natural, size.height * 0.6)
    }

    private var screenHalf: some View {
        ZStack {
            Color.black
            ScreenMirror(client: client)
            if client.framesPerSecond == 0 {
                ProgressView().tint(.white)
            }
        }
    }

    private var hintOverlay: some View {
        VStack(spacing: 6) {
            Text("Trackpad").font(.caption.bold()).foregroundStyle(.white.opacity(0.8))
            Text("tap · click    two-finger tap · right-click")
                .font(.caption2).foregroundStyle(.white.opacity(0.55))
            Text("two-finger drag · scroll    pinch · zoom")
                .font(.caption2).foregroundStyle(.white.opacity(0.55))
            Text("three/four-finger swipe · Spaces & Mission Control")
                .font(.caption2).foregroundStyle(.white.opacity(0.55))
        }
    }

    /// Explicit click buttons. Tap-to-click on the pad works too, but physical
    /// buttons are unambiguous and give a guaranteed path if tap detection
    /// misreads a touch.
    private var clickBar: some View {
        HStack(spacing: 2) {
            spaceButton(systemImage: "chevron.left.2", next: false)
            clickButton("Left", .left)
            clickButton("Right", .right)
            spaceButton(systemImage: "chevron.right.2", next: true)
        }
        .frame(height: 46)
    }

    /// Switches virtual desktops: Control+Arrow between Spaces on a Mac,
    /// Win+Ctrl+Arrow on Windows — the same thing a three-finger swipe does.
    private func spaceButton(systemImage: String, next: Bool) -> some View {
        Button {
            client.sendDesktopSwitch(next: next)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        } label: {
            Image(systemName: systemImage)
                .font(.callout)
                .foregroundStyle(.white.opacity(0.8))
                .frame(maxHeight: .infinity)
                .frame(width: 58)
                .background(Color(white: 0.13))
        }
        .buttonStyle(.plain)
    }

    private func clickButton(_ label: String, _ button: MouseButton) -> some View {
        Button {
            client.sendClickAtCursor(button)
            UIImpactFeedbackGenerator(style: .rigid).impactOccurred()
        } label: {
            Text(label)
                .font(.callout.weight(.medium))
                .foregroundStyle(.white.opacity(0.85))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(white: 0.17))
        }
        .buttonStyle(.plain)
    }

    private var bottomBar: some View {
        HStack(spacing: 18) {
            Button { client.disconnect() } label: {
                Image(systemName: "xmark.circle.fill")
            }
            Spacer()
            SessionStats()
            if monitor.hingeAvailable {
                Text("\(Int(monitor.angle))°")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button {
                keyboardUp.toggle()
                // Pin only when forcing it open against the Mac's focus state;
                // dismissing should let auto-raise resume on the next field.
                keyboardPinnedByUser = keyboardUp && !client.textInputFocused
            } label: {
                Image(systemName: keyboardUp ? "keyboard.fill" : "keyboard")
                    .foregroundStyle(client.textInputFocused ? Color.orange : Color.white)
            }
            ModeMenu(modes: modes, landscape: landscape)
            DisplayMenu()
            QualityMenu()
        }
        .font(.callout)
        .foregroundStyle(.white)
        .padding(.horizontal, 18)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial)
    }

    @ViewBuilder
    private var modifierBar: some View {
        if client.isWindowsHost {
            WindowsKeyBar(modifiers: $modifiers).padding(.bottom, 6)
        } else {
            macModifierBar
        }
    }

    private var macModifierBar: some View {
        HStack(spacing: 8) {
            modToggle("⌘", bit: 1); modToggle("⇧", bit: 2)
            modToggle("⌥", bit: 4); modToggle("⌃", bit: 8)
            Divider().frame(height: 20)
            keyButton("esc", .escape); keyButton("tab", .tab)
            keyButton("←", .left); keyButton("→", .right)
        }
        .font(.callout)
        .foregroundStyle(.white)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.ultraThinMaterial, in: Capsule())
        .padding(.bottom, 6)
    }

    private func modToggle(_ label: String, bit: UInt16) -> some View {
        Button { modifiers ^= bit } label: {
            Text(label)
                .frame(minWidth: 28)
                .foregroundStyle(modifiers & bit != 0 ? Color.orange : Color.white)
        }
    }

    private func keyButton(_ label: String, _ key: MacKey) -> some View {
        Button {
            client.sendKey(keyCode: key.rawValue, modifiers: modifiers)
            modifiers = 0
        } label: {
            Text(label).frame(minWidth: 26)
        }
    }
}

/// Display-only mirror of the Mac screen — no touch handling, since in laptop
/// mode all input comes from the trackpad below.
///
/// Hosts the decoder's layer inside a plain UIView subclass rather than driving
/// the frame from `updateUIView`. SwiftUI's update pass does not reliably run
/// after the final layout, so the layer was being sized against stale bounds;
/// `layoutSubviews` always sees the real size.
final class ScreenMirrorView: UIView {
    private weak var videoLayer: CALayer?

    func adopt(_ incoming: CALayer) {
        guard videoLayer !== incoming else { return }
        layer.addSublayer(incoming)
        videoLayer = incoming
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let videoLayer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // The layer is shared with the handheld view, which leaves a zoom/pan
        // transform on it. Setting `frame` on a transformed layer is undefined,
        // which is what produced the cropped, zoomed-in picture here.
        videoLayer.transform = CATransform3DIdentity
        videoLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        videoLayer.bounds = CGRect(origin: .zero, size: bounds.size)
        videoLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        CATransaction.commit()
    }
}

struct ScreenMirror: UIViewRepresentable {
    let client: RemoteClient

    func makeUIView(context: Context) -> ScreenMirrorView {
        let view = ScreenMirrorView()
        view.backgroundColor = .black
        view.adopt(client.decoder.layer)
        return view
    }

    func updateUIView(_ view: ScreenMirrorView, context: Context) {
        view.adopt(client.decoder.layer)
        view.setNeedsLayout()
    }
}
