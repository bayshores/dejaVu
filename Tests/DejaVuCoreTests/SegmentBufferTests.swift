import AVFoundation
import CoreMedia
import XCTest

@testable import DejaVuCore

final class SegmentBufferTests: XCTestCase {
    private let queue = DispatchQueue(label: "test.buffer")
    private var root: URL!

    override func setUp() {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("dejaVu-tests-\(UUID().uuidString)")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
    }

    /// Feeds 12 seconds of made-up frames, asks for the last 5, and checks
    /// that the saved clip is 5 seconds long and old segments were deleted.
    func testClipHasRequestedLengthAndOldSegmentsAreDeleted() async throws {
        let bufferDirectory = root.appendingPathComponent("buffer")
        let buffer = SegmentBuffer(directory: bufferDirectory, queue: queue, retention: 6, segmentLength: 2)
        queue.sync { buffer.configure(VideoSettings(width: 320, height: 240)) }

        let base = CMTime(seconds: 1000, preferredTimescale: 600)
        for index in 0..<360 {
            let pts = base + CMTime(value: CMTimeValue(index) * 20, timescale: 600)
            let frame = try makeFrame(at: pts, shade: UInt8(index % 255))
            queue.sync { buffer.append(frame) }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        let now = base + CMTime(seconds: 12, preferredTimescale: 600)

        let (segments, from, to) = await snapshot(buffer, endingAt: now, seconds: 5)
        XCTAssertFalse(segments.isEmpty)

        let output = root.appendingPathComponent("clip.mp4")
        try await ClipExporter.export(segments: segments, from: from, to: to, output: output)
        let duration = try await AVURLAsset(url: output).load(.duration).seconds
        XCTAssertEqual(duration, 5, accuracy: 0.15)

        // 12 s were fed with 6 s kept: the first segments must be gone.
        let files = try FileManager.default.contentsOfDirectory(atPath: bufferDirectory.path)
        XCTAssertFalse(files.contains("segment-1.mov"))
        XCTAssertLessThanOrEqual(files.count, 6)
    }

    /// A screen that does not change sends no frames. A second clip taken
    /// later must still cover that quiet time.
    func testStillScreenIsCoveredAfterAClip() async throws {
        let buffer = SegmentBuffer(directory: root.appendingPathComponent("buffer"), queue: queue, retention: 60)
        queue.sync { buffer.configure(VideoSettings(width: 320, height: 240)) }

        let base = CMTime(seconds: 500, preferredTimescale: 600)
        for index in 0..<30 {
            let pts = base + CMTime(value: CMTimeValue(index) * 20, timescale: 600)
            let frame = try makeFrame(at: pts, shade: 80)
            queue.sync { buffer.append(frame) }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        let firstClip = base + CMTime(seconds: 1, preferredTimescale: 600)
        _ = await snapshot(buffer, endingAt: firstClip, seconds: 10)

        // No new frames for 8 seconds, then clip the last 4.
        let secondClip = firstClip + CMTime(seconds: 8, preferredTimescale: 600)
        let (segments, from, to) = await snapshot(buffer, endingAt: secondClip, seconds: 4)
        let output = root.appendingPathComponent("still.mp4")
        try await ClipExporter.export(segments: segments, from: from, to: to, output: output)
        let duration = try await AVURLAsset(url: output).load(.duration).seconds
        XCTAssertEqual(duration, 4, accuracy: 0.15)
    }

    func testEmptyBufferReportsNothingRecorded() async {
        let buffer = SegmentBuffer(directory: root.appendingPathComponent("buffer"), queue: queue, retention: 60)
        queue.sync { buffer.configure(VideoSettings(width: 320, height: 240)) }
        let (segments, from, to) = await snapshot(buffer, endingAt: CMTime(seconds: 10, preferredTimescale: 600), seconds: 5)
        do {
            try await ClipExporter.export(segments: segments, from: from, to: to, output: root.appendingPathComponent("none.mp4"))
            XCTFail("expected an error")
        } catch {
            guard case ClipError.nothingRecorded = error else { return XCTFail("wrong error: \(error)") }
        }
    }

    /// System sound and a microphone are two tracks in the buffer. The saved
    /// clip must hold one mixed audio track, as long as the video.
    func testTwoSoundTracksAreMixedIntoOne() async throws {
        let buffer = SegmentBuffer(directory: root.appendingPathComponent("buffer"), queue: queue, retention: 60, segmentLength: 2)
        queue.sync { buffer.configure(VideoSettings(width: 320, height: 240)) }

        let base = CMTime(seconds: 2000, preferredTimescale: 48000)
        var audioTime = base
        for index in 0..<180 {
            let pts = base + CMTime(value: CMTimeValue(index) * 1600, timescale: 48000)
            let frame = try makeFrame(at: pts, shade: UInt8(index % 255))
            queue.sync { buffer.append(frame) }
            // Sound arrives in pieces of 1024 samples, like ScreenCaptureKit sends it.
            while audioTime < pts + CMTime(value: 1600, timescale: 48000) {
                let system = try makeSound(at: audioTime, channels: 2, frequency: 440)
                let microphone = try makeSound(at: audioTime, channels: 1, frequency: 880)
                queue.sync {
                    buffer.appendAudio(system, track: .system)
                    buffer.appendAudio(microphone, track: .microphone)
                }
                audioTime = audioTime + CMTime(value: 1024, timescale: 48000)
            }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        let now = base + CMTime(seconds: 6, preferredTimescale: 48000)

        let (segments, from, to) = await snapshot(buffer, endingAt: now, seconds: 4)
        let output = root.appendingPathComponent("sound.mp4")
        try await ClipExporter.export(segments: segments, from: from, to: to, output: output)

        let asset = AVURLAsset(url: output)
        let duration = try await asset.load(.duration).seconds
        XCTAssertEqual(duration, 4, accuracy: 0.15)
        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        XCTAssertEqual(audioTracks.count, 1)
        let audioLength = try await audioTracks[0].load(.timeRange).duration.seconds
        XCTAssertEqual(audioLength, 4, accuracy: 0.25)
    }

    // MARK: - Helpers

    private func snapshot(_ buffer: SegmentBuffer, endingAt now: CMTime, seconds: Double) async -> ([Segment], CMTime, CMTime) {
        let exportDirectory = root.appendingPathComponent("export-\(UUID().uuidString)")
        return await withCheckedContinuation { continuation in
            queue.async {
                buffer.snapshot(endingAt: now, seconds: seconds, into: exportDirectory) { segments, from, to in
                    continuation.resume(returning: (segments, from, to))
                }
            }
        }
    }

    private func makeFrame(at pts: CMTime, shade: UInt8) throws -> CMSampleBuffer {
        var pixelBuffer: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary
        CVPixelBufferCreate(kCFAllocatorDefault, 320, 240, kCVPixelFormatType_32BGRA, attributes, &pixelBuffer)
        let buffer = try XCTUnwrap(pixelBuffer)
        CVPixelBufferLockBaseAddress(buffer, [])
        memset(CVPixelBufferGetBaseAddress(buffer), Int32(shade), CVPixelBufferGetDataSize(buffer))
        CVPixelBufferUnlockBaseAddress(buffer, [])

        var format: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: buffer, formatDescriptionOut: &format)
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: buffer,
            formatDescription: try XCTUnwrap(format),
            sampleTiming: &timing,
            sampleBufferOut: &sample
        )
        return try XCTUnwrap(sample)
    }

    /// A sine tone in the format ScreenCaptureKit uses: 48 kHz, 32-bit float,
    /// one memory block per channel.
    private func makeSound(at pts: CMTime, channels: UInt32, frequency: Double) throws -> CMSampleBuffer {
        let frames = 1024
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: channels))
        let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
        pcm.frameLength = AVAudioFrameCount(frames)
        for channel in 0..<Int(channels) {
            let samples = try XCTUnwrap(pcm.floatChannelData)[channel]
            for frame in 0..<frames {
                samples[frame] = Float(sin(2 * Double.pi * frequency * Double(frame) / 48000)) * 0.2
            }
        }
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 48000), presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreate(
            allocator: kCFAllocatorDefault, dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil, refcon: nil,
            formatDescription: format.formatDescription, sampleCount: frames, sampleTimingEntryCount: 1,
            sampleTimingArray: &timing, sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &sample)
        let result = try XCTUnwrap(sample)
        let status = CMSampleBufferSetDataBufferFromAudioBufferList(
            result, blockBufferAllocator: kCFAllocatorDefault, blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: 0, bufferList: pcm.audioBufferList)
        XCTAssertEqual(status, noErr)
        return result
    }
}
