import SwiftUI
import UIKit

/// How the remote screen is driven (plan 2, layouts).
/// - direct: touch the picture where you want to click.
/// - split: picture on top, trackpad and click buttons below (the laptop
///   layout, driven by orientation or the hinge).
/// - overlay: the whole picture is a relative trackpad; when zoomed, the view
///   pans to follow the cursor. The precise mode on a phone.
enum ViewMode: String, CaseIterable, Identifiable {
    case direct, split, overlay
    var id: String { rawValue }

    var title: String {
        switch self {
        case .direct: return "Direct touch"
        case .split: return "Split with trackpad"
        case .overlay: return "Trackpad over picture"
        }
    }

    var symbol: String {
        switch self {
        case .direct: return "hand.point.up.left"
        case .split: return "rectangle.split.1x2"
        case .overlay: return "rectangle.and.hand.point.up.left"
        }
    }
}

/// The mode chosen for each device type and orientation, remembered.
/// Defaults: phone portrait split, phone landscape direct (side rails),
/// iPad landscape direct (control strip below), iPad portrait split.
@MainActor
final class ModeStore: ObservableObject {
    @Published private var stored: [String: ViewMode] = [:]

    private static var isPad: Bool { UIDevice.current.userInterfaceIdiom == .pad }

    private func key(_ landscape: Bool) -> String {
        "mode.\(Self.isPad ? "pad" : "phone").\(landscape ? "landscape" : "portrait")"
    }

    func mode(landscape: Bool) -> ViewMode {
        let k = key(landscape)
        if let m = stored[k] { return m }
        if let raw = UserDefaults.standard.string(forKey: k), let m = ViewMode(rawValue: raw) { return m }
        return landscape ? .direct : .split
    }

    func set(_ mode: ViewMode, landscape: Bool) {
        let k = key(landscape)
        stored[k] = mode
        UserDefaults.standard.set(mode.rawValue, forKey: k)
    }
}

/// The current window's safe-area insets, for layouts drawn edge to edge.
@MainActor
enum WindowInsets {
    static var current: UIEdgeInsets {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        return scene?.windows.first(where: \.isKeyWindow)?.safeAreaInsets ?? .zero
    }
}

// MARK: - Shared controls

struct ModeMenu: View {
    @ObservedObject var modes: ModeStore
    let landscape: Bool

    var body: some View {
        Menu {
            ForEach(ViewMode.allCases) { m in
                Button {
                    withAnimation(.easeInOut(duration: 0.3)) { modes.set(m, landscape: landscape) }
                } label: {
                    if modes.mode(landscape: landscape) == m {
                        Label(m.title, systemImage: "checkmark")
                    } else {
                        Text(m.title)
                    }
                }
            }
        } label: {
            Image(systemName: modes.mode(landscape: landscape).symbol)
        }
        .accessibilityLabel("Layout")
    }
}

struct QualityMenu: View {
    @EnvironmentObject var client: RemoteClient

    var body: some View {
        Menu {
            if client.isWindowsHost {
                Button { client.qualityMode = .auto } label: {
                    label("Auto (adapts to the network)", on: client.qualityMode == .auto)
                }
                Button { client.qualityMode = .dataSaver } label: {
                    label("Data saver", on: client.qualityMode == .dataSaver)
                }
                Divider()
            }
            Button("Crisp · 1080p · 12 Mbit") { client.setQuality(mbps: 12, fps: 30, maxWidth: 1920) }
            Button("Balanced · 1080p · 6 Mbit") { client.setQuality(mbps: 6, fps: 30, maxWidth: 1920) }
            Button("Light · 720p · 2 Mbit") { client.setQuality(mbps: 2, fps: 30, maxWidth: 1280) }
        } label: {
            Image(systemName: "dial.medium")
        }
        .accessibilityLabel("Quality")
    }

    @ViewBuilder
    private func label(_ text: String, on: Bool) -> some View {
        if on { Label(text, systemImage: "checkmark") } else { Text(text) }
    }
}

struct HostDisplay: Hashable {
    let width: Int
    let height: Int
    let primary: Bool
}

/// Which of the PC's monitors to see; hidden unless there are two or more.
struct DisplayMenu: View {
    @EnvironmentObject var client: RemoteClient

    var body: some View {
        if client.displays.count > 1 {
            Menu {
                ForEach(Array(client.displays.enumerated()), id: \.offset) { i, d in
                    Button { client.selectDisplay(i) } label: {
                        let text = "Monitor \(i + 1) · \(d.width)×\(d.height)\(d.primary ? " · main" : "")"
                        if i == client.currentDisplay { Label(text, systemImage: "checkmark") } else { Text(text) }
                    }
                }
            } label: {
                Image(systemName: "display.2")
            }
            .accessibilityLabel("Monitor")
        }
    }
}

/// fps, and for a Windows host: bitrate, RTT and data used this session.
struct SessionStats: View {
    @EnvironmentObject var client: RemoteClient
    var vertical = false

    var body: some View {
        let parts = statParts
        Group {
            if vertical {
                VStack(spacing: 2) { ForEach(parts, id: \.self) { Text($0) } }
            } else {
                Text(parts.joined(separator: " · "))
            }
        }
        .font(.caption2.monospacedDigit())
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .minimumScaleFactor(0.7)
    }

    private var statParts: [String] {
        var p = ["\(client.framesPerSecond) fps"]
        if client.isWindowsHost {
            p.append(String(format: "%.1f Mb/s", client.rxMbps))
            if let rtt = client.rttMs { p.append("\(rtt) ms") }
            p.append(String(format: "%.0f MB", Double(client.sessionBytes) / 1_000_000))
        }
        return p
    }
}

/// Shown over the frozen last frame while the connection is re-established.
struct ReconnectBanner: View {
    @EnvironmentObject var client: RemoteClient

    var body: some View {
        if case .reconnecting(let attempt) = client.status {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small).tint(.white)
                Text(attempt > 1 ? "Reconnecting… (try \(attempt))" : "Reconnecting…")
                    .font(.footnote.weight(.medium))
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
            .background(.ultraThinMaterial, in: Capsule())
            .padding(.top, 8)
            .transition(.move(edge: .top).combined(with: .opacity))
            .allowsHitTesting(false)
        }
    }
}

/// Short notices ("Copied from the PC") that fade on their own.
struct NoticeToast: View {
    @EnvironmentObject var client: RemoteClient

    var body: some View {
        if let text = client.notice {
            Text(text)
                .font(.footnote.weight(.medium))
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(.ultraThinMaterial, in: Capsule())
                .task(id: text) {
                    try? await Task.sleep(for: .seconds(2))
                    client.notice = nil
                }
                .allowsHitTesting(false)
        }
    }
}

// MARK: - Trackpad overlay mode

/// The picture, zoomable, panned to keep the cursor in view.
final class FollowMirrorView: UIView {
    private weak var videoLayer: CALayer?
    var contentSize: CGSize = .zero { didSet { setNeedsLayout() } }
    var zoom: CGFloat = 1 { didSet { zoom = min(max(zoom, 1), 5); follow() } }
    private var pan: CGPoint = .zero
    private var cursor = CGPoint(x: 0.5, y: 0.5)

    func adopt(_ incoming: CALayer) {
        guard videoLayer !== incoming else { return }
        layer.addSublayer(incoming)
        videoLayer = incoming
        setNeedsLayout()
    }

    func cursorMoved(_ p: CGPoint) {
        cursor = p
        follow()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        follow()
    }

    /// Keeps the cursor inside the middle 60% of the view while zoomed.
    private func follow() {
        guard let videoLayer, bounds.width > 0 else { return }
        let w = bounds.width, h = bounds.height
        var drawn = CGSize(width: w, height: h)
        if contentSize.width > 0, contentSize.height > 0 {
            let s = min(w / contentSize.width, h / contentSize.height)
            drawn = CGSize(width: contentSize.width * s, height: contentSize.height * s)
        }
        // Cursor in view coordinates at zoom 1, relative to the centre.
        let cx = (cursor.x - 0.5) * drawn.width, cy = (cursor.y - 0.5) * drawn.height
        if zoom <= 1.01 {
            pan = .zero
        } else {
            // Where the cursor lands on screen with the current pan.
            let sx = cx * zoom + pan.x, sy = cy * zoom + pan.y
            let marginX = w * 0.3, marginY = h * 0.3
            if sx > marginX { pan.x -= sx - marginX }
            if sx < -marginX { pan.x += -marginX - sx }
            if sy > marginY { pan.y -= sy - marginY }
            if sy < -marginY { pan.y += -marginY - sy }
            let maxX = max(0, (drawn.width * zoom - w) / 2), maxY = max(0, (drawn.height * zoom - h) / 2)
            pan.x = min(max(pan.x, -maxX), maxX)
            pan.y = min(max(pan.y, -maxY), maxY)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        videoLayer.transform = CATransform3DIdentity
        videoLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        videoLayer.bounds = CGRect(origin: .zero, size: bounds.size)
        videoLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        videoLayer.transform = CATransform3DConcat(
            CATransform3DMakeScale(zoom, zoom, 1),
            CATransform3DMakeTranslation(pan.x, pan.y, 0))
        CATransaction.commit()
    }
}

struct FollowMirror: UIViewRepresentable {
    let client: RemoteClient
    let contentSize: CGSize
    @Binding var zoom: CGFloat

    func makeUIView(context: Context) -> FollowMirrorView {
        let v = FollowMirrorView()
        v.backgroundColor = .black
        v.adopt(client.decoder.layer)
        client.onCursor = { [weak v] p in v?.cursorMoved(p) }
        if let c = client.cursor { v.cursorMoved(c) }
        return v
    }

    func updateUIView(_ v: FollowMirrorView, context: Context) {
        v.adopt(client.decoder.layer)
        v.contentSize = contentSize
        v.zoom = zoom
    }

    static func dismantleUIView(_ v: FollowMirrorView, coordinator: ()) {}
}

struct OverlayModeView: View {
    @EnvironmentObject var client: RemoteClient
    @ObservedObject var modes: ModeStore
    let landscape: Bool

    @State private var zoom: CGFloat = 1
    @State private var keyboardUp = false
    @State private var keyboardPinnedByUser = false
    @State private var modifiers: UInt16 = 0

    private var contentSize: CGSize {
        guard let info = client.hostInfo else { return .zero }
        return CGSize(width: info.displayWidth, height: info.displayHeight)
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.black.ignoresSafeArea()
            FollowMirror(client: client, contentSize: contentSize, zoom: $zoom)
                .ignoresSafeArea()
            TrackpadSurface(client: client, transparent: true) { delta in
                zoom = min(max(zoom * (1 + CGFloat(delta) / 220), 1), 5)
            }
            .ignoresSafeArea()

            VStack(spacing: 8) {
                if keyboardUp {
                    if client.isWindowsHost {
                        WindowsKeyBar(modifiers: $modifiers)
                    }
                    KeyboardCapture(
                        onText: { client.sendText($0) },
                        onBackspace: { client.sendKey(keyCode: MacKey.delete.rawValue, modifiers: modifiers) },
                        onReturn: { client.sendKey(keyCode: MacKey.returnKey.rawValue, modifiers: modifiers) },
                        onSpecialKey: { code, mods in client.sendKey(keyCode: code, modifiers: mods) },
                        onDismiss: { keyboardUp = false; keyboardPinnedByUser = false },
                        isWindows: client.isWindowsHost)
                        .frame(height: 0)
                }
                bar
            }
        }
        .onChange(of: client.textInputFocused) { _, focused in
            guard !keyboardPinnedByUser else { return }
            withAnimation(.easeOut(duration: 0.2)) { keyboardUp = focused }
        }
        .statusBarHidden()
    }

    private var bar: some View {
        HStack(spacing: 18) {
            Button { client.disconnect() } label: { Image(systemName: "xmark.circle.fill") }
            SessionStats()
            Spacer(minLength: 4)
            Button {
                withAnimation(.easeOut(duration: 0.2)) { zoom = zoom > 1.01 ? 1 : 2.5 }
            } label: {
                Image(systemName: zoom > 1.01 ? "minus.magnifyingglass" : "plus.magnifyingglass")
            }
            .accessibilityLabel(zoom > 1.01 ? "Zoom out" : "Zoom in on the cursor")
            Button { client.sendClickAtCursor(.right) } label: {
                Image(systemName: "contextualmenu.and.cursorarrow")
            }
            .accessibilityLabel("Right click")
            Button {
                keyboardUp.toggle()
                keyboardPinnedByUser = keyboardUp && !client.textInputFocused
            } label: {
                Image(systemName: keyboardUp ? "keyboard.fill" : "keyboard")
                    .foregroundStyle(client.textInputFocused ? Color.orange : Color.white)
            }
            ModeMenu(modes: modes, landscape: landscape)
            DisplayMenu()
            QualityMenu()
        }
        .font(.title3)
        .foregroundStyle(.white)
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(.ultraThinMaterial, in: Capsule())
        .padding(.horizontal, 12)
        .padding(.bottom, 6)
    }
}
