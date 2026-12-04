import AppKit

/// The slider row inside the menu: a label on top, a 0–300 second slider below.
final class SliderMenuItemView: NSView {
    static let maxSeconds = 300

    /// Called while the slider is dragged, with whole seconds.
    var onChange: ((Int) -> Void)?
    /// Called once when the mouse button is released.
    var onCommit: ((Int) -> Void)?

    private let label = NSTextField(labelWithString: "")
    private let slider = NSSlider()

    init(seconds: Int) {
        super.init(frame: NSRect(x: 0, y: 0, width: 280, height: 50))

        label.font = .menuFont(ofSize: 13)
        label.frame = NSRect(x: 20, y: 28, width: 240, height: 17)
        addSubview(label)

        slider.minValue = 0
        slider.maxValue = Double(Self.maxSeconds)
        slider.integerValue = seconds
        slider.isContinuous = true
        slider.target = self
        slider.action = #selector(moved)
        slider.frame = NSRect(x: 18, y: 4, width: 244, height: 22)
        addSubview(slider)

        updateLabel(seconds)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    @objc private func moved() {
        let seconds = Int(slider.doubleValue.rounded())
        updateLabel(seconds)
        onChange?(seconds)
        if NSApp.currentEvent?.type == .leftMouseUp { onCommit?(seconds) }
    }

    private func updateLabel(_ seconds: Int) {
        label.stringValue = seconds == 0 ? "Keep the last: 0 s (recording is off)" : "Keep the last: \(seconds) s"
    }
}
