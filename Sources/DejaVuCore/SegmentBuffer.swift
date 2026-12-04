import AVFoundation
import CoreMedia

/// One finished piece of the rolling buffer: a small movie file and the
/// stretch of time it covers. Times are on the Mac's host clock, the same
/// clock ScreenCaptureKit stamps its frames with.
public struct Segment: Sendable {
    public let url: URL
    public let start: CMTime
    public let end: CMTime
}

/// How the video is compressed.
public struct VideoSettings: Sendable, Equatable {
    public enum Codec: Sendable { case h264, hevc }

    public var width: Int
    public var height: Int
    public var codec: Codec
    /// Average bits per second.
    public var bitRate: Int
    public var frameRate: Int

    public init(width: Int, height: Int, codec: Codec = .h264, bitRate: Int? = nil, frameRate: Int = 30) {
        self.width = width
        self.height = height
        self.codec = codec
        self.bitRate = bitRate ?? max(2_000_000, width * height * 2)
        self.frameRate = frameRate
    }
}

/// The two kinds of sound the buffer can hold. Each gets its own track.
public enum AudioTrack: Int, Sendable, CaseIterable {
    case system
    case microphone
}

/// The rolling buffer. Frames go in, are compressed by the Mac's hardware
/// encoder, and are written to disk as short movie files ("segments").
/// Segments older than `retention` seconds are deleted, so the buffer never
/// grows past the length the user picked.
///
/// Sound is stored uncompressed, so segments join without clicks. It is
/// compressed once, when a clip is saved.
///
/// Not thread safe: call every method on the serial queue given to `init`.
public final class SegmentBuffer {
    /// How many seconds to keep.
    public var retention: Double

    private let directory: URL
    private let queue: DispatchQueue
    private let segmentLength: Double

    private var videoSettings: VideoSettings?
    private var finished: [Segment] = []
    private var open: OpenSegment?
    private var lastFrame: CMSampleBuffer?
    private var audioFormats: [AudioTrack: CMFormatDescription] = [:]
    private var brokenTracks: Set<AudioTrack> = []
    private var needsRotation = false
    private let pending = DispatchGroup()
    private var generation = 0
    private var counter = 0

    private static let tick = CMTime(value: 1, timescale: 600)

    private final class OpenSegment {
        let writer: AVAssetWriter
        let input: AVAssetWriterInput
        let url: URL
        let start: CMTime
        var lastPTS: CMTime
        var frames = 0
        var audioInputs: [AudioTrack: (input: AVAssetWriterInput, format: CMFormatDescription)] = [:]

        init(writer: AVAssetWriter, input: AVAssetWriterInput, url: URL, start: CMTime) {
            self.writer = writer
            self.input = input
            self.url = url
            self.start = start
            self.lastPTS = start
        }
    }

    public init(directory: URL, queue: DispatchQueue, retention: Double, segmentLength: Double = 4) {
        self.directory = directory
        self.queue = queue
        self.retention = retention
        self.segmentLength = segmentLength
        try? FileManager.default.removeItem(at: directory)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    /// Sets how video is compressed. Throws away anything already buffered,
    /// because one clip cannot mix two frame sizes.
    public func configure(_ settings: VideoSettings) {
        reset()
        audioFormats = [:]
        brokenTracks = []
        videoSettings = settings
    }

    /// Deletes everything buffered so far.
    public func reset() {
        generation += 1
        if let open {
            open.writer.cancelWriting()
            try? FileManager.default.removeItem(at: open.url)
        }
        open = nil
        lastFrame = nil
        needsRotation = false
        for segment in finished {
            try? FileManager.default.removeItem(at: segment.url)
        }
        finished = []
    }

    /// Seconds held right now, counted back from `now`.
    public func bufferedSeconds(now: CMTime) -> Double {
        guard let first = finished.first?.start ?? open?.start else { return 0 }
        return min(retention, max(0, (now - first).seconds))
    }

    /// Adds one video frame.
    public func append(_ sampleBuffer: CMSampleBuffer) {
        let pts = sampleBuffer.presentationTimeStamp
        guard pts.isValid, videoSettings != nil else { return }

        if let current = open {
            // Frames must move forward in time.
            if pts <= current.lastPTS { return }
            if needsRotation || (pts - current.start).seconds >= segmentLength { close(at: pts) }
        }
        if open == nil { startSegment(at: pts) }
        guard let current = open else { return }

        if current.input.isReadyForMoreMediaData {
            if current.input.append(sampleBuffer) {
                current.lastPTS = pts
                current.frames += 1
            } else {
                // The encoder failed. Drop this segment; the next frame starts a new one.
                discardOpenSegment()
                return
            }
        }
        lastFrame = sampleBuffer
        prune(now: pts)
    }

    /// Adds a piece of sound to one of the audio tracks.
    public func appendAudio(_ sampleBuffer: CMSampleBuffer, track: AudioTrack) {
        guard videoSettings != nil, !brokenTracks.contains(track),
            sampleBuffer.numSamples > 0,
            let format = sampleBuffer.formatDescription
        else { return }
        let pts = sampleBuffer.presentationTimeStamp
        guard pts.isValid else { return }

        // A segment's tracks are fixed when it starts. When a new sound format
        // shows up (first sound, or another microphone), start a new segment.
        if audioFormats[track].map({ !CMFormatDescriptionEqual($0, otherFormatDescription: format) }) ?? true {
            audioFormats[track] = format
            needsRotation = true
        }
        guard let current = open else { return }

        // No video frames arrive while the screen is still, so sound also has
        // to be able to end a segment. Otherwise one segment would grow forever.
        if lastFrame != nil, needsRotation || (pts - current.start).seconds >= segmentLength * 2 {
            rotate(at: pts)
        }
        guard let current = open, let audio = current.audioInputs[track],
            CMFormatDescriptionEqual(audio.format, otherFormatDescription: format)
        else { return }
        // Skip sound that ends before this segment begins.
        guard pts + sampleBuffer.duration > current.start else { return }

        if audio.input.isReadyForMoreMediaData, !audio.input.append(sampleBuffer) {
            // This sound format cannot be written. Record without this track.
            brokenTracks.insert(track)
            discardOpenSegment()
            return
        }
        prune(now: pts)
    }

    /// Ends the buffer at `now`, then hands back copies of the segments that
    /// cover the last `seconds` seconds. The copies live in `exportDirectory`,
    /// so the buffer can keep recording and deleting while a clip is exported.
    /// `completion` runs on the buffer's queue.
    public func snapshot(
        endingAt now: CMTime,
        seconds: Double,
        into exportDirectory: URL,
        completion: @escaping (_ segments: [Segment], _ from: CMTime, _ to: CMTime) -> Void
    ) {
        rotate(at: now)

        let from = now - CMTime(seconds: seconds, preferredTimescale: 600)
        pending.notify(queue: queue) { [self] in
            try? FileManager.default.createDirectory(at: exportDirectory, withIntermediateDirectories: true)
            var copies: [Segment] = []
            for segment in finished where segment.end > from && segment.start < now {
                let destination = exportDirectory.appendingPathComponent(segment.url.lastPathComponent)
                do {
                    // A hard link is instant and uses no extra disk space.
                    try FileManager.default.linkItem(at: segment.url, to: destination)
                } catch {
                    guard (try? FileManager.default.copyItem(at: segment.url, to: destination)) != nil else { continue }
                }
                copies.append(Segment(url: destination, start: segment.start, end: segment.end))
            }
            completion(copies, from, now)
        }
    }

    // MARK: - Private

    /// Ends the open segment at `time` and starts the next one at once with a
    /// copy of the newest frame. ScreenCaptureKit sends no frames while the
    /// screen does not change, so without the copy a still screen would leave
    /// a hole in the recording.
    private func rotate(at time: CMTime) {
        let end = close(at: time) ?? time
        guard let lastFrame, let copy = Self.retimed(lastFrame, at: end) else { return }
        startSegment(at: end)
        if let current = open, current.input.isReadyForMoreMediaData, current.input.append(copy) {
            current.frames += 1
        }
    }

    private func startSegment(at pts: CMTime) {
        guard let videoSettings else { return }
        needsRotation = false
        counter += 1
        let url = directory.appendingPathComponent("segment-\(counter).mov")
        try? FileManager.default.removeItem(at: url)
        guard let writer = try? AVAssetWriter(outputURL: url, fileType: .mov) else { return }

        let input = AVAssetWriterInput(mediaType: .video, outputSettings: Self.outputSettings(for: videoSettings))
        input.expectsMediaDataInRealTime = true
        guard writer.canAdd(input) else { return }
        writer.add(input)
        let segment = OpenSegment(writer: writer, input: input, url: url, start: pts)

        for track in AudioTrack.allCases where !brokenTracks.contains(track) {
            guard let format = audioFormats[track], let settings = Self.audioSettings(for: format) else { continue }
            let audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
            audioInput.expectsMediaDataInRealTime = true
            guard writer.canAdd(audioInput) else { continue }
            writer.add(audioInput)
            segment.audioInputs[track] = (audioInput, format)
        }

        guard writer.startWriting() else { return }
        writer.startSession(atSourceTime: pts)
        open = segment
    }

    /// Finishes the open segment. Returns the time it really ended at.
    @discardableResult
    private func close(at requestedEnd: CMTime) -> CMTime? {
        guard let current = open else { return nil }
        guard current.frames > 0 else {
            discardOpenSegment()
            return nil
        }
        open = nil
        // The end must come after the last frame, or that frame has no length.
        let end = max(requestedEnd, current.lastPTS + Self.tick)
        current.input.markAsFinished()
        current.audioInputs.values.forEach { $0.input.markAsFinished() }
        current.writer.endSession(atSourceTime: end)
        let segment = Segment(url: current.url, start: current.start, end: end)
        let startedIn = generation
        pending.enter()
        current.writer.finishWriting { [self] in
            queue.async { [self] in
                if current.writer.status == .completed, startedIn == generation {
                    finished.append(segment)
                    finished.sort { $0.start < $1.start }
                } else {
                    try? FileManager.default.removeItem(at: segment.url)
                }
                pending.leave()
            }
        }
        return end
    }

    private func discardOpenSegment() {
        guard let current = open else { return }
        open = nil
        current.writer.cancelWriting()
        try? FileManager.default.removeItem(at: current.url)
    }

    private func prune(now: CMTime) {
        let cutoff = now - CMTime(seconds: retention + 1, preferredTimescale: 600)
        finished.removeAll { segment in
            guard segment.end < cutoff else { return false }
            try? FileManager.default.removeItem(at: segment.url)
            return true
        }
    }

    private static func outputSettings(for video: VideoSettings) -> [String: Any] {
        var compression: [String: Any] = [
            AVVideoAverageBitRateKey: video.bitRate,
            AVVideoMaxKeyFrameIntervalKey: video.frameRate * 2,
            AVVideoMaxKeyFrameIntervalDurationKey: 2,
            AVVideoAllowFrameReorderingKey: false,
            AVVideoExpectedSourceFrameRateKey: video.frameRate,
        ]
        if video.codec == .h264 {
            compression[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel
        }
        return [
            AVVideoCodecKey: video.codec == .h264 ? AVVideoCodecType.h264 : AVVideoCodecType.hevc,
            AVVideoWidthKey: video.width,
            AVVideoHeightKey: video.height,
            AVVideoCompressionPropertiesKey: compression,
        ]
    }

    /// Plain 16-bit sound at the source's own sample rate.
    private static func audioSettings(for format: CMFormatDescription) -> [String: Any]? {
        guard let source = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
            source.mSampleRate > 0, source.mChannelsPerFrame > 0
        else { return nil }
        return [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: source.mSampleRate,
            AVNumberOfChannelsKey: min(2, Int(source.mChannelsPerFrame)),
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
    }

    private static func retimed(_ sampleBuffer: CMSampleBuffer, at pts: CMTime) -> CMSampleBuffer? {
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var copy: CMSampleBuffer?
        CMSampleBufferCreateCopyWithNewTiming(
            allocator: kCFAllocatorDefault,
            sampleBuffer: sampleBuffer,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleBufferOut: &copy
        )
        return copy
    }
}
