import AVFoundation
import CoreGraphics
import CoreMedia
import DejaVuCore
import ScreenCaptureKit

/// Captures a display, a window or an area with ScreenCaptureKit and feeds
/// the frames and sound into the rolling buffer. Call its methods from the
/// main thread.
final class Recorder: NSObject, SCStreamOutput, SCStreamDelegate {
    enum State: Equatable {
        case off
        case starting
        case recording
        case needsPermission
        case failed(String)
    }

    /// Called on the main thread every time `state` changes.
    var onStateChange: ((State) -> Void)?
    private(set) var state: State = .off {
        didSet { if state != oldValue { onStateChange?(state) } }
    }

    private let queue = DispatchQueue(label: "dejaVu.recorder", qos: .userInitiated)
    private let buffer: SegmentBuffer
    private let cacheDirectory: URL
    private var stream: SCStream?
    private var wanted = false
    private var source = CaptureSource.display(0)
    private var settings = CaptureSettings()
    private var attempt = 0
    private var askedForPermission = false

    override init() {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        cacheDirectory = caches.appendingPathComponent("dejaVu", isDirectory: true)
        try? FileManager.default.removeItem(at: cacheDirectory)
        buffer = SegmentBuffer(
            directory: cacheDirectory.appendingPathComponent("buffer", isDirectory: true),
            queue: queue,
            retention: 60
        )
        super.init()
    }

    // MARK: - Control

    func setRetention(seconds: Double) {
        queue.async { self.buffer.retention = seconds }
    }

    /// Starts recording. If it is already recording, it starts again with the
    /// new source and settings, and the buffer is emptied.
    func start(source: CaptureSource, settings: CaptureSettings) {
        wanted = true
        self.source = source
        self.settings = settings
        restart()
    }

    func stop() {
        wanted = false
        attempt += 1
        tearDownStream()
        queue.async { self.buffer.reset() }
        state = .off
    }

    /// Deletes the buffer files. Call when the app quits.
    func cleanUp() {
        stop()
        queue.sync { buffer.reset() }
        try? FileManager.default.removeItem(at: cacheDirectory)
    }

    var bufferedSeconds: Double {
        queue.sync { buffer.bufferedSeconds(now: CMClockGetTime(CMClockGetHostTimeClock())) }
    }

    /// Saves the last `seconds` seconds to `output`. `completion` runs on the main thread.
    func clip(seconds: Double, to output: URL, completion: @escaping (Result<URL, Error>) -> Void) {
        let exportDirectory = cacheDirectory.appendingPathComponent("export-\(UUID().uuidString)", isDirectory: true)
        queue.async { [buffer] in
            let now = CMClockGetTime(CMClockGetHostTimeClock())
            buffer.snapshot(endingAt: now, seconds: seconds, into: exportDirectory) { segments, from, to in
                Task {
                    let result: Result<URL, Error>
                    do {
                        try await ClipExporter.export(segments: segments, from: from, to: to, output: output)
                        result = .success(output)
                    } catch {
                        result = .failure(error)
                    }
                    try? FileManager.default.removeItem(at: exportDirectory)
                    await MainActor.run { completion(result) }
                }
            }
        }
    }

    // MARK: - Stream

    private func restart() {
        attempt += 1
        let thisAttempt = attempt
        tearDownStream()
        guard wanted else { return }

        guard CGPreflightScreenCaptureAccess() else {
            // macOS shows its own permission window the first time this is called.
            if !askedForPermission {
                askedForPermission = true
                CGRequestScreenCaptureAccess()
            }
            state = .needsPermission
            retry(after: 3, attempt: thisAttempt)
            return
        }

        state = .starting
        let source = source
        let settings = settings
        Task { @MainActor in
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                guard thisAttempt == self.attempt else { return }

                let configuration = SCStreamConfiguration()
                let filter: SCContentFilter
                var pointSize: CGSize

                switch source {
                case .window(let id, _):
                    guard let window = content.windows.first(where: { $0.windowID == id }) else {
                        self.state = .failed("The chosen window is closed. Choose what to record again.")
                        self.retry(after: 3, attempt: thisAttempt)
                        return
                    }
                    filter = SCContentFilter(desktopIndependentWindow: window)
                    pointSize = filter.contentRect.size
                case .display(let id), .region(let id, _):
                    let display = content.displays.first { $0.displayID == id }
                        ?? content.displays.first { $0.displayID == CGMainDisplayID() }
                        ?? content.displays.first
                    guard let display else {
                        self.state = .failed("No display found")
                        self.retry(after: 3, attempt: thisAttempt)
                        return
                    }
                    // Leave dejaVu's own windows (the highlight, Settings) out of the recording.
                    let own = content.applications.filter { $0.processID == getpid() }
                    filter = SCContentFilter(display: display, excludingApplications: own, exceptingWindows: [])
                    pointSize = filter.contentRect.size
                    if case .region(_, let rect) = source {
                        let bounds = CGRect(origin: .zero, size: pointSize)
                        let area = rect.intersection(bounds)
                        if !area.isEmpty {
                            configuration.sourceRect = area
                            pointSize = area.size
                        }
                    }
                }

                let size = Self.pixelSize(points: pointSize, scale: Double(filter.pointPixelScale), settings: settings)
                configuration.width = size.width
                configuration.height = size.height
                configuration.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(settings.frameRate))
                configuration.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                configuration.colorSpaceName = CGColorSpace.sRGB
                configuration.showsCursor = settings.showCursor
                configuration.queueDepth = 6
                configuration.capturesAudio = settings.systemAudio
                configuration.sampleRate = 48000
                configuration.channelCount = 2
                configuration.excludesCurrentProcessAudio = true
                var wantsMicrophone = false
                if #available(macOS 15.0, *), settings.microphone {
                    wantsMicrophone = true
                    configuration.captureMicrophone = true
                    if !settings.microphoneID.isEmpty {
                        configuration.microphoneCaptureDeviceID = settings.microphoneID
                    }
                }

                let video = VideoSettings(
                    width: size.width,
                    height: size.height,
                    codec: settings.hevc ? .hevc : .h264,
                    bitRate: settings.bitRate(width: size.width, height: size.height),
                    frameRate: settings.frameRate
                )
                self.queue.sync { self.buffer.configure(video) }

                let stream = SCStream(filter: filter, configuration: configuration, delegate: self)
                try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: self.queue)
                if settings.systemAudio {
                    try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: self.queue)
                }
                if #available(macOS 15.0, *), wantsMicrophone {
                    try stream.addStreamOutput(self, type: .microphone, sampleHandlerQueue: self.queue)
                }
                try await stream.startCapture()
                guard thisAttempt == self.attempt else {
                    try? await stream.stopCapture()
                    return
                }
                self.stream = stream
                self.state = .recording
            } catch {
                guard thisAttempt == self.attempt else { return }
                self.state = CGPreflightScreenCaptureAccess() ? .failed(error.localizedDescription) : .needsPermission
                self.retry(after: 3, attempt: thisAttempt)
            }
        }
    }

    /// Turns a size in points into the pixel size to record at.
    private static func pixelSize(points: CGSize, scale: Double, settings: CaptureSettings) -> (width: Int, height: Int) {
        var width = Double(points.width) * scale
        var height = Double(points.height) * scale
        var limits: [(Double, Double)] = []
        if settings.maxWidth > 0 { limits.append((Double(settings.maxWidth), .infinity)) }
        // The H.264 hardware encoder stops at 4096 × 2304.
        if !settings.hevc { limits.append((4096, 2304)) }
        for (maxWidth, maxHeight) in limits {
            let shrink = min(1, maxWidth / width, maxHeight / height)
            width *= shrink
            height *= shrink
        }
        // Video encoders need even numbers.
        return (max(2, Int(width) / 2 * 2), max(2, Int(height) / 2 * 2))
    }

    private func retry(after seconds: Double, attempt: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self, self.wanted, attempt == self.attempt else { return }
            self.restart()
        }
    }

    private func tearDownStream() {
        guard let stream else { return }
        self.stream = nil
        stream.stopCapture { _ in }
    }

    // MARK: - SCStreamOutput

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard sampleBuffer.isValid else { return }
        if type == .screen {
            // Only frames marked "complete" hold a picture. The others say "nothing changed".
            guard
                let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                    as? [[SCStreamFrameInfo: Any]],
                let rawStatus = attachments.first?[.status] as? Int,
                SCFrameStatus(rawValue: rawStatus) == .complete
            else { return }
            buffer.append(sampleBuffer)
        } else if type == .audio {
            buffer.appendAudio(sampleBuffer, track: .system)
        } else if #available(macOS 15.0, *), type == .microphone {
            buffer.appendAudio(sampleBuffer, track: .microphone)
        }
    }

    // MARK: - SCStreamDelegate

    /// Called when macOS ends the stream: the Mac slept, the display was
    /// unplugged, the window closed, or the user pressed "Stop Sharing".
    /// Try again shortly.
    func stream(_ stream: SCStream, didStopWithError error: Error) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.stream === stream else { return }
            self.stream = nil
            guard self.wanted else { return }
            self.state = .failed(error.localizedDescription)
            self.retry(after: 2, attempt: self.attempt)
        }
    }
}
