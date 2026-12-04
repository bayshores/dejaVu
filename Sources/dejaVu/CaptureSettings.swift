import CoreGraphics
import Foundation

/// What part of the screen is recorded.
enum CaptureSource: Codable, Equatable {
    /// A whole display. 0 means the main display.
    case display(UInt32)
    /// One window, wherever it is on screen.
    case window(id: UInt32, title: String)
    /// A rectangle on one display. `rect` is in points, measured from the
    /// display's top left corner.
    case region(display: UInt32, rect: CGRect)

    private static let key = "captureSource"

    static func load() -> CaptureSource {
        guard let data = UserDefaults.standard.data(forKey: key),
            let source = try? JSONDecoder().decode(CaptureSource.self, from: data)
        else { return .display(0) }
        return source
    }

    func save() {
        UserDefaults.standard.set(try? JSONEncoder().encode(self), forKey: Self.key)
    }
}

/// Everything in the Settings window.
struct CaptureSettings: Codable, Equatable {
    /// Frames per second: 15, 30 or 60.
    var frameRate = 30
    /// The widest picture to record, in pixels. 0 means the full native size.
    var maxWidth = 2560
    /// 0 = small files, 1 = balanced, 2 = sharpest.
    var quality = 1
    /// HEVC makes smaller files than H.264 but plays in fewer places.
    var hevc = false
    var showCursor = true
    var systemAudio = false
    var microphone = false
    /// The microphone's unique ID. Empty means the system default.
    var microphoneID = ""

    private static let key = "captureSettings"

    static func load() -> CaptureSettings {
        guard let data = UserDefaults.standard.data(forKey: key),
            let settings = try? JSONDecoder().decode(CaptureSettings.self, from: data)
        else { return CaptureSettings() }
        return settings
    }

    func save() {
        UserDefaults.standard.set(try? JSONEncoder().encode(self), forKey: Self.key)
    }

    /// Bits per second for a picture of the given size.
    func bitRate(width: Int, height: Int) -> Int {
        let perPixel = [1.0, 2.0, 4.0][min(max(quality, 0), 2)]
        let speed = frameRate >= 60 ? 1.4 : frameRate <= 15 ? 0.75 : 1.0
        let codec = hevc ? 0.7 : 1.0
        return max(1_000_000, Int(Double(width * height) * perPixel * speed * codec))
    }
}
