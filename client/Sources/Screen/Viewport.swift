import CoreGraphics
import Foundation

/// How the PC picture sits in the view: Fit shows the whole monitor; Fill
/// uses the full view height (1080 px to 845 pt on an iPhone 13 Pro Max in
/// portrait) and pans sideways to follow the cursor. Fill never crops top or
/// bottom, so in landscape, where the view is wider than the monitor, the
/// whole picture shows (the taskbar included) with bars at the sides.
/// Pinch zooms further, locally. All math is here so it can be tested.
struct Viewport: Equatable {
    enum Fit: String, CaseIterable { case fit, fill }

    var viewSize: CGSize
    /// The PC picture in pixels.
    var contentSize: CGSize
    var fit: Fit = .fill
    /// Extra local zoom on top of Fit/Fill, 1...6.
    var zoom: CGFloat = 1 { didSet { zoom = min(max(zoom, 1), Self.maxZoom) ; clamp() } }
    /// The content point (normalized 0...1) at the centre of the view.
    var center = CGPoint(x: 0.5, y: 0.5)
    /// Points at the bottom hidden by the keyboard and key strip. The picture
    /// may pan up by this much, and `follow` keeps the cursor above it.
    var occludedBottom: CGFloat = 0

    static let maxZoom: CGFloat = 6

    init(viewSize: CGSize, contentSize: CGSize, fit: Fit = .fill) {
        self.viewSize = viewSize
        self.contentSize = contentSize
        self.fit = fit
        clamp()
    }

    var isValid: Bool { viewSize.width > 0 && viewSize.height > 0 && contentSize.width > 0 && contentSize.height > 0 }

    /// Points per PC pixel at zoom 1.
    var baseScale: CGFloat {
        guard isValid else { return 1 }
        let sx = viewSize.width / contentSize.width, sy = viewSize.height / contentSize.height
        return fit == .fit ? min(sx, sy) : sy
    }

    /// Points per PC pixel now.
    var scale: CGFloat { baseScale * zoom }

    var drawnSize: CGSize { CGSize(width: contentSize.width * scale, height: contentSize.height * scale) }

    /// Where the picture's top-left corner is, in view points.
    var origin: CGPoint {
        let d = drawnSize
        return CGPoint(x: viewSize.width / 2 - center.x * d.width,
                       y: viewSize.height / 2 - center.y * d.height)
    }

    /// The picture's rectangle in view points.
    var contentRect: CGRect { CGRect(origin: origin, size: drawnSize) }

    /// A view point as a position on the PC monitor, 0...1 on each axis.
    func normalized(_ p: CGPoint) -> CGPoint {
        let d = drawnSize, o = origin
        guard d.width > 0, d.height > 0 else { return CGPoint(x: 0.5, y: 0.5) }
        return CGPoint(x: min(max((p.x - o.x) / d.width, 0), 1),
                       y: min(max((p.y - o.y) / d.height, 0), 1))
    }

    /// A monitor position (0...1) as a view point.
    func viewPoint(_ n: CGPoint) -> CGPoint {
        let d = drawnSize, o = origin
        return CGPoint(x: o.x + n.x * d.width, y: o.y + n.y * d.height)
    }

    /// Moves the picture by a view-point delta (positive = content moves right).
    mutating func pan(by delta: CGPoint) {
        let d = drawnSize
        guard d.width > 0, d.height > 0 else { return }
        center.x -= delta.x / d.width
        center.y -= delta.y / d.height
        clamp()
    }

    /// Zooms by `factor`, keeping the content under `anchor` (a view point) still.
    mutating func zoom(by factor: CGFloat, around anchor: CGPoint) {
        let before = normalized(anchor)
        zoom = zoom * factor
        let after = viewPoint(before)
        pan(by: CGPoint(x: anchor.x - after.x, y: anchor.y - after.y))
    }

    /// Pans just enough that `n` (a monitor position) sits inside the view
    /// with `margin` (a fraction of the view) on every side. Returns true if
    /// the picture moved.
    @discardableResult
    mutating func follow(_ n: CGPoint, margin: CGFloat = 0.15) -> Bool {
        let p = viewPoint(n)
        let mx = viewSize.width * margin, my = viewSize.height * margin
        var dx: CGFloat = 0, dy: CGFloat = 0
        if p.x < mx { dx = mx - p.x } else if p.x > viewSize.width - mx { dx = viewSize.width - mx - p.x }
        let visibleBottom = viewSize.height - occludedBottom
        if p.y < my { dy = my - p.y } else if p.y > visibleBottom - my { dy = visibleBottom - my - p.y }
        guard dx != 0 || dy != 0 else { return false }
        let before = center
        pan(by: CGPoint(x: dx, y: dy))
        return center != before
    }

    /// Keeps the picture covering the view where it can, and centred on an
    /// axis where it is smaller than the view.
    mutating func clamp() {
        let d = drawnSize
        guard d.width > 0, d.height > 0 else { return }
        func clampAxis(_ c: CGFloat, view: CGFloat, drawn: CGFloat, extra: CGFloat) -> CGFloat {
            // Smaller than the view: centred, but it may rise by `extra`.
            if drawn <= view { return min(max(c, 0.5), 0.5 + extra / drawn) }
            let half = view / 2 / drawn
            // Covering the view; the bottom may rise above the occluded band.
            return min(max(c, half), 1 - half + extra / drawn)
        }
        center.x = clampAxis(center.x, view: viewSize.width, drawn: d.width, extra: 0)
        center.y = clampAxis(center.y, view: viewSize.height, drawn: d.height, extra: occludedBottom)
    }

    /// The visible part of the monitor, normalized (for the mini-map frame).
    var visibleRect: CGRect {
        let a = normalized(.zero), b = normalized(CGPoint(x: viewSize.width, y: viewSize.height))
        return CGRect(x: a.x, y: a.y, width: b.x - a.x, height: b.y - a.y)
    }
}

/// The user's Fit / Fill choice, remembered per device class (iPhone, iPad)
/// and per orientation (portrait, landscape: the window's shape, so a narrow
/// Split View window counts as portrait). With no choice yet the iPad shows
/// the whole PC screen (Fit); the iPhone fills the height (Fill), as before.
struct FitPreference {
    private let defaults: UserDefaults
    let pad: Bool

    init(pad: Bool, defaults: UserDefaults = .standard) {
        self.pad = pad
        self.defaults = defaults
    }

    static func key(pad: Bool, landscape: Bool) -> String {
        "screenFit.\(pad ? "pad" : "phone").\(landscape ? "landscape" : "portrait")"
    }

    static func defaultFit(pad: Bool) -> Viewport.Fit { pad ? .fit : .fill }

    func fit(landscape: Bool) -> Viewport.Fit {
        defaults.string(forKey: Self.key(pad: pad, landscape: landscape)).flatMap(Viewport.Fit.init(rawValue:))
            ?? Self.defaultFit(pad: pad)
    }

    func save(_ fit: Viewport.Fit, landscape: Bool) {
        defaults.set(fit.rawValue, forKey: Self.key(pad: pad, landscape: landscape))
    }
}
