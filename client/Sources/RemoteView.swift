import SwiftUI
import UIKit

/// macOS virtual key codes for the keys an iOS soft keyboard can't express as text.
enum MacKey: UInt16 {
    case returnKey = 36, tab = 48, escape = 53, delete = 51
    case left = 123, right = 124, down = 125, up = 126
}

struct RemoteView: View {
    @EnvironmentObject var client: RemoteClient
    @StateObject private var hinge = HingeMonitor()
    @StateObject private var modes = ModeStore()

    @State private var dragLock = false
    @State private var keyboardUp = false
    @State private var keyboardPinnedByUser = false
    @State private var showControls = true
    @State private var modifiers: UInt16 = 0

    /// The host's display size, used for aspect-fit touch mapping.
    private var contentSize: CGSize {
        guard let info = client.hostInfo else { return .zero }
        return CGSize(width: info.displayWidth, height: info.displayHeight)
    }

    private var aspect: CGFloat {
        contentSize.width > 0 && contentSize.height > 0 ? contentSize.width / contentSize.height : 16 / 9
    }

    private var isPhone: Bool { UIDevice.current.userInterfaceIdiom == .phone }

    var body: some View {
        GeometryReader { geo in
            let landscape = geo.size.width > geo.size.height
            // The hinge (CJ's foldable) still forces the split layout.
            let mode = hinge.posture.isLaptop ? ViewMode.split : modes.mode(landscape: landscape)
            ZStack(alignment: .top) {
                switch mode {
                case .split: LaptopModeView(monitor: hinge, modes: modes, landscape: landscape)
                case .overlay: OverlayModeView(modes: modes, landscape: landscape)
                case .direct: directLayout(landscape: landscape)
                }
                VStack(spacing: 8) {
                    ReconnectBanner()
                    NoticeToast()
                }
                .animation(.easeInOut(duration: 0.25), value: client.status)
            }
            .animation(.easeInOut(duration: 0.3), value: mode)
        }
        .background { HingeProbe(monitor: hinge).frame(width: 0, height: 0) }
        .modifier(HingeObserver(monitor: hinge))
        #if DEBUG
        .onAppear { applyDebugLaunchOptions() }
        #endif
    }

    // MARK: - Direct touch

    @ViewBuilder
    private func directLayout(landscape: Bool) -> some View {
        if landscape && isPhone {
            railsLayout(landscape: landscape)
        } else if landscape {
            stripLayout(landscape: landscape)
        } else {
            floatingLayout(landscape: landscape)
        }
    }

    private var screen: some View {
        ScreenSurface(dragLock: dragLock, contentSize: contentSize, client: client)
    }

    /// iPhone landscape: a 16:9 picture leaves about 80 pt on each side; the
    /// controls go there (which also keeps them clear of the camera housing)
    /// instead of over the picture.
    private func railsLayout(landscape: Bool) -> some View {
        ZStack(alignment: .bottom) {
            GeometryReader { geo in
                let picW = min(geo.size.width, geo.size.height * aspect)
                let rail = (geo.size.width - picW) / 2
                if rail < 44 {
                    floatingLayout(landscape: landscape)
                } else {
                    HStack(spacing: 0) {
                        leftRail.frame(width: rail)
                        screen.frame(width: picW)
                        rightRail.frame(width: rail)
                    }
                }
            }
            .background(Color.black)
            .ignoresSafeArea()
            // Outside the edge-to-edge area, so it rides above the keyboard.
            keyboardOverlay
        }
        .statusBarHidden()
        .onChange(of: client.textInputFocused) { _, focused in autoKeyboard(focused) }
    }

    private var leftRail: some View {
        VStack(spacing: 22) {
            Button { client.disconnect() } label: { Image(systemName: "xmark.circle.fill") }
            Spacer()
            SessionStats(vertical: true)
            ModeMenu(modes: modes, landscape: true)
        }
        .font(.title3)
        .foregroundStyle(.white)
        .padding(.vertical, 22)
    }

    private var rightRail: some View {
        VStack(spacing: 22) {
            keyboardButton
            dragLockButton
            Spacer()
            DisplayMenu()
            QualityMenu()
        }
        .font(.title3)
        .foregroundStyle(.white)
        .padding(.vertical, 22)
    }

    /// iPad landscape: the picture as large as fits, a control strip below.
    private func stripLayout(landscape: Bool) -> some View {
        ZStack(alignment: .bottom) {
            GeometryReader { geo in
                let picH = min(geo.size.height - 52, geo.size.width / aspect)
                VStack(spacing: 0) {
                    screen.frame(height: picH)
                    controlItems(landscape: landscape)
                        .font(.title3)
                        .padding(.horizontal, 24)
                        .frame(maxHeight: .infinity)
                        .background(Color(white: 0.08))
                }
            }
            .background(Color.black.ignoresSafeArea())
            // The picture keeps its size when the keyboard rises over the strip.
            .ignoresSafeArea(.keyboard)
            keyboardOverlay
        }
        .statusBarHidden()
        .onChange(of: client.textInputFocused) { _, focused in autoKeyboard(focused) }
    }

    /// Portrait (when direct touch is chosen there): the original layout, a
    /// floating bar over the picture. Triple-tap hides it.
    private func floatingLayout(landscape: Bool) -> some View {
        ZStack(alignment: .top) {
            Color.black.ignoresSafeArea()

            screen
                .ignoresSafeArea()
                .onTapGesture(count: 3) { withAnimation { showControls.toggle() } }

            if client.framesPerSecond == 0 && client.status == .connected {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("Waiting for video…")
                        .foregroundStyle(.secondary)
                }
                .frame(maxHeight: .infinity)
            }

            if showControls {
                controlItems(landscape: landscape)
                    .font(.title3)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(.horizontal, 12)
                    .padding(.top, 6)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }

            keyboardOverlay
        }
        .statusBarHidden()
        .onChange(of: client.textInputFocused) { _, focused in autoKeyboard(focused) }
    }

    @ViewBuilder
    private var keyboardOverlay: some View {
        if keyboardUp {
            VStack {
                Spacer()
                modifierBar
                KeyboardCapture(
                    onText: { client.sendText($0) },
                    onBackspace: { client.sendKey(keyCode: MacKey.delete.rawValue,
                                                  modifiers: modifiers) },
                    onReturn: { client.sendKey(keyCode: MacKey.returnKey.rawValue,
                                               modifiers: modifiers) },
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

    /// The host reports when its focused element accepts typing, so clicking
    /// into a field raises the keyboard. A manual toggle wins until focus
    /// next changes.
    private func autoKeyboard(_ focused: Bool) {
        guard !keyboardPinnedByUser else { return }
        withAnimation(.easeOut(duration: 0.2)) { keyboardUp = focused }
    }

    // MARK: - Chrome

    private func controlItems(landscape: Bool) -> some View {
        HStack(spacing: 16) {
            Button { client.disconnect() } label: {
                Image(systemName: "xmark.circle.fill")
            }
            Spacer()
            SessionStats()
            Spacer()
            dragLockButton
            keyboardButton
            ModeMenu(modes: modes, landscape: landscape)
            DisplayMenu()
            QualityMenu()
        }
        .foregroundStyle(.white)
    }

    private var dragLockButton: some View {
        Button { dragLock.toggle() } label: {
            Image(systemName: dragLock
                  ? "hand.point.up.braille.fill" : "hand.point.up.braille")
                .foregroundStyle(dragLock ? Color.orange : Color.white)
        }
        .accessibilityLabel(dragLock ? "Drag lock on" : "Drag lock off")
    }

    private var keyboardButton: some View {
        Button {
            keyboardUp.toggle()
            // Pin only when forcing it open against the host's focus state.
            keyboardPinnedByUser = keyboardUp && !client.textInputFocused
        } label: {
            Image(systemName: keyboardUp ? "keyboard.fill" : "keyboard")
                .foregroundStyle(client.textInputFocused ? Color.orange : Color.white)
        }
        .accessibilityLabel("Keyboard")
    }

    #if DEBUG
    /// Simulator screenshots: `-mrwShowKeys YES` opens the key bar,
    /// `-mrwMode direct|split|overlay` picks the layout for the current
    /// orientation, `-mrwOrientation landscape|portrait` rotates the window.
    private func applyDebugLaunchOptions() {
        let args = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        if args["mrwShowKeys"] != nil { keyboardUp = true }
        let landscape = (args["mrwOrientation"] as? String) == "landscape"
        if let o = args["mrwOrientation"] as? String,
           let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: o == "landscape" ? .landscapeRight : .portrait))
        }
        if let raw = args["mrwMode"] as? String, let m = ViewMode(rawValue: raw) {
            modes.set(m, landscape: landscape)
        }
    }
    #endif

    @ViewBuilder
    private var modifierBar: some View {
        if client.isWindowsHost {
            WindowsKeyBar(modifiers: $modifiers).padding(.bottom, 8)
        } else {
            macModifierBar
        }
    }

    private var macModifierBar: some View {
        HStack(spacing: 8) {
            modToggle("⌘", bit: 1)
            modToggle("⇧", bit: 2)
            modToggle("⌥", bit: 4)
            modToggle("⌃", bit: 8)

            Divider().frame(height: 22)

            keyButton("esc", .escape)
            keyButton("tab", .tab)
            keyButton("↑", .up); keyButton("↓", .down)
            keyButton("←", .left); keyButton("→", .right)
        }
        .font(.callout)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial, in: Capsule())
        .padding(.bottom, 8)
    }

    private func modToggle(_ label: String, bit: UInt16) -> some View {
        Button {
            modifiers ^= bit
        } label: {
            Text(label)
                .frame(minWidth: 30)
                .foregroundStyle(modifiers & bit != 0 ? Color.orange : Color.white)
        }
    }

    private func keyButton(_ label: String, _ key: MacKey) -> some View {
        Button {
            client.sendKey(keyCode: key.rawValue, modifiers: modifiers)
            // Modifiers are one-shot, matching how a physical keyboard behaves.
            modifiers = 0
        } label: {
            Text(label).frame(minWidth: 26)
        }
    }
}

// MARK: - Keyboard capture

/// A zero-size first responder adopting UIKeyInput. This is far more reliable
/// than diffing a UITextField's text, which mangles autocorrect and IME input.
struct KeyboardCapture: UIViewRepresentable {
    let onText: (String) -> Void
    let onBackspace: () -> Void
    let onReturn: () -> Void
    var onSpecialKey: ((UInt16, UInt16) -> Void)? = nil
    var onDismiss: (() -> Void)? = nil
    /// Windows host: the accessory bar shows Ctrl/Alt/Shift/Win and Del.
    var isWindows = false

    func makeUIView(context: Context) -> KeyCaptureView {
        let v = KeyCaptureView()
        apply(to: v)
        DispatchQueue.main.async { v.becomeFirstResponder() }
        return v
    }

    func updateUIView(_ view: KeyCaptureView, context: Context) {
        apply(to: view)
    }

    private func apply(to v: KeyCaptureView) {
        v.onText = onText
        v.onBackspace = onBackspace
        v.onReturn = onReturn
        v.onSpecialKey = onSpecialKey
        v.onDismiss = onDismiss
        v.isWindows = isWindows
    }
}

final class KeyCaptureView: UIView, UIKeyInput {
    var onText: ((String) -> Void)?
    var onBackspace: (() -> Void)?
    var onReturn: (() -> Void)?
    var onSpecialKey: ((UInt16, UInt16) -> Void)?
    var onDismiss: (() -> Void)?
    var isWindows = false {
        didSet {
            guard isWindows != oldValue else { return }
            modifiers = 0
            modButtons.removeAll()
            accessoryBar = buildAccessoryBar()
            if isFirstResponder { reloadInputViews() }
        }
    }

    private var modifiers: UInt16 = 0
    private var modButtons: [UInt16: UIButton] = [:]

    override var canBecomeFirstResponder: Bool { true }
    var hasText: Bool { true }

    func insertText(_ text: String) {
        if text == "\n" { onReturn?() } else { onText?(text) }
    }

    func deleteBackward() { onBackspace?() }

    var autocorrectionType: UITextAutocorrectionType {
        get { .no } set { }
    }
    var autocapitalizationType: UITextAutocapitalizationType {
        get { .none } set { }
    }

    // MARK: - Accessory bar

    /// Rides directly above the system keyboard. Previously these controls were
    /// in the app's own bottom bar, which the keyboard covered — leaving no way
    /// to dismiss it.
    override var inputAccessoryView: UIView? { accessoryBar }

    private lazy var accessoryBar: UIView = buildAccessoryBar()

    private func buildAccessoryBar() -> UIView {
        let bar = UIView(frame: CGRect(x: 0, y: 0, width: 0, height: 48))
        bar.backgroundColor = UIColor(white: 0.14, alpha: 1.0)
        bar.autoresizingMask = .flexibleWidth

        let stack = UIStackView()
        stack.axis = .horizontal
        stack.distribution = .fillProportionally
        stack.alignment = .fill
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(stack)

        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: bar.trailingAnchor, constant: -8),
            stack.topAnchor.constraint(equalTo: bar.topAnchor, constant: 5),
            stack.bottomAnchor.constraint(equalTo: bar.bottomAnchor, constant: -5),
        ])

        let modifierSet: [(String, UInt16)] = isWindows
            ? [("Ctrl", 8), ("Alt", 4), ("⇧", 2), ("Win", 16)]
            : [("⌘", 1), ("⇧", 2), ("⌥", 4), ("⌃", 8)]
        for (label, bit) in modifierSet {
            let b = makeButton(label)
            b.tag = Int(bit)
            b.addTarget(self, action: #selector(toggleModifier(_:)), for: .touchUpInside)
            modButtons[bit] = b
            stack.addArrangedSubview(b)
        }

        var keys: [(String, UInt16)] = [("esc", MacKey.escape.rawValue), ("⇥", MacKey.tab.rawValue),
                                         ("←", MacKey.left.rawValue), ("→", MacKey.right.rawValue),
                                         ("↑", MacKey.up.rawValue), ("↓", MacKey.down.rawValue)]
        if isWindows { keys += [("Del", WinKey.forwardDelete), ("⊞", WinKey.windows)] }
        for (label, code) in keys {
            let b = makeButton(label)
            b.tag = Int(code)
            b.addTarget(self, action: #selector(pressSpecial(_:)), for: .touchUpInside)
            stack.addArrangedSubview(b)
        }

        let hide = makeButton("", image: "keyboard.chevron.compact.down")
        hide.addTarget(self, action: #selector(dismissKeyboard), for: .touchUpInside)
        stack.addArrangedSubview(hide)

        return bar
    }

    private func makeButton(_ title: String, image: String? = nil) -> UIButton {
        let b = UIButton(type: .system)
        if let image {
            b.setImage(UIImage(systemName: image), for: .normal)
        } else {
            b.setTitle(title, for: .normal)
            b.titleLabel?.font = .systemFont(ofSize: 15, weight: .medium)
        }
        b.tintColor = .white
        b.setTitleColor(.white, for: .normal)
        b.backgroundColor = UIColor(white: 0.24, alpha: 1.0)
        b.layer.cornerRadius = 7
        return b
    }

    @objc private func toggleModifier(_ sender: UIButton) {
        let bit = UInt16(sender.tag)
        modifiers ^= bit
        let on = modifiers & bit != 0
        sender.backgroundColor = on
            ? UIColor.systemOrange
            : UIColor(white: 0.24, alpha: 1.0)
    }

    @objc private func pressSpecial(_ sender: UIButton) {
        onSpecialKey?(UInt16(sender.tag), modifiers)
        clearModifiers()
    }

    @objc private func dismissKeyboard() {
        onDismiss?()
        resignFirstResponder()
    }

    /// Modifiers are one-shot, matching a physical keyboard.
    private func clearModifiers() {
        modifiers = 0
        for (_, b) in modButtons {
            b.backgroundColor = UIColor(white: 0.24, alpha: 1.0)
        }
    }
}
