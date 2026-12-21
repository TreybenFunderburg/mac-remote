import Foundation
import ScreenCaptureKit
import CoreImage
import CoreMedia
import CoreVideo

/// Captures the main display with ScreenCaptureKit and emits JPEG frames.
/// Requires Screen Recording permission — SCShareableContent throws without it.
final class ScreenCapturer: NSObject, SCStreamOutput, SCStreamDelegate {

    struct Settings {
        /// Capture resolution ceiling. H.264 makes full resolution affordable,
        /// so this defaults far higher than the old MJPEG path could manage.
        var maxWidth: Int = 1920
        var fps: Int = 30
        /// Target bits per second for the encoder.
        var bitrate: Int = 6_000_000
    }

    let encoder = H264Encoder()

    private var stream: SCStream?
    private let captureQueue = DispatchQueue(label: "macremote.capture", qos: .userInitiated)
    private let lock = NSLock()

    private var _settings = Settings()
    var settings: Settings {
        get { lock.lock(); defer { lock.unlock() }; return _settings }
        set { lock.lock(); _settings = newValue; lock.unlock() }
    }

    /// Native pixel size of the captured display.
    private(set) var displaySize: CGSize = .zero

    var onError: ((String) -> Void)?

    private var lastEmit = CFAbsoluteTimeGetCurrent()

    func start() async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(
            false, onScreenWindowsOnly: true)

        guard let display = content.displays.first else {
            throw NSError(domain: "MacRemote", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "No display found"])
        }

        displaySize = CGSize(width: display.width, height: display.height)

        let s = settings
        let scale = min(1.0, CGFloat(s.maxWidth) / CGFloat(display.width))
        let outW = Int((CGFloat(display.width) * scale).rounded(.down)) & ~1
        let outH = Int((CGFloat(display.height) * scale).rounded(.down)) & ~1

        let config = SCStreamConfiguration()
        config.width = max(outW, 2)
        config.height = max(outH, 2)
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(s.fps, 1)))
        config.queueDepth = 3
        config.showsCursor = true
        config.capturesAudio = false

        // Exclude our own window so the remote view doesn't recurse.
        let filter = SCContentFilter(display: display, excludingWindows: [])

        encoder.prepare(width: config.width, height: config.height,
                        bitrate: s.bitrate, fps: s.fps)

        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen,
                                   sampleHandlerQueue: captureQueue)
        try await stream.startCapture()
        self.stream = stream
    }

    func stop() async {
        if let stream {
            try? await stream.stopCapture()
        }
        stream = nil
        encoder.teardown()
    }

    /// Applies new settings to a live stream. Frame rate is read per-frame, but
    /// resolution is baked into SCStreamConfiguration and the encoder session,
    /// so changing it requires rebuilding both.
    func applySettings(_ new: Settings) async {
        let old = settings
        settings = new
        guard let stream, displaySize.width > 0 else { return }
        guard new.maxWidth != old.maxWidth || new.bitrate != old.bitrate else { return }

        let scale = min(1.0, CGFloat(new.maxWidth) / displaySize.width)
        let outW = Int((displaySize.width * scale).rounded(.down)) & ~1
        let outH = Int((displaySize.height * scale).rounded(.down)) & ~1

        let config = SCStreamConfiguration()
        config.width = max(outW, 2)
        config.height = max(outH, 2)
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(new.fps, 1)))
        config.queueDepth = 3
        config.showsCursor = true
        config.capturesAudio = false

        try? await stream.updateConfiguration(config)

        // The encoder session is bound to a fixed resolution and bitrate, so it
        // has to be rebuilt alongside the stream.
        encoder.prepare(width: config.width, height: config.height,
                        bitrate: new.bitrate, fps: new.fps)
    }

    // MARK: - SCStreamOutput

    func stream(_ stream: SCStream,
                didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid else { return }

        // SCStream marks frames that contain no change; skip them so an idle
        // screen costs no bandwidth.
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(
            sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let statusRaw = attachments.first?[.status] as? Int,
           let status = SCFrameStatus(rawValue: statusRaw),
           status != .complete {
            return
        }

        lock.lock()
        let s = _settings
        lock.unlock()

        // Respect the fps ceiling even if SCStream over-delivers.
        let now = CFAbsoluteTimeGetCurrent()
        let minInterval = 1.0 / Double(max(s.fps, 1))
        guard now - lastEmit >= minInterval * 0.9 else { return }
        lastEmit = now

        guard let pixelBuffer = sampleBuffer.imageBuffer else { return }

        // Hand straight to the hardware encoder. Unlike the old JPEG path there
        // is no in-flight gate here: VideoToolbox pipelines frames internally,
        // and stalling capture on socket-write completion was adding a full
        // round-trip of latency per frame.
        encoder.encode(pixelBuffer)
    }

    // MARK: - SCStreamDelegate

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onError?("Capture stopped: \(error.localizedDescription)")
    }
}
