import AppKit
import Carbon.HIToolbox
import ServiceManagement

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private enum Key {
        static let seconds = "bufferSeconds"
        static let reveal = "revealInFinder"
        static let copy = "copyToClipboard"
        static let folder = "clipsFolder"
    }

    private let defaults = UserDefaults.standard
    private let recorder = Recorder()
    private var statusItem: NSStatusItem!
    private var hotKey: HotKey?
    private var statusTimer: Timer?
    private let selection = SelectionController()
    private var settingsWindow: SettingsWindowController?
    private var source = CaptureSource.load()
    private var settings = CaptureSettings.load()
    private var shortcut = Shortcut.load()
    private var isClipping = false
    private var lastError: String?

    private let clipItem = NSMenuItem(title: "", action: #selector(clip), keyEquivalent: "c")
    private let statusLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let permissionItem = NSMenuItem(
        title: "Open Screen Recording Settings…", action: #selector(openPermissionSettings), keyEquivalent: "")
    private let sourceLine = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let displayMenu = NSMenu()
    private let revealItem = NSMenuItem(title: "Show Clip in Finder", action: #selector(toggleReveal), keyEquivalent: "")
    private let copyItem = NSMenuItem(title: "Copy Clip to Clipboard", action: #selector(toggleCopy), keyEquivalent: "")
    private let loginItem = NSMenuItem(title: "Launch at Login", action: #selector(toggleLogin), keyEquivalent: "")

    private var seconds: Int {
        get { defaults.integer(forKey: Key.seconds) }
        set { defaults.set(newValue, forKey: Key.seconds) }
    }

    /// Where clips are saved. `Movies/dejaVu` until the user picks a folder in Settings.
    private var clipsFolder: URL {
        get {
            if let path = defaults.string(forKey: Key.folder), !path.isEmpty {
                return URL(fileURLWithPath: path, isDirectory: true)
            }
            return FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("dejaVu", isDirectory: true)
        }
        set { defaults.set(newValue.path, forKey: Key.folder) }
    }

    // MARK: - Launch and quit

    func applicationDidFinishLaunching(_ notification: Notification) {
        defaults.register(defaults: [Key.seconds: 60, Key.reveal: true, Key.copy: true])

        // A window's ID does not survive a restart, so go back to the main display.
        if case .window = source { setSource(.display(0), restart: false) }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        buildMenu()

        recorder.onStateChange = { [weak self] _ in self?.refresh() }
        recorder.setRetention(seconds: Double(seconds))
        if seconds > 0 { startRecording() }

        registerHotKey()

        // `.common` keeps the timer running while the menu is open.
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.refresh() }
        RunLoop.main.add(timer, forMode: .common)
        statusTimer = timer
        refresh()

        // `open dejaVu.app --args --settings` opens Settings right away.
        if CommandLine.arguments.contains("--settings") { openSettings() }
    }

    func applicationWillTerminate(_ notification: Notification) {
        recorder.cleanUp()
    }

    // MARK: - Menu

    private func buildMenu() {
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false

        menu.addItem(clipItem)
        menu.addItem(.separator())

        let slider = SliderMenuItemView(seconds: seconds)
        slider.onChange = { [weak self] value in
            guard let self else { return }
            self.seconds = value
            if value > 0 { self.recorder.setRetention(seconds: Double(value)) }
            self.refresh()
        }
        slider.onCommit = { [weak self] value in
            guard let self else { return }
            // Recording turns off at 0 and back on above 0.
            if value == 0 {
                self.recorder.stop()
            } else if self.recorder.state == .off {
                self.startRecording()
            }
            self.refresh()
        }
        let sliderItem = NSMenuItem()
        sliderItem.view = slider
        menu.addItem(sliderItem)

        statusLine.isEnabled = false
        menu.addItem(statusLine)
        menu.addItem(permissionItem)
        menu.addItem(.separator())

        sourceLine.isEnabled = false
        menu.addItem(sourceLine)
        let displayItem = NSMenuItem(title: "Record a Whole Display", action: nil, keyEquivalent: "")
        displayItem.submenu = displayMenu
        menu.addItem(displayItem)
        menu.addItem(NSMenuItem(title: "Record One Window…", action: #selector(pickWindow), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Record an Area…", action: #selector(pickArea), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Show What Is Recorded", action: #selector(showRecordedArea), keyEquivalent: ""))
        menu.addItem(.separator())
        menu.addItem(revealItem)
        menu.addItem(copyItem)
        menu.addItem(loginItem)
        menu.addItem(NSMenuItem(title: "Open Clips Folder", action: #selector(openClipsFolder), keyEquivalent: ""))
        menu.addItem(NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ","))
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit dejaVu", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))

        for item in menu.items where item.action != #selector(NSApplication.terminate(_:)) {
            item.target = self
        }
        statusItem.menu = menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        refresh()
        displayMenu.removeAllItems()
        var chosen: UInt32?
        if case .display(let id) = source { chosen = id }
        let main = NSMenuItem(title: "Main Display", action: #selector(chooseDisplay(_:)), keyEquivalent: "")
        main.tag = 0
        main.state = chosen == 0 ? .on : .off
        main.target = self
        displayMenu.addItem(main)
        for screen in NSScreen.screens {
            let id = Geometry.displayID(of: screen)
            let item = NSMenuItem(title: screen.localizedName, action: #selector(chooseDisplay(_:)), keyEquivalent: "")
            item.tag = Int(id)
            item.state = chosen == id ? .on : .off
            item.target = self
            displayMenu.addItem(item)
        }
    }

    private var sourceDescription: String {
        switch source {
        case .display(0): return "Main display"
        case .display(let id): return Geometry.screen(for: id)?.localizedName ?? "Display"
        case .window(_, let title): return "Window: \(title)"
        case .region(_, let rect): return "Area: \(Int(rect.width)) × \(Int(rect.height))"
        }
    }

    /// Brings the menu text and the menu bar icon in line with the current state.
    private func refresh() {
        let state = recorder.state
        clipItem.title = "Clip the Last \(seconds) s"
        clipItem.isEnabled = state == .recording && !isClipping
        let shortened = sourceDescription.count > 44 ? sourceDescription.prefix(43) + "…" : sourceDescription
        sourceLine.title = "Recording: \(shortened)"
        permissionItem.isHidden = state != .needsPermission
        revealItem.state = defaults.bool(forKey: Key.reveal) ? .on : .off
        copyItem.state = defaults.bool(forKey: Key.copy) ? .on : .off
        loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off

        var symbol = "clock.arrow.circlepath"
        switch state {
        case .off:
            statusLine.title = "Recording is off"
            symbol = "pause.circle"
        case .starting:
            statusLine.title = "Starting…"
        case .recording:
            statusLine.title = "Recording · \(Int(recorder.bufferedSeconds)) s ready to clip"
        case .needsPermission:
            statusLine.title = "dejaVu needs the Screen Recording permission"
            symbol = "exclamationmark.triangle"
        case .failed(let reason):
            statusLine.title = "Retrying: \(reason)"
            symbol = "exclamationmark.triangle"
        }
        if let lastError { statusLine.title = lastError }
        if isClipping { symbol = "arrow.down.circle" }
        setIcon(symbol)
    }

    private var shownSymbol = ""
    private var iconLockedUntil = Date.distantPast

    private func setIcon(_ symbol: String, lockFor seconds: TimeInterval = 0) {
        if seconds > 0 {
            iconLockedUntil = Date().addingTimeInterval(seconds)
        } else if Date() < iconLockedUntil {
            return
        }
        guard symbol != shownSymbol else { return }
        shownSymbol = symbol
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: "dejaVu")
        image?.isTemplate = true
        statusItem.button?.image = image
    }

    // MARK: - Actions

    /// Turns on the shortcut that clips from any app, and shows it in the menu.
    private func registerHotKey() {
        hotKey = nil  // Let go of the old shortcut first.
        let newHotKey = HotKey(keyCode: shortcut.keyCode, modifiers: shortcut.carbonModifiers) { [weak self] in
            self?.clip()
        }
        hotKey = newHotKey
        clipItem.keyEquivalent = shortcut.keyCharacter
        clipItem.keyEquivalentModifierMask = shortcut.modifierFlags
        lastError = newHotKey.isRegistered ? nil : "The shortcut \(shortcut.display) is taken by another app. Pick another in Settings."
    }

    private func startRecording() {
        recorder.start(source: source, settings: settings)
    }

    @objc private func clip() {
        guard !isClipping else { return }
        guard recorder.state == .recording, seconds > 0 else {
            NSSound.beep()
            return
        }
        isClipping = true
        lastError = nil
        refresh()

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let output = clipsFolder.appendingPathComponent("dejaVu \(formatter.string(from: Date())).mp4")

        recorder.clip(seconds: Double(seconds), to: output) { [weak self] result in
            guard let self else { return }
            self.isClipping = false
            switch result {
            case .success(let url):
                if self.defaults.bool(forKey: Key.copy) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.writeObjects([url as NSURL])
                }
                if self.defaults.bool(forKey: Key.reveal) {
                    NSWorkspace.shared.activateFileViewerSelecting([url])
                }
                self.setIcon("checkmark.circle.fill", lockFor: 2)
            case .failure(let error):
                self.lastError = error.localizedDescription
                NSSound.beep()
                self.setIcon("exclamationmark.triangle", lockFor: 2)
            }
            self.refresh()
        }
    }

    // MARK: - What to record

    private func setSource(_ newSource: CaptureSource, restart: Bool = true) {
        source = newSource
        source.save()
        if restart, seconds > 0 { startRecording() }
    }

    @objc private func chooseDisplay(_ sender: NSMenuItem) {
        setSource(.display(UInt32(sender.tag)))
        showRecordedArea()
    }

    @objc private func pickWindow() {
        selection.begin(mode: .window) { [weak self] choice in
            guard let self, case .window(let hit)? = choice else { return }
            self.setSource(.window(id: hit.id, title: hit.title))
            self.showRecordedArea()
        }
    }

    @objc private func pickArea() {
        selection.begin(mode: .area) { [weak self] choice in
            guard let self, case .area(let display, let rect)? = choice else { return }
            self.setSource(.region(display: display, rect: rect))
            self.showRecordedArea()
        }
    }

    /// Flashes a frame around the display, window or area being recorded.
    @objc private func showRecordedArea() {
        var frame: CGRect?
        switch source {
        case .display(let id):
            frame = Geometry.screen(for: id)?.frame
        case .window(let id, _):
            frame = Geometry.frame(ofWindow: id)
        case .region(let id, let rect):
            if let screen = Geometry.screen(for: id)?.frame {
                // `rect` is measured from the display's top left corner.
                frame = CGRect(x: screen.minX + rect.minX, y: screen.maxY - rect.maxY, width: rect.width, height: rect.height)
            }
        }
        guard let frame else {
            NSSound.beep()
            return
        }
        Highlighter.flash(frame, label: seconds > 0 ? "dejaVu records this" : "Recording is off")
    }

    @objc private func openSettings() {
        if settingsWindow == nil {
            let controller = SettingsWindowController(settings: settings, shortcut: shortcut, folder: clipsFolder)
            controller.onFolderChange = { [weak self] folder in self?.clipsFolder = folder }
            controller.onShortcutChange = { [weak self] newShortcut in
                guard let self else { return }
                self.shortcut = newShortcut
                newShortcut.save()
                self.registerHotKey()
                self.refresh()
            }
            // While a new shortcut is typed, the old one must not fire.
            controller.onShortcutRecording = { [weak self] recording in
                guard let self else { return }
                if recording { self.hotKey = nil } else if self.hotKey == nil { self.registerHotKey() }
            }
            controller.onChange = { [weak self] newSettings in
                guard let self else { return }
                self.settings = newSettings
                newSettings.save()
                if self.seconds > 0 { self.startRecording() }
            }
            settingsWindow = controller
        }
        settingsWindow?.show()
    }

    @objc private func toggleReveal() {
        defaults.set(!defaults.bool(forKey: Key.reveal), forKey: Key.reveal)
    }

    @objc private func toggleCopy() {
        defaults.set(!defaults.bool(forKey: Key.copy), forKey: Key.copy)
    }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            lastError = "Launch at Login failed: \(error.localizedDescription)"
        }
        refresh()
    }

    @objc private func openClipsFolder() {
        try? FileManager.default.createDirectory(at: clipsFolder, withIntermediateDirectories: true)
        NSWorkspace.shared.open(clipsFolder)
    }

    @objc private func openPermissionSettings() {
        let address = "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"
        if let url = URL(string: address) { NSWorkspace.shared.open(url) }
    }
}
