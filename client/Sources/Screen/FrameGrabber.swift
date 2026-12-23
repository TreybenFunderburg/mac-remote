import AVFoundation
import CoreImage
import UIKit

/// Pictures of the current frame for the loupe and the taskbar shelf. The
/// video layer can only sit in one place, so the loupe draws a crop of the
/// frame the renderer is showing instead.
@MainActor
protocol FrameGrabber: AnyObject {
    /// A crop of the frame on screen; `rect` is normalized (0...1, top-left origin).
    func crop(_ rect: CGRect) -> CGImage?
}

@MainActor
final class LiveFrameGrabber: FrameGrabber {
    let layer: AVSampleBufferDisplayLayer
    private let context = CIContext(options: [.cacheIntermediates: false])

    init(layer: AVSampleBufferDisplayLayer) { self.layer = layer }

    func crop(_ rect: CGRect) -> CGImage? {
        guard let buffer = layer.sampleBufferRenderer.displayedPixelBuffer() else { return nil }
        let image = CIImage(cvPixelBuffer: buffer)
        let w = image.extent.width, h = image.extent.height
        // Core Image's origin is bottom-left.
        let r = CGRect(x: rect.minX * w, y: (1 - rect.maxY) * h, width: rect.width * w, height: rect.height * h)
            .integral.intersection(image.extent)
        guard !r.isEmpty else { return nil }
        return context.createCGImage(image.cropped(to: r), from: r)
    }
}

/// A still picture standing in for the PC (DEBUG previews and screenshots).
@MainActor
final class StillFrameGrabber: FrameGrabber {
    let image: CGImage
    init(image: CGImage) { self.image = image }

    func crop(_ rect: CGRect) -> CGImage? {
        let w = CGFloat(image.width), h = CGFloat(image.height)
        let r = CGRect(x: rect.minX * w, y: rect.minY * h, width: rect.width * w, height: rect.height * h).integral
        return image.cropping(to: r)
    }
}

#if DEBUG
/// A fake Windows desktop drawn in code: a terminal window with a made-up
/// Claude session and a taskbar. Never a picture of a real screen.
enum MockDesktop {
    static let size = CGSize(width: 1920, height: 1080)

    static let image: CGImage = {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let r = UIGraphicsImageRenderer(size: size, format: format)
        let img = r.image { ctx in
            let g = ctx.cgContext
            // Wallpaper.
            let colors = [UIColor(red: 0.05, green: 0.09, blue: 0.20, alpha: 1).cgColor,
                          UIColor(red: 0.10, green: 0.20, blue: 0.42, alpha: 1).cgColor] as CFArray
            let grad = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1])!
            g.drawLinearGradient(grad, start: .zero, end: CGPoint(x: 1920, y: 1080), options: [])
            // Terminal window (left 1100 px, the part a portrait phone shows).
            let win = CGRect(x: 40, y: 30, width: 1180, height: 990)
            UIColor(white: 0.07, alpha: 1).setFill()
            UIBezierPath(roundedRect: win, cornerRadius: 10).fill()
            UIColor(white: 0.13, alpha: 1).setFill()
            UIBezierPath(roundedRect: CGRect(x: win.minX, y: win.minY, width: win.width, height: 44), cornerRadius: 10).fill()
            let tabFont = UIFont.systemFont(ofSize: 16, weight: .medium)
            for (i, name) in ["api-refactor", "ios-build", "docs-sweep"].enumerated() {
                let x = win.minX + 16 + CGFloat(i) * 200
                if i == 0 {
                    UIColor(white: 0.07, alpha: 1).setFill()
                    UIBezierPath(roundedRect: CGRect(x: x - 8, y: win.minY + 6, width: 190, height: 38), cornerRadius: 6).fill()
                }
                (("✳ " + name) as NSString).draw(at: CGPoint(x: x, y: win.minY + 13),
                    withAttributes: [.font: tabFont, .foregroundColor: UIColor(white: i == 0 ? 0.95 : 0.6, alpha: 1)])
            }
            let mono = UIFont.monospacedSystemFont(ofSize: 22, weight: .regular)
            let lines: [(String, UIColor)] = [
                ("✳ Claude Code   ~/dev/demo-app", UIColor(red: 0.85, green: 0.47, blue: 0.34, alpha: 1)),
                ("", .white),
                ("> Fix the flaky date test in billing, then run the billing suite.", UIColor(white: 0.85, alpha: 1)),
                ("", .white),
                ("● I'll start with the test that fails near midnight.", UIColor(white: 0.9, alpha: 1)),
                ("", .white),
                ("● Read(src/billing/dates.test.ts)", UIColor(red: 0.4, green: 0.85, blue: 0.5, alpha: 1)),
                ("  ⎿ Read 142 lines", UIColor(white: 0.55, alpha: 1)),
                ("", .white),
                ("● Update(src/billing/dates.test.ts)", UIColor(red: 0.4, green: 0.85, blue: 0.5, alpha: 1)),
                ("  ⎿ Updated with 6 additions and 2 removals", UIColor(white: 0.55, alpha: 1)),
                ("   14 + beforeEach(() => vi.setSystemTime(\"2026-01-15T23:30Z\"))", UIColor(red: 0.45, green: 0.8, blue: 0.45, alpha: 1)),
                ("   15 + afterEach(() => vi.useRealTimers())", UIColor(red: 0.45, green: 0.8, blue: 0.45, alpha: 1)),
                ("   22 - expect(dueDate(today)).toEqual(new Date(2026, 0, 16))", UIColor(red: 0.9, green: 0.4, blue: 0.4, alpha: 1)),
                ("", .white),
                ("╭──────────────────────────────────────────────╮", UIColor(red: 0.85, green: 0.47, blue: 0.34, alpha: 1)),
                ("│ Bash command                                 │", UIColor(white: 0.9, alpha: 1)),
                ("│   npm test -- billing                        │", UIColor(white: 0.9, alpha: 1)),
                ("│ Do you want to proceed?                      │", UIColor(white: 0.9, alpha: 1)),
                ("│ ❯ 1. Yes                                     │", UIColor(red: 0.5, green: 0.7, blue: 1, alpha: 1)),
                ("│   2. Yes, and don't ask again for npm test   │", UIColor(white: 0.8, alpha: 1)),
                ("│   3. No, and tell Claude what to do (esc)    │", UIColor(white: 0.8, alpha: 1)),
                ("╰──────────────────────────────────────────────╯", UIColor(red: 0.85, green: 0.47, blue: 0.34, alpha: 1)),
            ]
            for (i, l) in lines.enumerated() {
                (l.0 as NSString).draw(at: CGPoint(x: win.minX + 24, y: win.minY + 70 + CGFloat(i) * 36),
                                       withAttributes: [.font: mono, .foregroundColor: l.1])
            }
            // A second window to the right.
            let side = CGRect(x: 1260, y: 120, width: 620, height: 640)
            UIColor(white: 0.96, alpha: 1).setFill()
            UIBezierPath(roundedRect: side, cornerRadius: 10).fill()
            UIColor(white: 0.88, alpha: 1).setFill()
            UIBezierPath(rect: CGRect(x: side.minX, y: side.minY, width: side.width, height: 40)).fill()
            ("Notes" as NSString).draw(at: CGPoint(x: side.minX + 16, y: side.minY + 9),
                                      withAttributes: [.font: UIFont.systemFont(ofSize: 17), .foregroundColor: UIColor.darkGray])
            // Taskbar: 48 px, centred icons, tray on the right.
            UIColor(red: 0.12, green: 0.13, blue: 0.16, alpha: 0.96).setFill()
            UIBezierPath(rect: CGRect(x: 0, y: 1032, width: 1920, height: 48)).fill()
            let iconColors: [UIColor] = [.systemBlue, .systemTeal, .systemOrange, .systemGreen, .systemPurple, .systemRed, .systemYellow]
            for (i, c) in iconColors.enumerated() {
                c.setFill()
                UIBezierPath(roundedRect: CGRect(x: 780 + CGFloat(i) * 52, y: 1040, width: 32, height: 32), cornerRadius: 7).fill()
            }
            ("12:41 PM" as NSString).draw(at: CGPoint(x: 1800, y: 1046),
                                         withAttributes: [.font: UIFont.systemFont(ofSize: 15), .foregroundColor: UIColor.white])
        }
        return img.cgImage!
    }()

    static let layer: CALayer = {
        let l = CALayer()
        l.contents = image
        l.contentsGravity = .resize
        l.magnificationFilter = .linear
        return l
    }()
}
#endif
