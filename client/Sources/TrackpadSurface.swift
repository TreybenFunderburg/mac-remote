import SwiftUI
import UIKit

/// Bridges TrackpadView to SwiftUI and maps its gestures onto what macOS can
/// actually be driven with.
///
/// Important limitation: macOS's native gesture events (NSEvent magnify,
/// rotate, swipe) are not synthesizable — CoreGraphics exposes no public
/// `kCGEventGesture`. So the multi-finger gestures below are delivered as the
/// documented keyboard equivalents, which reproduce the *outcome* (Mission
/// Control opens, spaces switch, the page zooms) but are not literally the same
/// events. Apps that listen for NSEvent gestures specifically — some drawing
/// and CAD tools' rotate — will not respond to those.
struct TrackpadSurface: UIViewRepresentable {
    let client: RemoteClient

    func makeUIView(context: Context) -> TrackpadView {
        let view = TrackpadView()

        view.onMove = { dx, dy in
            client.sendMouseMoveRelative(dx: dx, dy: dy)
        }

        view.onScroll = { dx, dy, phase in
            client.sendScrollPhased(dx: dx, dy: dy, phase: phase)
        }

        view.onClick = { button in
            client.sendClickAtCursor(button)
        }
        view.onButtonDown = { button in
            client.sendButtonAtCursor(button, down: true)
        }
        view.onButtonUp = { button in
            client.sendButtonAtCursor(button, down: false)
        }

        // Pinch -> Cmd+scroll. This is what zooms in Safari, Preview, Maps and
        // most document apps; it is not a true magnify event.
        view.onZoom = { delta in
            client.sendScrollPhased(dx: 0, dy: delta * 1.2, phase: 2, modifiers: 1)
        }

        view.onSwipe = { fingers, direction in
            Self.dispatchSwipe(fingers: fingers, direction: direction, client: client)
        }

        return view
    }

    func updateUIView(_ view: TrackpadView, context: Context) {}

    /// macOS defaults: Control+Arrow drives Spaces, Mission Control and
    /// App Exposé. Three and four finger swipes are mapped alike because macOS
    /// itself treats them as the same commands.
    private static func dispatchSwipe(fingers: Int,
                                      direction: TrackpadView.SwipeDirection,
                                      client: RemoteClient) {
        let control: UInt16 = 8
        switch direction {
        case .left:
            client.sendKey(keyCode: MacKey.right.rawValue, modifiers: control)
        case .right:
            client.sendKey(keyCode: MacKey.left.rawValue, modifiers: control)
        case .up:
            client.sendKey(keyCode: MacKey.up.rawValue, modifiers: control)
        case .down:
            client.sendKey(keyCode: MacKey.down.rawValue, modifiers: control)
        }
    }
}
