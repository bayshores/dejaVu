import AVFoundation
import CoreMedia

public enum ClipError: LocalizedError {
    case nothingRecorded
    case exportFailed(String)

    public var errorDescription: String? {
        switch self {
        case .nothingRecorded: return "Nothing has been recorded yet."
        case .exportFailed(let reason): return "Could not save the clip: \(reason)"
        }
    }
}

/// Joins buffer segments into one MP4 file.
public enum ClipExporter {
    /// Writes the part of `segments` between `from` and `to` to `output`.
    ///
    /// The video is copied, not compressed again, so this is fast. Sound, when
    /// there is any, is mixed into one AAC track first, so that every player
    /// (browsers play only the first audio track) plays system sound and the
    /// microphone together.
    public static func export(segments: [Segment], from: CMTime, to: CMTime, output: URL) async throws {
        let movie = AVMutableComposition()
        let sound = AVMutableComposition()
        guard let videoTrack = movie.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid)
        else { throw ClipError.exportFailed("could not create a video track") }
        var soundTracks: [AVMutableCompositionTrack] = []

        var cursor = CMTime.zero
        for segment in segments.sorted(by: { $0.start < $1.start }) {
            let asset = AVURLAsset(url: segment.url)
            guard let source = try await asset.loadTracks(withMediaType: .video).first else { continue }
            // Inside a segment file, time 0 is `segment.start`.
            let wanted = CMTimeRange(start: max(from, segment.start) - segment.start, end: min(to, segment.end) - segment.start)
            let range = wanted.intersection(try await source.load(.timeRange))
            guard range.isValid, range.duration > .zero else { continue }
            try videoTrack.insertTimeRange(range, of: source, at: cursor)

            for (index, audio) in try await asset.loadTracks(withMediaType: .audio).enumerated() {
                let audioRange = range.intersection(try await audio.load(.timeRange))
                guard audioRange.isValid, audioRange.duration > .zero else { continue }
                while soundTracks.count <= index {
                    guard let track = sound.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
                    else { throw ClipError.exportFailed("could not create an audio track") }
                    soundTracks.append(track)
                }
                try soundTracks[index].insertTimeRange(audioRange, of: audio, at: cursor + (audioRange.start - range.start))
            }
            cursor = cursor + range.duration
        }
        guard cursor > .zero else { throw ClipError.nothingRecorded }

        try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)

        var mixedFile: URL?
        defer { if let mixedFile { try? FileManager.default.removeItem(at: mixedFile) } }
        if !soundTracks.isEmpty {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("dejaVu-\(UUID().uuidString).m4a")
            mixedFile = file
            try await run(sound, preset: AVAssetExportPresetAppleM4A, type: .m4a, to: file)
            let mixed = AVURLAsset(url: file)
            if let mixedTrack = try await mixed.loadTracks(withMediaType: .audio).first,
                let target = movie.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid)
            {
                let length = min(try await mixed.load(.duration), cursor)
                try target.insertTimeRange(CMTimeRange(start: .zero, duration: length), of: mixedTrack, at: .zero)
            }
        }

        try await run(movie, preset: AVAssetExportPresetPassthrough, type: .mp4, to: output)
    }

    private static func run(_ asset: AVAsset, preset: String, type: AVFileType, to url: URL) async throws {
        guard let session = AVAssetExportSession(asset: asset, presetName: preset) else {
            throw ClipError.exportFailed("could not create an export session")
        }
        try? FileManager.default.removeItem(at: url)
        session.outputURL = url
        session.outputFileType = type
        session.shouldOptimizeForNetworkUse = true
        await session.export()
        guard session.status == .completed else {
            throw ClipError.exportFailed(session.error?.localizedDescription ?? "unknown error")
        }
    }
}
