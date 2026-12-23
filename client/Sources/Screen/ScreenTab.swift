import SwiftUI
import UIKit
import Combine

/// The PC's screen (DESIGN.md section 7). Portrait: the picture sits inside
/// the safe area (iPhone: fills the height; iPad: the whole screen, Fit), the
/// puck floats at the bottom. Landscape: the picture sits between two glass
/// rails, above the home band. Fit / Fill is remembered per orientation.
struct ScreenTab: View {
    @Environment(\.hostCaps) private var caps
    @EnvironmentObject var client: RemoteClient
    @EnvironmentObject var store: PitWallStore
    @EnvironmentObject var router: PitRouter
    @EnvironmentObject var model: ScreenModel
    @StateObject private var keyboard = KeyboardHeight()
    let videoLayer: CALayer
    let grabber: FrameGrabber?
    let contentSize: CGSize

    private var reconnecting: Bool {
        if case .reconnecting = client.status { return true }
        return false
    }

    var body: some View {
        GeometryReader { g in
            let landscape = g.size.width > g.size.height
            ZStack {
                Color.black.ignoresSafeArea()
                if landscape { landscapeLayout(g) } else { portraitLayout(g) }
                if model.keyboardUp {
                    SoftKeyboardCapture(model: model, client: client)
                        .frame(width: 1, height: 1)
                        .opacity(0.01)
                        .accessibilityHidden(true)
                }
                if reconnecting { ReconnectCard().transition(.opacity) }
            }
            .onChange(of: landscape, initial: true) { _, l in model.orientationChanged(landscape: l) }
        }
        .defersSystemGestures(on: .bottom)
        .persistentSystemOverlays(.hidden)
        .sheet(isPresented: $model.trayOpen) { TraySheet() }
        // onChange, not onReceive: a publisher built in body is resubscribed on
        // every render and replays its value, which looped the first frame.
        .onChange(of: client.textInputFocused) { _, focused in model.focusChanged(focused) }
        .onChange(of: model.upright) { _, on in store.send(.upright(on)) }
        .onChange(of: client.currentDisplay) { _, _ in model.resetToken += 1 }
        .onDisappear { model.releaseAll() }
    }

    // MARK: Portrait

    private func portraitLayout(_ g: GeometryProxy) -> some View {
        let stripUp = model.keyboardUp || model.stripOnly
        let occluded = stripUp ? keyboard.height + KeyStrip.height : 0
        return ZStack(alignment: .bottom) {
            surface(occluded: occluded)
                .ignoresSafeArea(.keyboard)
            if !model.chromeHidden {
                VStack(spacing: 0) {
                    HStack(alignment: .top) {
                        // Always on screen: the Thumb Island can replace the puck.
                        FitToggle()
                        ScreenshotButton()
                        Spacer()
                        MiniMap(grabber: grabber)
                    }
                    .padding(.horizontal, 10).padding(.top, 6)
                    Spacer()
                    if model.shelfOpen && caps.taskbar {
                        TaskbarShelf(grabber: grabber, contentSize: contentSize)
                            .padding(.horizontal, 8)
                            .padding(.bottom, 8)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                    if stripUp {
                        KeyStrip()
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    } else {
                        Puck()
                            .padding(.bottom, 12)
                    }
                }
            }
        }
        .animation(Motion.std, value: stripUp)
        .animation(Motion.std, value: model.shelfOpen)
    }

    // MARK: Landscape

    private func landscapeLayout(_ g: GeometryProxy) -> some View {
        HStack(spacing: 0) {
            if !model.chromeHidden { Rail(side: .left) }
            ZStack(alignment: .bottom) {
                surface(occluded: model.keyboardUp || model.stripOnly ? keyboard.height + KeyStrip.height : 0)
                    .ignoresSafeArea(.keyboard)
                VStack(spacing: 0) {
                    HStack { Spacer(); if !model.chromeHidden { MiniMap(grabber: grabber) } }
                        .padding(8)
                    Spacer()
                    if model.shelfOpen && caps.taskbar && !model.chromeHidden {
                        TaskbarShelf(grabber: grabber, contentSize: contentSize).padding(8)
                    }
                    if model.keyboardUp || model.stripOnly { KeyStrip() }
                    if let s = store.islandSession, !model.chromeHidden, !(model.keyboardUp || model.stripOnly) {
                        ThumbIsland(session: s, compact: true).padding(.bottom, 8)
                    }
                }
            }
            if !model.chromeHidden { Rail(side: .right) }
        }
    }

    private func surface(occluded: CGFloat) -> some View {
        RemoteSurface(client: client, model: model, layer: videoLayer, grabber: grabber,
                      contentSize: contentSize, paused: reconnecting, occludedBottom: max(0, occluded))
            .id(model.resetToken)
    }
}

/// How far the keyboard reaches above the bottom safe area (0 when hidden).
/// The picture ends at the safe area, so the home-indicator inset under the
/// keyboard covers none of it: counting it panned the picture 34 pt too far.
@MainActor
final class KeyboardHeight: ObservableObject {
    @Published var height: CGFloat = 0

    nonisolated static func overlap(screenMaxY: CGFloat, keyboardMinY: CGFloat, bottomInset: CGFloat) -> CGFloat {
        max(0, screenMaxY - keyboardMinY - bottomInset)
    }
    private var tokens: [NSObjectProtocol] = []

    init() {
        let nc = NotificationCenter.default
        tokens.append(nc.addObserver(forName: UIResponder.keyboardWillChangeFrameNotification, object: nil, queue: .main) { [weak self] n in
            guard let end = n.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
            MainActor.assumeIsolated {
                let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene
                let screen = scene?.screen.bounds ?? end
                let inset = scene?.keyWindow?.safeAreaInsets.bottom ?? 0
                self?.height = KeyboardHeight.overlap(screenMaxY: screen.maxY, keyboardMinY: end.minY, bottomInset: inset)
            }
        })
        tokens.append(nc.addObserver(forName: UIResponder.keyboardWillHideNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.height = 0 }
        })
    }

    deinit { tokens.forEach(NotificationCenter.default.removeObserver) }
}

// MARK: - Puck and Thumb Island

/// The floating control at the bottom. When a session waits, it grows into
/// the Thumb Island with 1 Yes / 2 Always / 3 No under the thumb. No top toast.
struct Puck: View {
    @EnvironmentObject var store: PitWallStore
    @EnvironmentObject var model: ScreenModel
    @EnvironmentObject var router: PitRouter
    @Namespace private var ns

    var body: some View {
        GlassEffectContainer(spacing: 10) {
            if let s = store.islandSession {
                ThumbIsland(session: s, compact: false)
                    .glassEffectID("puck", in: ns)
            } else {
                HStack(spacing: 4) {
                    puckButton("square.grid.2x2", "Back to Wall") { router.tab = .wall }
                    HealthPill().padding(.horizontal, 8).frame(height: Pit.puckButton)
                    puckButton("keyboard", model.keyboardUp ? "Hide keyboard" : "Keyboard") { model.toggleKeyboard() }
                    puckButton("cursorarrow.click.2", "Right click") { model.rightClick() }
                    puckButton("ellipsis", "More") { model.trayOpen = true }
                        .overlay(alignment: .topTrailing) {
                            if store.waiting.count > 0 {
                                Text("\(store.waiting.count)").font(.system(size: 11, weight: .bold)).foregroundStyle(Pit.onRed)
                                    .frame(minWidth: 18, minHeight: 18).background(Pit.red, in: Capsule())
                                    .offset(x: -2, y: 2)
                            }
                        }
                }
                .padding(.horizontal, 6)
                .pitGlass(Capsule(), interactive: true)
                .glassEffectID("puck", in: ns)
            }
        }
        .animation(Motion.morph, value: store.islandSession?.id)
    }

    private func puckButton(_ symbol: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 19, weight: .semibold)).foregroundStyle(Pit.ink)
                .frame(width: Pit.puckButton, height: Pit.puckButton)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

/// The small Fit / Fill switch at the top left of the portrait Screen. It
/// names what a tap does; two-finger double tap and the tray do the same.
struct FitToggle: View {
    @EnvironmentObject var model: ScreenModel

    var body: some View {
        Button { model.toggleFit() } label: {
            HStack(spacing: 5) {
                Image(systemName: FitButton.symbol(model.fit)).font(.system(size: 13, weight: .bold))
                Text(model.fit == .fill ? "Fit" : "Fill").font(.system(size: 13, weight: .semibold, design: .rounded))
            }
            .foregroundStyle(Pit.ink)
            .padding(.horizontal, 12)
            .frame(height: 34)
            .pitGlass(Capsule(), interactive: true)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(FitButton.label(model.fit))
        .accessibilityHint("Two-finger double tap does the same")
    }
}

/// One tap: the PC's whole screen, at full resolution, saved to Photos.
struct ScreenshotButton: View {
    @EnvironmentObject var files: FilesModel
    var rail = false

    var body: some View {
        Button {
            Haptics.light()
            guard files.available else { files.notice = "The PC's host needs the Files update for screenshots"; return }
            Task { await files.screenshotToPhotos() }
        } label: {
            ZStack {
                if files.busyOp == "Screenshot" { ProgressView().tint(Pit.ink) }
                else { Image(systemName: "camera.viewfinder").font(.system(size: rail ? 18 : 14, weight: .bold)).foregroundStyle(Pit.ink) }
            }
            .frame(width: rail ? Pit.railButton : 44, height: rail ? Pit.railButton : 34)
            .modifier(ScreenshotGlass(rail: rail))
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(files.busyOp == "Screenshot")
        .accessibilityLabel("Save a PC screenshot to Photos")
    }
}

private struct ScreenshotGlass: ViewModifier {
    let rail: Bool
    @ViewBuilder func body(content: Content) -> some View {
        if rail { content.pitGlass(Circle(), interactive: true) } else { content.pitGlass(Capsule(), interactive: true) }
    }
}

/// The Fit / Fill button's look: it shows what a tap does.
enum FitButton {
    static func symbol(_ fit: Viewport.Fit) -> String {
        fit == .fill ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right"
    }
    static func label(_ fit: Viewport.Fit) -> String {
        fit == .fill ? "Fit whole screen" : "Fill height"
    }
}

/// The waiting session, its question, and its answers by meaning. The host
/// maps each meaning to the prompt's own numbered option.
struct ThumbIsland: View {
    @EnvironmentObject var store: PitWallStore
    @EnvironmentObject var router: PitRouter
    let session: AgentSession
    let compact: Bool

    var body: some View {
        let w = session.waiting
        let isQuestion = w?.kind == .input || (w?.options.isEmpty == false && w?.option(.yes) == nil)
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                StatusDot(color: Pit.red)
                Text(session.name).font(.pitTitle).foregroundStyle(Pit.ink).lineLimit(1)
                Text(w?.kind.phrase ?? "needs you").font(.pitSubhead).foregroundStyle(Pit.ink2).lineLimit(1)
                Spacer(minLength: 4)
                if store.waiting.count > 1 {
                    Text("+\(store.waiting.count - 1)").font(.pitCaption).foregroundStyle(Pit.ink2)
                }
                Button { store.dismissIsland(session) } label: {
                    Image(systemName: "chevron.down").font(.subheadline.weight(.bold)).foregroundStyle(Pit.ink2)
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Hide for now")
            }
            if !compact, let text = w?.summary {
                Text(text).font(.pitMono).foregroundStyle(Pit.ink).lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10).background(Color.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            HStack(spacing: 8) {
                if isQuestion {
                    islandButton("Reply…", fill: Pit.surface3) { router.reply(session) }
                } else {
                    islandButton("1 Yes", fill: Pit.red, ink: Pit.onRed) { answer(.yes) }
                        .disabled(w?.options.isEmpty == false && w?.option(.yes) == nil)
                    islandButton("2 Always", fill: Pit.surface3) { answer(.always) }
                        .disabled(w?.options.isEmpty == false && w?.option(.always) == nil)
                    islandButton("3 No", fill: Pit.surface3) { answer(.no) }
                }
                islandButton("Open", fill: Pit.surface3) { router.jumpIn(session) }
            }
        }
        .padding(12)
        .frame(maxWidth: 520)
        .pitGlass(RoundedRectangle(cornerRadius: 26, style: .continuous), tint: Pit.red.opacity(0.18))
        .overlay(RoundedRectangle(cornerRadius: 26, style: .continuous).strokeBorder(Pit.red.opacity(0.55)))
        .padding(.horizontal, 10)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(session.name) \(w?.kind.phrase ?? "needs you"): \(w?.summary ?? "")")
        .sensoryFeedback(.warning, trigger: session.waitStart)
    }

    private func answer(_ role: AnswerRole) {
        store.answer(session, role)
        Haptics.success()
    }

    private func islandButton(_ title: String, fill: Color, ink: Color = Pit.ink, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.pitTitle).lineLimit(1).minimumScaleFactor(0.75)
                .frame(maxWidth: .infinity, minHeight: 48)
        }
        .buttonStyle(PressStyle(fill: fill, foreground: ink))
    }
}

// MARK: - Key strip

/// Above the soft keyboard. Page 1 is what Claude Code needs: Esc, Shift+Tab,
/// Ctrl, arrows, 1 2 3, Enter. Swipe for the other pages. Every key is 44 pt+.
struct KeyStrip: View {
    @EnvironmentObject var model: ScreenModel
    @EnvironmentObject var client: RemoteClient
    @Environment(\.hostCaps) private var caps
    @State private var page: Int? = 0
    /// Keys row, controls row and padding.
    static let height: CGFloat = 104

    var body: some View {
        VStack(spacing: 4) {
            ScrollView(.horizontal) {
                LazyHStack(spacing: 0) {
                    pageView(0) { page1 }
                    pageView(1) { page2 }
                    pageView(2) { page3 }
                    pageView(3) { page4 }
                }
                .scrollTargetLayout()
            }
            .scrollTargetBehavior(.paging)
            .scrollIndicators(.hidden)
            .scrollPosition(id: $page)
            .frame(height: 48)
            HStack(spacing: 0) {
                rowButton("keyboard.chevron.compact.down", "Hide keys") {
                    model.keyboardUp = false
                    model.stripOnly = false
                    model.keyboardPinned = false
                }
                rowButton(model.keyboardUp ? "keyboard.badge.ellipsis" : "keyboard", model.keyboardUp ? "Keys only" : "Keyboard") {
                    if model.keyboardUp { model.keyboardUp = false; model.stripOnly = true } else { model.toggleKeyboard() }
                }
                Spacer()
                HStack(spacing: 6) {
                    ForEach(0..<4) { i in
                        Circle().fill(i == (page ?? 0) ? Pit.ink : Pit.ink3.opacity(0.5)).frame(width: 5, height: 5)
                    }
                }
                .accessibilityHidden(true)
                Spacer()
                if caps.taskbar {
                    rowButton("menubar.dock.rectangle", "Taskbar") { model.shelfOpen.toggle() }
                } else {
                    rowButton("magnifyingglass", "Spotlight") { model.spotlight() }
                }
                rowButton("cursorarrow.click.2", "Right click") { model.rightClick() }
            }
            .frame(height: 44)
        }
        .padding(.vertical, 4)
        .background(Pit.surface1.opacity(0.96))
        .overlay(alignment: .top) { Rectangle().fill(Pit.hairline).frame(height: 1) }
    }

    private func rowButton(_ symbol: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 16, weight: .semibold)).foregroundStyle(Pit.ink2)
                .frame(width: 48, height: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private func pageView<C: View>(_ i: Int, @ViewBuilder _ c: () -> C) -> some View {
        HStack(spacing: 4) { c() }
            .padding(.horizontal, 6)
            .containerRelativeFrame(.horizontal)
            .id(i)
    }

    @ViewBuilder private var page1: some View {
        key("esc") { model.press(KeyMap.escape) }
        key("⇧tab", label: "Shift Tab") { model.press(KeyMap.tab, extra: 2) }
        ModKey(m: .ctrl)
        ArrowNub()
        key("1") { model.type("1") }
        key("2") { model.type("2") }
        key("3") { model.type("3") }
        key("⏎", label: "Enter", red: true) { model.press(KeyMap.returnKey) }
    }

    @ViewBuilder private var page2: some View {
        key("tab", label: "Tab") { model.press(KeyMap.tab) }
        ModKey(m: .alt)
        ModKey(m: .win)
        ModKey(m: .shift)
        key("home", label: "Home") { model.press(WinKey.home) }
        key("end", label: "End") { model.press(WinKey.end) }
        key("pgup", label: "Page up") { model.press(WinKey.pageUp) }
        key("pgdn", label: "Page down") { model.press(WinKey.pageDown) }
    }

    @ViewBuilder private var page3: some View {
        ForEach(0..<6) { i in key("F\(i + 1)") { model.press(WinKey.functionKeys[i]) } }
        key("⌫", label: "Backspace") { model.backspace() }
        key("del", label: "Delete") { model.press(WinKey.forwardDelete) }
    }

    @ViewBuilder private var page4: some View {
        ForEach(6..<12) { i in key("F\(i + 1)") { model.press(WinKey.functionKeys[i]) } }
        if caps.secureAttention {
            key("ctl·alt·del", label: "Control Alt Delete", wide: true) { model.ctrlAltDel(); Haptics.heavy() }
        } else {
            key("mission", label: "Mission Control", wide: true) { model.missionControl() }
        }
    }

    private func key(_ title: String, label: String? = nil, red: Bool = false, wide: Bool = false,
                     action: @escaping () -> Void) -> some View {
        Button {
            action()
            Haptics.light()
        } label: {
            Text(title).font(.system(size: title.count > 3 ? 13 : 16, weight: .semibold, design: .rounded))
                .lineLimit(1).minimumScaleFactor(0.7)
                .frame(minWidth: wide ? 88 : 44, maxWidth: wide ? 120 : .infinity, minHeight: 44)
        }
        .buttonStyle(PressStyle(fill: red ? Pit.red : Pit.surface3, foreground: red ? Pit.onRed : Pit.ink, radius: Pit.rKey))
        .accessibilityLabel(label ?? title)
    }
}

/// Tap: one-shot (next key only). Double-tap: locked. Hold: held while down.
struct ModKey: View {
    @EnvironmentObject var model: ScreenModel
    @Environment(\.hostCaps) private var caps
    let m: WinModifier
    @State private var holding = false

    var body: some View {
        let mode = model.modifiers.mode(m)
        Text(caps.label(m))
            .font(.system(size: 14, weight: .semibold, design: .rounded))
            .foregroundStyle(mode == .off ? Pit.ink : Pit.onRed)
            .frame(minWidth: 44, maxWidth: .infinity, minHeight: 44)
            .background(RoundedRectangle(cornerRadius: Pit.rKey, style: .continuous)
                .fill(mode == .off ? Pit.surface3 : Pit.red))
            .overlay {
                if mode == .locked {
                    RoundedRectangle(cornerRadius: Pit.rKey, style: .continuous).strokeBorder(Color.white, lineWidth: 2)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { model.tapModifier(m) }
            .onLongPressGesture(minimumDuration: 0.3, maximumDistance: 30) {
            } onPressingChanged: { pressing in
                if pressing {
                    holding = true
                } else if holding, model.modifiers.mode(m) == .held {
                    model.holdModifier(m, false)
                    holding = false
                }
            }
            .simultaneousGesture(LongPressGesture(minimumDuration: 0.3).onEnded { _ in
                model.holdModifier(m, true)
                Haptics.rigid()
            })
            .accessibilityElement()
            .accessibilityLabel(caps.spoken(m))
            .accessibilityValue(model.modifiers.spokenState(m))
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { model.tapModifier(m) }
    }
}

/// One 44 pt key for all four arrows: swipe toward a direction; hold to repeat.
struct ArrowNub: View {
    @EnvironmentObject var model: ScreenModel
    @State private var direction: UInt16?
    @State private var repeatTask: Task<Void, Never>?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: Pit.rKey, style: .continuous).fill(Pit.surface3)
            Image(systemName: icon).font(.system(size: 16, weight: .bold)).foregroundStyle(direction == nil ? Pit.ink2 : Pit.redInk)
        }
        .frame(minWidth: 52, maxWidth: .infinity, minHeight: 44)
        .contentShape(Rectangle())
        .gesture(DragGesture(minimumDistance: 6)
            .onChanged { v in
                let d = Self.direction(v.translation)
                guard d != direction else { return }
                direction = d
                repeatTask?.cancel()
                guard let d else { return }
                model.press(d)
                Haptics.selection()
                repeatTask = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(380))
                    while !Task.isCancelled {
                        model.press(d)
                        try? await Task.sleep(for: .milliseconds(90))
                    }
                }
            }
            .onEnded { _ in
                repeatTask?.cancel()
                direction = nil
            })
        // The strip can leave mid-swipe (the keyboard follows the PC's text
        // focus), and then onEnded never runs: stop the repeat, or arrow keys
        // keep going to the PC.
        .onDisappear {
            repeatTask?.cancel()
            repeatTask = nil
            direction = nil
        }
        .accessibilityElement()
        .accessibilityLabel("Arrow keys")
        .accessibilityHint("Swipe up, down, left or right")
        .accessibilityAdjustableAction { dir in
            model.press(dir == .increment ? KeyMap.up : KeyMap.down)
        }
    }

    private var icon: String {
        switch direction {
        case KeyMap.up: return "arrowtriangle.up.fill"
        case KeyMap.down: return "arrowtriangle.down.fill"
        case KeyMap.left: return "arrowtriangle.left.fill"
        case KeyMap.right: return "arrowtriangle.right.fill"
        default: return "arrow.up.and.down.and.arrow.left.and.right"
        }
    }

    static func direction(_ t: CGSize) -> UInt16? {
        guard hypot(t.width, t.height) > 8 else { return nil }
        if abs(t.width) > abs(t.height) { return t.width > 0 ? KeyMap.right : KeyMap.left }
        return t.height > 0 ? KeyMap.down : KeyMap.up
    }
}

/// Invisible text field target for the soft keyboard. Typed text goes through
/// ScreenModel.type, so an active Ctrl or Alt turns letters into key events.
/// Hardware keys go through the router (Ctrl+Opt+Cmd shortcuts included).
struct SoftKeyboardCapture: UIViewRepresentable {
    @ObservedObject var model: ScreenModel
    let client: RemoteClient

    func makeUIView(context: Context) -> CaptureView {
        let v = CaptureView()
        v.model = model
        v.router.sendKey = { [weak client] down, code, mods in client?.sendKeyEvent(down: down, keyCode: code, modifiers: mods) }
        v.router.extraBits = { [weak model] in model?.stripBits ?? 0 }
        v.router.consumeExtra = { [weak model] in model?.consumeOneShots() }
        v.router.onHardwareKeyboard = { [weak model] in
            guard let model, !model.hardwareKeyboard else { return }
            model.hardwareKeyboard = true
            model.stripOnly = true
        }
        v.router.onShortcut = { s in NotificationCenter.default.post(name: .pitShortcut, object: s.rawValue) }
        DispatchQueue.main.async { _ = v.becomeFirstResponder() }
        return v
    }

    func updateUIView(_ v: CaptureView, context: Context) {
        v.model = model
        if !v.isFirstResponder { DispatchQueue.main.async { _ = v.becomeFirstResponder() } }
    }

    static func dismantleUIView(_ v: CaptureView, coordinator: ()) {
        v.router.releaseAll()
        _ = v.resignFirstResponder()
    }

    final class CaptureView: UIView, UIKeyInput {
        weak var model: ScreenModel?
        let router = HardwareKeyRouter()

        override var canBecomeFirstResponder: Bool { true }
        var hasText: Bool { true }
        func insertText(_ text: String) { MainActor.assumeIsolated { model?.type(text) } }
        func deleteBackward() { MainActor.assumeIsolated { model?.backspace() } }
        var autocorrectionType: UITextAutocorrectionType { get { .no } set {} }
        var autocapitalizationType: UITextAutocapitalizationType { get { .none } set {} }
        var spellCheckingType: UITextSpellCheckingType { get { .no } set {} }
        var smartQuotesType: UITextSmartQuotesType { get { .no } set {} }
        var smartDashesType: UITextSmartDashesType { get { .no } set {} }
        var keyboardAppearance: UIKeyboardAppearance { get { .dark } set {} }

        override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            let rest = MainActor.assumeIsolated { router.began(presses) }
            if !rest.isEmpty { super.pressesBegan(rest, with: event) }
        }

        override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            let rest = MainActor.assumeIsolated { router.ended(presses) }
            if !rest.isEmpty { super.pressesEnded(rest, with: event) }
        }
    }
}

// MARK: - Landscape rails

/// Glass rails beside the picture. The L / R hold buttons are real glass
/// shapes: the button stays down while the finger does (drag with the other hand).
struct Rail: View {
    enum Side { case left, right }
    @EnvironmentObject var model: ScreenModel
    @EnvironmentObject var router: PitRouter
    @EnvironmentObject var store: PitWallStore
    let side: Side

    var body: some View {
        GlassEffectContainer(spacing: 8) {
            VStack(spacing: 10) {
                if side == .left {
                    railButton("square.grid.2x2", "Back to Wall") { router.tab = .wall }
                    railButton("escape", "Escape") { model.press(KeyMap.escape) }
                    railButton("keyboard", "Keyboard") { model.toggleKeyboard() }
                    Spacer(minLength: 8)
                    HoldButton(title: "L", button: .left)
                } else {
                    HealthPill(compact: true).frame(width: Pit.railButton, height: 28)
                    railButton("ellipsis", "More") { model.trayOpen = true }
                        .overlay(alignment: .topTrailing) {
                            if store.waiting.count > 0 { Circle().fill(Pit.red).frame(width: 10, height: 10) }
                        }
                    railButton(FitButton.symbol(model.fit), FitButton.label(model.fit)) { model.toggleFit() }
                    ScreenshotButton(rail: true)
                    Spacer(minLength: 8)
                    HoldButton(title: "R", button: .right)
                }
            }
            .padding(.vertical, 10)
        }
        .frame(width: 64)
        .padding(.horizontal, 4)
    }

    private func railButton(_ symbol: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 18, weight: .semibold)).foregroundStyle(Pit.ink)
                .frame(width: Pit.railButton, height: Pit.railButton)
        }
        .buttonStyle(.plain)
        .pitGlass(Circle(), interactive: true)
        .accessibilityLabel(label)
    }
}

struct HoldButton: View {
    @EnvironmentObject var model: ScreenModel
    let title: String
    let button: MouseButton
    @GestureState private var pressing = false

    private var held: Bool { button == .left ? model.leftHeld : model.rightHeld }

    var body: some View {
        Text(title)
            .font(.system(size: 20, weight: .heavy, design: .rounded))
            .foregroundStyle(held ? Pit.onRed : Pit.ink)
            .frame(width: Pit.railButton, height: 88)
            .pitGlass(RoundedRectangle(cornerRadius: 24, style: .continuous), interactive: true,
                      tint: held ? Pit.red.opacity(0.85) : nil)
            .scaleEffect(held ? 0.95 : 1)
            .animation(Motion.snap, value: held)
            .gesture(DragGesture(minimumDistance: 0)
                .updating($pressing) { _, s, _ in s = true }
                .onChanged { _ in if !held { model.holdButton(button, true) } }
                .onEnded { _ in model.holdButton(button, false) })
            .onChange(of: pressing) { _, p in if !p && held { model.holdButton(button, false) } }
            // Rotating to portrait while holding removes the rail before the
            // gesture ends: let go of the PC's button.
            .onDisappear { if held { model.holdButton(button, false) } }
            .accessibilityElement()
            .accessibilityLabel(button == .left ? "Left button, hold" : "Right button, hold")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { model.holdButton(button, true); model.holdButton(button, false) }
    }
}

// MARK: - Taskbar shelf

/// The PC's taskbar, cut from the live frame and drawn at 44 pt so its icons
/// are tappable on a phone. Tap clicks the icon; long-press right-clicks it.
struct TaskbarShelf: View {
    @EnvironmentObject var client: RemoteClient
    @EnvironmentObject var model: ScreenModel
    let grabber: FrameGrabber?
    let contentSize: CGSize
    @State private var image: CGImage?
    @State private var lastTouch: CGPoint = .zero
    private let timer = Timer.publish(every: 0.5, on: .main, in: .common).autoconnect()

    /// The taskbar's share of the picture's height: from the host's
    /// displayInfo (real size at any DPI scale), else 48 px at 100%.
    private var band: CGFloat { TaskbarShelf.band(info: client.displayInfo, contentHeight: contentSize.height) }

    static func band(info: DisplayInfoWire?, contentHeight: CGFloat) -> CGFloat {
        if let t = info?.taskbar, t.edge == "bottom", t.frac > 0, t.frac < 0.5 { return CGFloat(t.frac) }
        let scale = CGFloat(info?.scale ?? 1)
        return min(0.5, 48 * max(scale, 1) / max(contentHeight, 1))
    }

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                shelfButton("square.grid.2x2.fill", "Start") { model.start() }
                shelfButton("rectangle.on.rectangle", "Task view") { model.taskView() }
                shelfButton("menubar.dock.rectangle", "Show desktop") { model.showDesktop() }
                shelfButton("chevron.up", "Tray icons") { model.trayIcons() }
                Spacer()
                Button { model.shelfOpen = false } label: {
                    Image(systemName: "xmark").font(.subheadline.weight(.bold)).frame(width: 44, height: 44)
                }
                .buttonStyle(.plain).foregroundStyle(Pit.ink2)
                .accessibilityLabel("Close taskbar")
            }
            GeometryReader { g in
                let h: CGFloat = 44
                // The strip drawn 44 pt tall keeps its aspect ratio
                // (1920 x 48 px: about 1760 pt wide).
                let w = h * contentSize.width / max(band * contentSize.height, 1)
                ScrollView(.horizontal, showsIndicators: false) {
                    ZStack {
                        if let image {
                            Image(decorative: image, scale: 1).resizable().interpolation(.high)
                        } else {
                            Rectangle().fill(Pit.surface2)
                        }
                    }
                    .frame(width: max(w, g.size.width), height: h)
                    .contentShape(Rectangle())
                    .onTapGesture { p in click(.left, x: p.x / max(w, g.size.width)) }
                    .simultaneousGesture(DragGesture(minimumDistance: 0).onChanged { lastTouch = $0.location })
                    .onLongPressGesture(minimumDuration: 0.45) { click(.right, x: lastTouch.x / max(w, g.size.width)) }
                }
                // Windows 11 centres its taskbar icons.
                .defaultScrollAnchor(.center)
            }
            .frame(height: 44)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        .padding(10)
        .pitGlass(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .onAppear(perform: refresh)
        .onReceive(timer) { _ in refresh() }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Taskbar")
    }

    private func refresh() {
        image = grabber?.crop(CGRect(x: 0, y: 1 - band, width: 1, height: band))
    }

    private func click(_ button: MouseButton, x: CGFloat) {
        let y = 1 - band / 2
        client.sendClick(button, nx: Float(min(max(x, 0), 1)), ny: Float(y))
        if button == .right { Haptics.medium() } else { Haptics.light() }
    }

    private func shelfButton(_ symbol: String, _ label: String, action: @escaping () -> Void) -> some View {
        Button { action(); Haptics.light() } label: {
            Image(systemName: symbol).font(.system(size: 17, weight: .semibold)).foregroundStyle(Pit.ink)
                .frame(width: 44, height: 44)
                .background(Pit.surface3, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

// MARK: - Mini-map

/// Shown while zoomed: the whole monitor with the visible part outlined.
/// Tap to jump there.
struct MiniMap: View {
    @EnvironmentObject var model: ScreenModel
    let grabber: FrameGrabber?
    @State private var thumb: CGImage?
    private let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        let r = model.visibleRect
        if r.width < 0.98 || r.height < 0.98 {
            GeometryReader { g in
                ZStack(alignment: .topLeading) {
                    if let thumb { Image(decorative: thumb, scale: 1).resizable() } else { Color.black }
                    Rectangle()
                        .strokeBorder(Pit.red, lineWidth: 1.5)
                        .frame(width: g.size.width * r.width, height: g.size.height * r.height)
                        .offset(x: g.size.width * r.minX, y: g.size.height * r.minY)
                }
                .contentShape(Rectangle())
                .onTapGesture { p in
                    NotificationCenter.default.post(name: .pitJumpMiniMap,
                                                    object: CGPoint(x: p.x / g.size.width, y: p.y / g.size.height))
                }
            }
            .frame(width: 112, height: 63)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.white.opacity(0.3)))
            .shadow(color: .black.opacity(0.5), radius: 6, y: 3)
            .onAppear { thumb = grabber?.crop(CGRect(x: 0, y: 0, width: 1, height: 1)) }
            .onReceive(timer) { _ in thumb = grabber?.crop(CGRect(x: 0, y: 0, width: 1, height: 1)) }
            .accessibilityLabel("Mini-map")
            .accessibilityHint("Tap to move the zoomed view")
            .transition(.opacity)
        }
    }
}

// MARK: - Reconnect

struct ReconnectCard: View {
    @EnvironmentObject var client: RemoteClient
    @EnvironmentObject var router: PitRouter

    var body: some View {
        VStack(spacing: 14) {
            ProgressView().tint(Pit.amber).scaleEffect(1.2)
            Text("Reconnecting").font(.pitHeadline).foregroundStyle(Pit.ink)
            Text("Input is paused, nothing is queued. The Wall keeps the last status.")
                .font(.pitFootnote).foregroundStyle(Pit.ink2).multilineTextAlignment(.center)
            HStack(spacing: 10) {
                Button { client.retryNow() } label: { Text("Retry now").frame(maxWidth: .infinity, minHeight: 48) }
                    .buttonStyle(RedButtonStyle())
                Button { router.tab = .wall } label: {
                    Text("Panel only").font(.pitTitle).frame(maxWidth: .infinity, minHeight: 48)
                }
                .buttonStyle(PressStyle())
            }
            Button("Disconnect") { client.disconnect() }
                .font(.pitTitle).foregroundStyle(Pit.ink2).frame(minHeight: 44)
        }
        .padding(20)
        .frame(maxWidth: 360)
        .pitGlass(RoundedRectangle(cornerRadius: 28, style: .continuous))
        .padding(24)
    }
}

// MARK: - Tray

struct TraySheet: View {
    @EnvironmentObject var client: RemoteClient
    @EnvironmentObject var model: ScreenModel
    @EnvironmentObject var router: PitRouter
    @Environment(\.hostCaps) private var caps
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                SectionHeader(title: "Keys")
                HStack(spacing: 10) {
                    trayTile("keyboard", model.stripOnly ? "Hide key strip" : "Key strip") { model.stripOnly.toggle(); dismiss() }
                    if caps.isWindows {
                        trayTile("menubar.dock.rectangle", "Taskbar") { model.shelfOpen = true; dismiss() }
                        trayTile("lock.shield", "Ctrl+Alt+Del") { model.ctrlAltDel(); dismiss() }
                    } else {
                        trayTile("magnifyingglass", "Spotlight") { model.spotlight(); dismiss() }
                        trayTile("rectangle.3.group", "Mission Control") { model.missionControl(); dismiss() }
                    }
                }
                SectionHeader(title: "Go to")
                HStack(spacing: 10) {
                    trayTile("square.grid.2x2", "Wall") { dismiss(); router.tab = .wall }
                    if caps.shows(.sessions) {
                        trayTile("square.stack.3d.up", "Sessions") { dismiss(); router.tab = .sessions }
                    }
                    if caps.shows(.actions) {
                        trayTile("bolt", "Actions") { dismiss(); router.tab = .actions }
                    }
                    if caps.shows(.files) {
                        trayTile("folder", "Files") { dismiss(); router.tab = .files }
                    }
                }
                SectionHeader(title: "Display")
                VStack(spacing: 10) {
                    if client.displays.count > 1 {
                        HStack(spacing: 8) {
                            ForEach(Array(client.displays.enumerated()), id: \.offset) { i, _ in
                                Button { client.selectDisplay(i) } label: {
                                    Text("Monitor \(i + 1)").font(.pitTitle).frame(maxWidth: .infinity, minHeight: 44)
                                }
                                .buttonStyle(PressStyle(fill: client.currentDisplay == i ? Pit.redWash : Pit.surface2,
                                                        foreground: client.currentDisplay == i ? Pit.redInk : Pit.ink))
                            }
                        }
                    }
                    PitSegmented(options: InputMode.allCases.map { ($0, $0.title) }, selection: $model.inputMode)
                    PitSegmented(options: [(Viewport.Fit.fill, "Fill height"), (Viewport.Fit.fit, "Fit whole screen")],
                                 selection: $model.fit)
                    if caps.upright {
                    Toggle(isOn: $model.upright) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Upright").font(.pitTitle).foregroundStyle(Pit.ink)
                            Text("The PC resizes the focused Windows Terminal to phone shape.")
                                .font(.pitFootnote).foregroundStyle(Pit.ink2)
                        }
                    }
                    .tint(Pit.red)
                    .padding(14).pitCard()
                    }
                }
                SectionHeader(title: "Status")
                HStack(spacing: 16) {
                    stat("FPS", "\(client.framesPerSecond)")
                    stat("Round trip", client.rttMs.map { "\($0) ms" } ?? "–")
                    stat("Data", String(format: "%.1f Mb/s", client.rxMbps))
                }
                .padding(14).pitCard()
                Button(role: .destructive) { dismiss(); client.disconnect() } label: {
                    Text("Disconnect").font(.pitTitle).foregroundStyle(Pit.redInk).frame(maxWidth: .infinity, minHeight: 48)
                }
                .buttonStyle(PressStyle())
            }
            .padding(20)
        }
        .presentationDetents([.medium, .large])
        .presentationBackground(Pit.surface1)
    }

    private func trayTile(_ symbol: String, _ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 8) {
                Image(systemName: symbol).font(.title3)
                Text(title).font(.pitCaption).lineLimit(1).minimumScaleFactor(0.8)
            }
            .foregroundStyle(Pit.ink)
            .frame(maxWidth: .infinity, minHeight: 76)
        }
        .buttonStyle(PressStyle(fill: Pit.surface2, radius: 16))
    }

    private func stat(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.pitCaption).foregroundStyle(Pit.ink3)
            Text(value).font(.pitMono).foregroundStyle(Pit.ink)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
