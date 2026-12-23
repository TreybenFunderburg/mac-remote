import SwiftUI
import UIKit
import AVFoundation

/// The PC picture and every touch on it (DESIGN.md section 7). Raw touches go
/// through SurfaceGestureEngine; this view turns its events into input for
/// the PC, moves the picture (Fit / Fill / zoom / follow the cursor), draws
/// the local cursor at 120 Hz, and shows the magnifier.
final class RemoteSurfaceView: UIView {
    // Wiring (set by the representable).
    weak var client: RemoteClient?
    weak var model: ScreenModel?
    var grabber: FrameGrabber?

    var videoLayer: CALayer? {
        didSet {
            guard videoLayer !== oldValue else { return }
            oldValue?.removeFromSuperlayer()
            if let videoLayer { pictureLayer.addSublayer(videoLayer) }
            setNeedsLayout()
        }
    }

    var contentSize: CGSize = CGSize(width: 1920, height: 1080) {
        didSet { if contentSize != oldValue { viewport.contentSize = contentSize; viewport.clamp(); layoutPicture() } }
    }
    var inputMode: InputMode = .pointer
    var fit: Viewport.Fit = .fill {
        didSet {
            guard fit != oldValue else { return }
            viewport.fit = fit
            viewport.zoom = 1
            viewport.follow(cursor)
            layoutPicture()
        }
    }
    /// Reconnecting: input paused, nothing queued.
    var inputPaused = false {
        didSet { if inputPaused && !oldValue { engine.cancelAll(); hideMagnifier() } }
    }
    /// Points at the bottom covered by the keyboard and key strip; the
    /// picture can pan up so the cursor line stays above them.
    var occludedBottom: CGFloat = 0 {
        didSet {
            guard occludedBottom != oldValue else { return }
            viewport.occludedBottom = occludedBottom
            viewport.clamp()
            viewport.follow(cursor)
            layoutPicture()
        }
    }

    private(set) var viewport = Viewport(viewSize: .zero, contentSize: CGSize(width: 1920, height: 1080))
    private let engine = SurfaceGestureEngine()
    private let pictureLayer = CALayer()
    private let cursorLayer = CAShapeLayer()
    private let holdRing = CAShapeLayer()
    private let loupe = LoupeView()
    private var displayLink: CADisplayLink?
    private var touchIDs: [ObjectIdentifier: Int] = [:]
    private var nextTouchID = 0
    /// Where the PC cursor is, normalized; host reports correct it.
    private(set) var cursor = CGPoint(x: 0.5, y: 0.5)
    private var lastFinger: CGPoint?
    private var altHeld = false
    private let keys = HardwareKeyRouter()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        isMultipleTouchEnabled = true
        clipsToBounds = true
        layer.addSublayer(pictureLayer)
        pictureLayer.masksToBounds = false

        cursorLayer.path = Self.arrowPath()
        cursorLayer.fillColor = UIColor.white.cgColor
        cursorLayer.strokeColor = UIColor.black.cgColor
        cursorLayer.lineWidth = 1.2
        cursorLayer.shadowColor = UIColor.black.cgColor
        cursorLayer.shadowOpacity = 0.5
        cursorLayer.shadowRadius = 2
        cursorLayer.shadowOffset = CGSize(width: 0, height: 1)
        cursorLayer.actions = ["position": NSNull()]
        layer.addSublayer(cursorLayer)

        holdRing.fillColor = UIColor.clear.cgColor
        holdRing.strokeColor = UIColor(Pit.red).cgColor
        holdRing.lineWidth = 3
        holdRing.strokeEnd = 0
        holdRing.isHidden = true
        layer.addSublayer(holdRing)

        loupe.isHidden = true
        addSubview(loupe)

        engine.emit = { [weak self] e in self?.handle(e) }
        engine.config.fourFingerDesktops = UIDevice.current.userInterfaceIdiom == .phone
        configureKeys()
        isAccessibilityElement = true
        accessibilityLabel = "PC screen"
        accessibilityTraits = .allowsDirectInteraction
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    deinit { displayLink?.invalidate() }

    // MARK: Layout

    override func layoutSubviews() {
        super.layoutSubviews()
        if viewport.viewSize != bounds.size {
            viewport.viewSize = bounds.size
            viewport.clamp()
            viewport.follow(cursor)
        }
        layoutPicture()
    }

    /// Picture placement: bounds at zoom 1 plus a scale transform, so a pan
    /// or zoom is a transform change, never a re-layout of the video layer.
    private func layoutPicture() {
        guard let videoLayer, viewport.isValid else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        videoLayer.transform = CATransform3DIdentity
        videoLayer.anchorPoint = .zero
        let base = viewport.baseScale
        videoLayer.bounds = CGRect(x: 0, y: 0, width: contentSize.width * base, height: contentSize.height * base)
        videoLayer.position = viewport.origin
        videoLayer.transform = CATransform3DMakeScale(viewport.zoom, viewport.zoom, 1)
        placeCursor()
        CATransaction.commit()
        let visible = viewport.visibleRect
        if model?.visibleRect != visible {
            DispatchQueue.main.async { [weak self] in self?.model?.visibleRect = visible }
        }
    }

    private func placeCursor() {
        let p = viewport.viewPoint(cursor)
        cursorLayer.position = p
        let s = max(0.8, min(1.4, viewport.scale / 0.78))
        cursorLayer.setAffineTransform(CGAffineTransform(scaleX: s, y: s))
    }

    func resetZoom() {
        viewport.zoom = 1
        viewport.follow(cursor)
        layoutPicture()
    }

    func jump(to n: CGPoint) {
        viewport.center = n
        viewport.clamp()
        layoutPicture()
    }

    /// The host moved the cursor (cursorPos). Corrected toward it smoothly by
    /// the display link; jumps when far.
    func hostCursor(_ p: CGPoint) {
        cursor = p
        if inputMode == .pointer || !engine.isMagnifierOpen { viewport.follow(p) }
        layoutPicture()
    }

    // MARK: Touches

    private func id(for t: UITouch) -> Int {
        if let id = touchIDs[ObjectIdentifier(t)] { return id }
        nextTouchID += 1
        touchIDs[ObjectIdentifier(t)] = nextTouchID
        return nextTouchID
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard !inputPaused else { return }
        if !isFirstResponder, model?.keyboardUp != true { becomeFirstResponder() }
        startDisplayLink()
        for t in touches {
            let p = t.location(in: self)
            lastFinger = p
            engine.began(id(for: t), at: p, time: t.timestamp)
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard !inputPaused else { return }
        for t in touches {
            let p = t.location(in: self)
            lastFinger = p
            // Sliding off the picture cancels the magnifier.
            if engine.isMagnifierOpen && !bounds.insetBy(dx: -8, dy: -8).contains(p) {
                engine.cancelAll()
                touchIDs.removeAll()
                return
            }
            engine.moved(id(for: t), at: p, time: t.timestamp)
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        for t in touches {
            engine.ended(id(for: t), at: t.location(in: self), time: t.timestamp)
            touchIDs.removeValue(forKey: ObjectIdentifier(t))
        }
        if engine.touchCount == 0 { lastFinger = nil }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        engine.cancelAll()
        touchIDs.removeAll()
        lastFinger = nil
    }

    // MARK: Display link (timers, 120 Hz while a finger is down)

    private func startDisplayLink() {
        guard displayLink == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(frame(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    @objc private func frame(_ link: CADisplayLink) {
        engine.tick(time: ProcessInfo.processInfo.systemUptime)
        edgePan(dt: link.targetTimestamp - link.timestamp)
        if engine.isMagnifierOpen { refreshLoupe() }
        if engine.touchCount == 0 && !engine.isMagnifierOpen && !engine.hasPendingTimer {
            link.invalidate()
            displayLink = nil
        }
    }

    /// Within 28 pt of a side edge (Touch drags and magnifier drags) the
    /// picture pans at up to 600 pt/s, so drags can cross monitors. The
    /// bottom edge never pans.
    private func edgePan(dt: CFTimeInterval) {
        guard let f = lastFinger, engine.touchCount == 1, inputMode == .touch || engine.isMagnifierOpen else { return }
        let band: CGFloat = 28
        var dx: CGFloat = 0
        if f.x < band { dx = (band - f.x) / band } else if f.x > bounds.width - band { dx = -(f.x - (bounds.width - band)) / band }
        var dy: CGFloat = 0
        if f.y < band { dy = (band - f.y) / band }
        guard dx != 0 || dy != 0 else { return }
        let speed: CGFloat = 600 * CGFloat(max(dt, 1.0 / 120))
        viewport.pan(by: CGPoint(x: dx * speed, y: dy * speed))
        if inputMode == .touch && !engine.isMagnifierOpen {
            cursor = viewport.normalized(f)
            client?.sendMouseMove(nx: Float(cursor.x), ny: Float(cursor.y))
        }
        layoutPicture()
    }

    // MARK: Events -> PC

    /// v_out = v * (0.9 + 1.6 * clamp(v / 900 pt/s, 0, 1)), in points, then
    /// to PC pixels at the current scale (DESIGN.md section 7, Pointer).
    private var lastMoveTime = CACurrentMediaTime()
    private func accelerated(_ d: CGPoint) -> CGPoint {
        let now = CACurrentMediaTime()
        let dt = max(now - lastMoveTime, 1.0 / 240)
        lastMoveTime = now
        let v = hypot(d.x, d.y) / CGFloat(dt)
        let gain = 0.9 + 1.6 * min(max(v / 900, 0), 1)
        return CGPoint(x: d.x * gain, y: d.y * gain)
    }

    private func moveCursor(byPoints d: CGPoint) {
        let s = max(viewport.scale, 0.01)
        let px = CGPoint(x: d.x / s, y: d.y / s)
        client?.sendMouseMoveRelative(dx: Float(px.x), dy: Float(px.y))
        cursor.x = min(max(cursor.x + px.x / contentSize.width, 0), 1)
        cursor.y = min(max(cursor.y + px.y / contentSize.height, 0), 1)
        viewport.follow(cursor)
        layoutPicture()
    }

    private func moveCursor(to viewPoint: CGPoint) {
        cursor = viewport.normalized(viewPoint)
        client?.sendMouseMove(nx: Float(cursor.x), ny: Float(cursor.y))
        layoutPicture()
    }

    /// Taps in the bottom 24 pt of the picture open the taskbar shelf in
    /// Touch mode (the 48 px taskbar is only 18-37 pt tall on the phone).
    private func inShelfBand(_ p: CGPoint) -> Bool {
        guard inputMode == .touch, !Pit.isPad else { return false }
        let bottom = viewport.contentRect.maxY
        return bottom <= bounds.height + 1 && p.y >= bottom - 24 && p.y <= bottom
    }

    private func handle(_ e: SurfaceEvent) {
        guard let client else { return }
        switch e {
        case .drag(let delta, let at):
            if inputMode == .pointer { moveCursor(byPoints: accelerated(delta)) } else { moveCursor(to: at) }
        case .tap(let at, let count):
            if inputMode == .pointer {
                client.sendClickAtCursor(.left)
            } else if count == 1, inShelfBand(at) {
                model?.shelfOpen = true
                Haptics.light()
            } else {
                cursor = viewport.normalized(at)
                client.sendClick(.left, nx: Float(cursor.x), ny: Float(cursor.y))
                layoutPicture()
            }
        case .rightClick(let at):
            if inputMode == .touch && !engine.isMagnifierOpen {
                cursor = viewport.normalized(at)
                client.sendClick(.right, nx: Float(cursor.x), ny: Float(cursor.y))
                layoutPicture()
            } else {
                client.sendClickAtCursor(.right)
            }
            Haptics.light()
        case .scroll(let dx, let dy, let phase):
            client.sendScrollPhased(dx: Float(dx), dy: Float(dy), phase: phase)
        case .pinch(let scale, let center, let pan):
            viewport.zoom(by: scale, around: center)
            viewport.pan(by: pan)
            layoutPicture()
        case .toggleFitFill:
            model?.toggleFit()
        case .toggleChrome:
            withAnimation(Motion.std) { model?.chromeHidden.toggle() }
        case .altTabBegin(let forward):
            altHeld = true
            client.sendKeyEvent(down: true, keyCode: WinModifier.alt.keyCode)
            client.sendKey(keyCode: KeyMap.tab, modifiers: forward ? 4 : 6)
            Haptics.selection()
        case .altTabStep(let forward):
            client.sendKey(keyCode: KeyMap.tab, modifiers: forward ? 4 : 6)
            Haptics.selection()
        case .altTabEnd:
            if altHeld { client.sendKeyEvent(down: false, keyCode: WinModifier.alt.keyCode) }
            altHeld = false
        case .taskView:
            model?.taskView(); Haptics.light()
        case .showDesktop:
            model?.showDesktop(); Haptics.light()
        case .switchDesktop(let next):
            model?.switchDesktop(next: next); Haptics.light()
        case .magnifierBegin(let at):
            if inputMode == .touch { moveCursor(to: CGPoint(x: at.x, y: at.y - 40)) }
            showMagnifier(finger: at)
        case .magnifierMove(let delta, let at):
            // Slow cursor: 0.35x of the finger.
            moveCursor(byPoints: CGPoint(x: delta.x * 0.35, y: delta.y * 0.35))
            loupe.finger = at
            placeLoupe()
        case .magnifierButtonDown:
            client.sendButtonAtCursor(.left, down: true)
            loupe.buttonDown = true
            holdRing.strokeEnd = 1
            holdRing.strokeColor = UIColor(Pit.red).cgColor
            Haptics.medium()
        case .magnifierEnd(let result):
            switch result {
            case .click: client.sendClickAtCursor(.left)
            case .drop: client.sendButtonAtCursor(.left, down: false); Haptics.light()
            case .rightClicked, .cancelled: break
            }
            hideMagnifier()
        }
    }

    // MARK: Magnifier

    private func showMagnifier(finger: CGPoint) {
        Haptics.light()
        loupe.finger = finger
        loupe.buttonDown = false
        loupe.isHidden = false
        model?.magnifierOpen = true
        placeLoupe()
        refreshLoupe()
        holdRing.isHidden = false
        holdRing.strokeEnd = 0
        holdRing.strokeColor = UIColor.white.withAlphaComponent(0.8).cgColor
        let reduceMotion = UIAccessibility.isReduceMotionEnabled
        loupe.alpha = 0
        loupe.transform = reduceMotion ? .identity : CGAffineTransform(scaleX: 0.6, y: 0.6)
        UIView.animate(withDuration: 0.28, delay: 0, usingSpringWithDamping: 0.86, initialSpringVelocity: 0) {
            self.loupe.alpha = 1
            self.loupe.transform = .identity
        }
        // The 76 pt ring fills during the 0.6 s hold toward a drag.
        CATransaction.begin()
        let a = CABasicAnimation(keyPath: "strokeEnd")
        a.fromValue = 0; a.toValue = 1; a.duration = engine.config.dragHold
        holdRing.add(a, forKey: "fill")
        CATransaction.commit()
    }

    private func hideMagnifier() {
        holdRing.removeAllAnimations()
        holdRing.isHidden = true
        model?.magnifierOpen = false
        UIView.animate(withDuration: 0.15, delay: 0, options: .curveEaseIn) {
            self.loupe.alpha = 0
        } completion: { _ in
            self.loupe.isHidden = true
        }
    }

    /// 132 pt circle 96 pt above the finger; below it near the top; slid
    /// inward near the sides. Never under the finger.
    private func placeLoupe() {
        let d: CGFloat = 132
        let f = loupe.finger
        var c = CGPoint(x: f.x, y: f.y - 96 - d / 2)
        if f.y < 160 + safeAreaInsets.top { c.y = f.y + 96 + d / 2 }
        c.x = min(max(c.x, d / 2 + 12), bounds.width - d / 2 - 12)
        loupe.frame = CGRect(x: c.x - d / 2, y: c.y - d / 2, width: d, height: d)
        let ring = UIBezierPath(arcCenter: f, radius: 38, startAngle: -.pi / 2, endAngle: 1.5 * .pi, clockwise: true)
        holdRing.path = ring.cgPath
    }

    /// The loupe shows the live frame at 2.75x the current picture scale,
    /// centred on the cursor tip.
    private func refreshLoupe() {
        guard let grabber else { return }
        let mag: CGFloat = 2.75
        let pxAcross = 132 / (viewport.scale * mag)
        let w = pxAcross / contentSize.width, h = pxAcross / contentSize.height
        let r = CGRect(x: cursor.x - w / 2, y: cursor.y - h / 2, width: w, height: h)
        loupe.image = grabber.crop(r)
    }

    // MARK: Hardware keyboard

    override var canBecomeFirstResponder: Bool { true }

    private func configureKeys() {
        keys.sendKey = { [weak self] down, code, mods in self?.client?.sendKeyEvent(down: down, keyCode: code, modifiers: mods) }
        keys.extraBits = { [weak self] in self?.model?.stripBits ?? 0 }
        keys.consumeExtra = { [weak self] in self?.model?.consumeOneShots() }
        keys.onHardwareKeyboard = { [weak self] in
            guard let model = self?.model, !model.hardwareKeyboard else { return }
            model.hardwareKeyboard = true
        }
        keys.onShortcut = { [weak self] s in
            NotificationCenter.default.post(name: .pitShortcut, object: s.rawValue)
            if s == .fitFill { self?.model?.toggleFit() }
            if s == .keys { self?.model?.stripOnly.toggle() }
        }
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let rest = keys.began(presses)
        if !rest.isEmpty { super.pressesBegan(rest, with: event) }
    }

    override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let rest = keys.ended(presses)
        if !rest.isEmpty { super.pressesEnded(rest, with: event) }
    }

    override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        keys.releaseAll()
        super.pressesCancelled(presses, with: event)
    }

    override func resignFirstResponder() -> Bool {
        keys.releaseAll()
        return super.resignFirstResponder()
    }

    // MARK: Drawing

    /// The Windows arrow, tip at (0, 0).
    static func arrowPath() -> CGPath {
        let p = UIBezierPath()
        p.move(to: .zero)
        p.addLine(to: CGPoint(x: 0, y: 17))
        p.addLine(to: CGPoint(x: 4.2, y: 13))
        p.addLine(to: CGPoint(x: 7.2, y: 19.5))
        p.addLine(to: CGPoint(x: 9.8, y: 18.3))
        p.addLine(to: CGPoint(x: 6.9, y: 12))
        p.addLine(to: CGPoint(x: 12.2, y: 12))
        p.close()
        return p.cgPath
    }
}

extension Notification.Name {
    /// A Ctrl+Option+Cmd app shortcut; object is the AppShortcut raw value.
    static let pitShortcut = Notification.Name("pitShortcut")
}

/// 132 pt circle with a white ring, a dark outer ring and a red crosshair
/// with a centre gap.
final class LoupeView: UIView {
    var finger: CGPoint = .zero
    var buttonDown = false { didSet { setNeedsDisplay() } }
    var image: CGImage? { didSet { imageLayer.contents = image } }
    private let imageLayer = CALayer()

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .black
        layer.masksToBounds = false
        imageLayer.contentsGravity = .resizeAspectFill
        imageLayer.magnificationFilter = .linear
        imageLayer.masksToBounds = true
        layer.addSublayer(imageLayer)
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.6
        layer.shadowRadius = 12
        layer.shadowOffset = CGSize(width: 0, height: 8)
        isOpaque = false
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func layoutSubviews() {
        super.layoutSubviews()
        imageLayer.frame = bounds
        imageLayer.cornerRadius = bounds.width / 2
        layer.cornerRadius = bounds.width / 2
        setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        guard let g = UIGraphicsGetCurrentContext() else { return }
        let b = bounds
        let c = CGPoint(x: b.midX, y: b.midY)
        // Crosshair with a 30% centre gap, red with a white keyline.
        let len = b.width * 0.22, gap = b.width * 0.07
        for (dx, dy) in [(1, 0), (-1, 0), (0, 1), (0, -1)] as [(CGFloat, CGFloat)] {
            let a = CGPoint(x: c.x + dx * gap, y: c.y + dy * gap)
            let z = CGPoint(x: c.x + dx * (gap + len), y: c.y + dy * (gap + len))
            g.setStrokeColor(UIColor.white.cgColor); g.setLineWidth(3.5)
            g.move(to: a); g.addLine(to: z); g.strokePath()
            g.setStrokeColor(UIColor(Pit.red).cgColor); g.setLineWidth(1.5)
            g.move(to: a); g.addLine(to: z); g.strokePath()
        }
        g.setStrokeColor(UIColor.black.withAlphaComponent(0.7).cgColor)
        g.setLineWidth(5)
        g.strokeEllipse(in: b.insetBy(dx: 2.5, dy: 2.5))
        g.setStrokeColor((buttonDown ? UIColor(Pit.red) : UIColor.white).cgColor)
        g.setLineWidth(3)
        g.strokeEllipse(in: b.insetBy(dx: 4, dy: 4))
    }
}

// MARK: - SwiftUI bridge

struct RemoteSurface: UIViewRepresentable {
    let client: RemoteClient
    @ObservedObject var model: ScreenModel
    let layer: CALayer
    let grabber: FrameGrabber?
    let contentSize: CGSize
    let paused: Bool
    var occludedBottom: CGFloat = 0

    func makeUIView(context: Context) -> RemoteSurfaceView {
        let v = RemoteSurfaceView()
        v.client = client
        v.model = model
        v.grabber = grabber
        v.videoLayer = layer
        v.contentSize = contentSize
        client.onCursor = { [weak v] p in v?.hostCursor(p) }
        context.coordinator.view = v
        context.coordinator.observe(model)
        // First responder for hardware keyboards (forwarded to the PC).
        DispatchQueue.main.async { if !model.keyboardUp { _ = v.becomeFirstResponder() } }
        return v
    }

    func updateUIView(_ v: RemoteSurfaceView, context: Context) {
        v.client = client
        v.model = model
        v.grabber = grabber
        v.videoLayer = layer
        v.contentSize = contentSize
        v.inputMode = model.inputMode
        v.fit = model.fit
        v.inputPaused = paused
        v.occludedBottom = occludedBottom
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    @MainActor
    final class Coordinator {
        weak var view: RemoteSurfaceView?
        private var resetToken = 0
        private var token: NSObjectProtocol?

        func observe(_ model: ScreenModel) {
            token = NotificationCenter.default.addObserver(forName: .pitJumpMiniMap, object: nil, queue: .main) { [weak self] n in
                guard let p = n.object as? CGPoint else { return }
                MainActor.assumeIsolated { self?.view?.jump(to: p) }
            }
        }

        deinit { if let token { NotificationCenter.default.removeObserver(token) } }
    }
}

extension Notification.Name {
    /// Tap on the mini-map: object is the normalized CGPoint to centre on.
    static let pitJumpMiniMap = Notification.Name("pitJumpMiniMap")
}
