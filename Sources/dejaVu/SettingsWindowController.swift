import AVFoundation
import AppKit

/// The Settings window: video and audio options.
final class SettingsWindowController: NSWindowController {
    /// Called every time the user changes something.
    var onChange: ((CaptureSettings) -> Void)?
    /// Called when the user picks a new clip shortcut.
    var onShortcutChange: ((Shortcut) -> Void)?
    /// Called with true when the user starts typing a new shortcut, false when done.
    var onShortcutRecording: ((Bool) -> Void)?

    /// Called when the user picks another folder for saved clips.
    var onFolderChange: ((URL) -> Void)?

    private var folder: URL
    private let folderButton = NSButton(title: "", target: nil, action: nil)
    private var shortcut: Shortcut
    private var keyMonitor: Any?
    private let shortcutButton = NSButton(title: "", target: nil, action: nil)

    private var settings: CaptureSettings
    private var microphones: [(id: String, name: String)] = []

    private let frameRates = [15, 30, 60]
    private let widths: [(title: String, value: Int)] = [
        ("Full size of the screen", 0),
        ("Up to 2560 pixels wide", 2560),
        ("Up to 1920 pixels wide", 1920),
        ("Up to 1280 pixels wide", 1280),
    ]

    private let frameRatePopup = NSPopUpButton()
    private let widthPopup = NSPopUpButton()
    private let qualityPopup = NSPopUpButton()
    private let codecPopup = NSPopUpButton()
    private let cursorBox = NSButton(checkboxWithTitle: "Show the mouse pointer", target: nil, action: nil)
    private let systemAudioBox = NSButton(checkboxWithTitle: "Record the Mac's sound", target: nil, action: nil)
    private let microphoneBox = NSButton(checkboxWithTitle: "Record a microphone", target: nil, action: nil)
    private let microphonePopup = NSPopUpButton()

    init(settings: CaptureSettings, shortcut: Shortcut, folder: URL) {
        self.settings = settings
        self.folder = folder
        self.shortcut = shortcut
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 540),
            styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = "dejaVu Settings"
        window.isReleasedWhenClosed = false
        super.init(window: window)
        buildContent()
        window.center()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func show() {
        reloadMicrophones()
        load()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    // MARK: - Layout

    private func buildContent() {
        frameRatePopup.addItems(withTitles: frameRates.map { "\($0) frames per second" })
        widthPopup.addItems(withTitles: widths.map(\.title))
        qualityPopup.addItems(withTitles: ["Small files", "Balanced", "Sharpest"])
        codecPopup.addItems(withTitles: ["H.264 (plays everywhere)", "HEVC (smaller files)"])

        for control in [frameRatePopup, widthPopup, qualityPopup, codecPopup, cursorBox, systemAudioBox, microphoneBox, microphonePopup] as [NSControl] {
            control.target = self
            control.action = #selector(changed)
        }

        let note = NSTextField(wrappingLabelWithString:
            "Changing a video or audio setting restarts recording, so the seconds recorded so far are thrown away.")
        note.textColor = .secondaryLabelColor
        note.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        note.preferredMaxLayoutWidth = 400

        let grid = NSGridView(views: [
            [header("Video"), NSGridCell.emptyContentView],
            [label("Frame rate:"), frameRatePopup],
            [label("Size:"), widthPopup],
            [label("Quality:"), qualityPopup],
            [label("Format:"), codecPopup],
            [NSGridCell.emptyContentView, cursorBox],
            [header("Audio"), NSGridCell.emptyContentView],
            [NSGridCell.emptyContentView, systemAudioBox],
            [NSGridCell.emptyContentView, microphoneBox],
            [label("Microphone:"), microphonePopup],
            [header("Shortcut"), NSGridCell.emptyContentView],
            [label("Save a clip:"), shortcutButton],
            [header("Clips"), NSGridCell.emptyContentView],
            [label("Save clips to:"), folderButton],
            [note, NSGridCell.emptyContentView],
        ])
        grid.column(at: 0).xPlacement = .trailing
        grid.rowSpacing = 10
        grid.columnSpacing = 10
        grid.row(at: 6).topPadding = 14
        grid.row(at: 10).topPadding = 14
        grid.row(at: 12).topPadding = 14
        grid.row(at: 14).topPadding = 10
        // The headers and the note are left aligned and may run across both columns.
        for row in [0, 6, 10, 12, 14] {
            grid.row(at: row).mergeCells(in: NSRange(location: 0, length: 2))
            grid.cell(atColumnIndex: 0, rowIndex: row).xPlacement = .leading
        }
        grid.translatesAutoresizingMaskIntoConstraints = false

        let content = NSView()
        content.addSubview(grid)
        NSLayoutConstraint.activate([
            grid.topAnchor.constraint(equalTo: content.topAnchor, constant: 20),
            grid.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 24),
            grid.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -24),
            grid.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -20),
        ])
        window?.contentView = content

        shortcutButton.bezelStyle = .rounded
        shortcutButton.target = self
        shortcutButton.action = #selector(recordShortcut)
        shortcutButton.toolTip = "Click, then press the keys you want. Esc cancels."
        shortcutButton.title = shortcut.display
        window?.delegate = self

        folderButton.bezelStyle = .rounded
        folderButton.target = self
        folderButton.action = #selector(chooseFolder)
        folderButton.toolTip = "Click to choose the folder where clips are saved."
        folderButton.lineBreakMode = .byTruncatingMiddle
        folderButton.widthAnchor.constraint(lessThanOrEqualToConstant: 280).isActive = true
        showFolder()

        if #unavailable(macOS 15.0) {
            microphoneBox.isEnabled = false
            microphoneBox.toolTip = "Recording a microphone needs macOS 15 or newer."
        }
    }

    private func label(_ text: String) -> NSTextField {
        NSTextField(labelWithString: text)
    }

    private func header(_ text: String) -> NSTextField {
        let field = NSTextField(labelWithString: text)
        field.font = .boldSystemFont(ofSize: NSFont.systemFontSize)
        return field
    }

    // MARK: - Values

    private func reloadMicrophones() {
        let session = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified)
        microphones = session.devices.map { ($0.uniqueID, $0.localizedName) }
        microphonePopup.removeAllItems()
        microphonePopup.addItem(withTitle: "System default")
        microphonePopup.addItems(withTitles: microphones.map(\.name))
    }

    private func load() {
        frameRatePopup.selectItem(at: frameRates.firstIndex(of: settings.frameRate) ?? 1)
        widthPopup.selectItem(at: widths.firstIndex { $0.value == settings.maxWidth } ?? 1)
        qualityPopup.selectItem(at: min(max(settings.quality, 0), 2))
        codecPopup.selectItem(at: settings.hevc ? 1 : 0)
        cursorBox.state = settings.showCursor ? .on : .off
        systemAudioBox.state = settings.systemAudio ? .on : .off
        microphoneBox.state = settings.microphone ? .on : .off
        let index = microphones.firstIndex { $0.id == settings.microphoneID }
        microphonePopup.selectItem(at: index.map { $0 + 1 } ?? 0)
        microphonePopup.isEnabled = settings.microphone && microphoneBox.isEnabled
    }

    @objc private func changed() {
        let before = settings
        settings.frameRate = frameRates[max(0, frameRatePopup.indexOfSelectedItem)]
        settings.maxWidth = widths[max(0, widthPopup.indexOfSelectedItem)].value
        settings.quality = max(0, qualityPopup.indexOfSelectedItem)
        settings.hevc = codecPopup.indexOfSelectedItem == 1
        settings.showCursor = cursorBox.state == .on
        settings.systemAudio = systemAudioBox.state == .on
        settings.microphone = microphoneBox.state == .on
        let index = microphonePopup.indexOfSelectedItem
        settings.microphoneID = index > 0 && index <= microphones.count ? microphones[index - 1].id : ""
        microphonePopup.isEnabled = settings.microphone && microphoneBox.isEnabled
        guard settings != before else { return }

        if settings.microphone, !before.microphone {
            // macOS asks the user for microphone access the first time.
            AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
                DispatchQueue.main.async {
                    guard let self else { return }
                    if !granted {
                        self.settings.microphone = false
                        self.load()
                    }
                    self.onChange?(self.settings)
                }
            }
        } else {
            onChange?(settings)
        }
    }

    // MARK: - Clips folder

    private func showFolder() {
        // Show "~" instead of the long path to the home folder.
        folderButton.title = (folder.path as NSString).abbreviatingWithTildeInPath
    }

    @objc private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Save Clips Here"
        panel.directoryURL = FileManager.default.fileExists(atPath: folder.path) ? folder : folder.deletingLastPathComponent()
        guard let window else { return }
        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .OK, let chosen = panel.url else { return }
            self.folder = chosen
            self.showFolder()
            self.onFolderChange?(chosen)
        }
    }

    // MARK: - Shortcut

    @objc private func recordShortcut() {
        guard keyMonitor == nil else { return stopRecordingShortcut() }
        shortcutButton.title = "Press the new shortcut…"
        onShortcutRecording?(true)
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            let plain = event.modifierFlags.intersection([.control, .option, .shift, .command]).isEmpty
            if event.keyCode == 53, plain {  // Esc keeps the old shortcut.
                self.stopRecordingShortcut()
            } else if let new = Shortcut(event: event) {
                self.shortcut = new
                self.stopRecordingShortcut()
                self.onShortcutChange?(new)
            } else {
                // A key alone cannot be a shortcut. Wait for a better one.
                NSSound.beep()
            }
            return nil  // Do not pass the key press on.
        }
    }

    private func stopRecordingShortcut() {
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        shortcutButton.title = shortcut.display
        onShortcutRecording?(false)
    }
}

extension SettingsWindowController: NSWindowDelegate {
    func windowWillClose(_ notification: Notification) {
        if keyMonitor != nil { stopRecordingShortcut() }
    }
}
