import UIKit
import SwiftUI

/// Touch mapping:
///   1-finger drag  -> move the Mac cursor (holds the button when drag lock is on)
///   tap            -> left click          double tap -> double click
///   long press     -> right click
///   2-finger drag  -> Mac scroll wheel
///   pinch          -> zoom this view      3-finger drag -> pan while zoomed
///
/// Scrolling is bound to two fingers rather than view-panning because scrolling
/// a web page is far more frequent than panning a zoomed screen.
final class ScreenSurfaceView: UIView {

    /// The decoder's hardware display layer, hosted directly.
    var videoLayer: CALayer? {
        didSet {
            oldValue?.removeFromSuperlayer()
            if let videoLayer { layer.addSublayer(videoLayer) }
            setNeedsLayout()
        }
    }

    /// Native size of the Mac's display, for aspect-fit coordinate mapping.
    var contentSize: CGSize = .zero

    var onMove: ((Float, Float) -> Void)?
    var onClick: ((MouseButton, Float, Float) -> Void)?
    var onDoubleClick: ((Float, Float) -> Void)?
    var onDragBegin: ((Float, Float) -> Void)?
    var onDragEnd: ((Float, Float) -> Void)?
    var onScroll: ((Float, Float) -> Void)?

    var dragLock = false

    private var zoom: CGFloat = 1.0
    private var pan: CGPoint = .zero
    private var dragging = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        installGestures()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func layoutSubviews() {
        super.layoutSubviews()
        applyTransform()
    }

    private func applyTransform() {
        guard let videoLayer else { return }
        // CALayer animates frame changes by default, which turns every zoom
        // step into a lagging ease. Not wanted for a live view.
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // Clear the transform before sizing: setting `frame` on a transformed
        // layer is undefined, and the layer is shared with the laptop-mode view
        // so it may arrive carrying someone else's transform.
        videoLayer.transform = CATransform3DIdentity
        videoLayer.anchorPoint = CGPoint(x: 0.5, y: 0.5)
        videoLayer.bounds = CGRect(origin: .zero, size: bounds.size)
        videoLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
        videoLayer.transform = CATransform3DConcat(
            CATransform3DMakeScale(zoom, zoom, 1),
            CATransform3DMakeTranslation(pan.x, pan.y, 0))
        CATransaction.commit()
    }

    // MARK: - Gestures

    private func installGestures() {
        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap))
        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap))
        doubleTap.numberOfTapsRequired = 2
        tap.require(toFail: doubleTap)

        let longPress = UILongPressGestureRecognizer(
            target: self, action: #selector(handleLongPress))
        longPress.minimumPressDuration = 0.45

        let onePan = UIPanGestureRecognizer(target: self, action: #selector(handleOnePan))
        onePan.minimumNumberOfTouches = 1
        onePan.maximumNumberOfTouches = 1

        let twoPan = UIPanGestureRecognizer(target: self, action: #selector(handleTwoPan))
        twoPan.minimumNumberOfTouches = 2
        twoPan.maximumNumberOfTouches = 2

        let threePan = UIPanGestureRecognizer(target: self, action: #selector(handleThreePan))
        threePan.minimumNumberOfTouches = 3
        threePan.maximumNumberOfTouches = 3

        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch))

        // Let pinch and the 3-finger view-pan cooperate; keep the Mac-facing
        // gestures mutually exclusive so a click never fires mid-scroll.
        pinch.delegate = self
        threePan.delegate = self

        [tap, doubleTap, longPress, onePan, twoPan, threePan, pinch]
            .forEach { addGestureRecognizer($0) }
    }

    /// Normalized 0...1 position within the Mac's screen.
    private func normalized(_ point: CGPoint) -> (Float, Float) {
        let w = bounds.width, h = bounds.height
        guard w > 0, h > 0 else { return (0, 0) }

        // Undo the zoom/pan transform to get a point in untransformed view space.
        let p = CGPoint(x: (point.x - w / 2 - pan.x) / zoom + w / 2,
                        y: (point.y - h / 2 - pan.y) / zoom + h / 2)

        // Video is aspect-fit (.resizeAspect), so the letterbox bars must be
        // subtracted or every tap lands offset on a non-matching aspect ratio.
        guard contentSize.width > 0, contentSize.height > 0 else {
            return (Float(p.x / w), Float(p.y / h))
        }
        let scale = min(w / contentSize.width, h / contentSize.height)
        let drawn = CGSize(width: contentSize.width * scale,
                           height: contentSize.height * scale)
        let originX = (w - drawn.width) / 2, originY = (h - drawn.height) / 2

        let nx = (p.x - originX) / drawn.width
        let ny = (p.y - originY) / drawn.height
        return (Float(min(max(nx, 0), 1)), Float(min(max(ny, 0), 1)))
    }

    @objc private func handleTap(_ g: UITapGestureRecognizer) {
        let (nx, ny) = normalized(g.location(in: self))
        onClick?(.left, nx, ny)
    }

    @objc private func handleDoubleTap(_ g: UITapGestureRecognizer) {
        let (nx, ny) = normalized(g.location(in: self))
        onDoubleClick?(nx, ny)
    }

    @objc private func handleLongPress(_ g: UILongPressGestureRecognizer) {
        guard g.state == .began else { return }
        let (nx, ny) = normalized(g.location(in: self))
        onClick?(.right, nx, ny)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }

    @objc private func handleOnePan(_ g: UIPanGestureRecognizer) {
        let (nx, ny) = normalized(g.location(in: self))
        switch g.state {
        case .began:
            if dragLock { dragging = true; onDragBegin?(nx, ny) }
            onMove?(nx, ny)
        case .changed:
            onMove?(nx, ny)
        case .ended, .cancelled, .failed:
            if dragging { dragging = false; onDragEnd?(nx, ny) }
        default:
            break
        }
    }

    @objc private func handleTwoPan(_ g: UIPanGestureRecognizer) {
        guard g.state == .changed else {
            if g.state == .began { g.setTranslation(.zero, in: self) }
            return
        }
        let t = g.translation(in: self)
        g.setTranslation(.zero, in: self)
        // Natural-direction scrolling, scaled down so a flick isn't a cliff.
        onScroll?(Float(t.x * 0.6), Float(t.y * 0.6))
    }

    @objc private func handleThreePan(_ g: UIPanGestureRecognizer) {
        guard zoom > 1.01 else { return }
        let t = g.translation(in: self)
        g.setTranslation(.zero, in: self)
        pan.x += t.x
        pan.y += t.y
        clampPan()
        applyTransform()
    }

    @objc private func handlePinch(_ g: UIPinchGestureRecognizer) {
        guard g.state == .changed || g.state == .ended else { return }
        zoom = min(max(zoom * g.scale, 1.0), 5.0)
        g.scale = 1.0
        if zoom <= 1.01 { pan = .zero }
        clampPan()
        applyTransform()
    }

    private func clampPan() {
        let maxX = bounds.width * (zoom - 1) / 2
        let maxY = bounds.height * (zoom - 1) / 2
        pan.x = min(max(pan.x, -maxX), maxX)
        pan.y = min(max(pan.y, -maxY), maxY)
    }

    func resetZoom() {
        zoom = 1.0
        pan = .zero
        applyTransform()
    }
}

extension ScreenSurfaceView: UIGestureRecognizerDelegate {
    func gestureRecognizer(
        _ g: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        // Only pinch + 3-finger pan may run together.
        let zoomSet: Set<ObjectIdentifier> = [ObjectIdentifier(g), ObjectIdentifier(other)]
        _ = zoomSet
        return (g is UIPinchGestureRecognizer && other is UIPanGestureRecognizer
                && (other as! UIPanGestureRecognizer).minimumNumberOfTouches == 3)
            || (other is UIPinchGestureRecognizer && g is UIPanGestureRecognizer
                && (g as! UIPanGestureRecognizer).minimumNumberOfTouches == 3)
    }
}

// MARK: - SwiftUI bridge

struct ScreenSurface: UIViewRepresentable {
    let dragLock: Bool
    let contentSize: CGSize
    let client: RemoteClient

    func makeUIView(context: Context) -> ScreenSurfaceView {
        let view = ScreenSurfaceView()
        view.videoLayer = client.decoder.layer
        view.onMove = { nx, ny in client.sendMouseMove(nx: nx, ny: ny) }
        view.onClick = { button, nx, ny in client.sendClick(button, nx: nx, ny: ny) }
        view.onDoubleClick = { nx, ny in
            client.sendClick(.left, nx: nx, ny: ny)
            client.sendClick(.left, nx: nx, ny: ny)
        }
        view.onDragBegin = { nx, ny in client.sendMouseDown(.left, nx: nx, ny: ny) }
        view.onDragEnd = { nx, ny in client.sendMouseUp(.left, nx: nx, ny: ny) }
        view.onScroll = { dx, dy in client.sendScroll(dx: dx, dy: dy) }
        return view
    }

    func updateUIView(_ view: ScreenSurfaceView, context: Context) {
        view.dragLock = dragLock
        view.contentSize = contentSize
    }
}
