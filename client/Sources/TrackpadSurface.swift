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
    /// Trackpad-overlay mode: the pad is laid over the picture, so it draws nothing.
    var transparent = false
    /// When set, a pinch zooms this device's view instead of the host's app
    /// (trackpad-overlay mode, where small targets need a closer look).
    var localZoom: ((Float) -> Void)? = nil

    func makeUIView(context: Context) -> TrackpadView {
        let view = TrackpadView()
        if transparent { view.backgroundColor = .clear }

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
        if let localZoom {
            view.onZoom = localZoom
        } else {
            view.onZoom = { delta in
                client.sendScrollPhased(dx: 0, dy: delta * 1.2, phase: 2, modifiers: 1)
            }
        }

        // Per host OS: Control+arrows on a Mac; Win+Ctrl+arrows, Win+Tab and
        // Win+D on Windows (RemoteClient.sendSwipe).
        view.onSwipe = { _, direction in
            client.sendSwipe(direction)
        }

        return view
    }

    func updateUIView(_ view: TrackpadView, context: Context) {}
}
