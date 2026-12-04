import AppKit

/// macOS uses two ways to measure the screen. AppKit ("Cocoa") counts y
/// upward from the bottom of the main display. Core Graphics ("CG"), which
/// window lists and screen capture use, counts y downward from its top.
enum Geometry {
    static var mainHeight: CGFloat { NSScreen.screens.first?.frame.height ?? 0 }

    /// Works in both directions: CG to Cocoa and Cocoa to CG.
    static func flip(_ rect: CGRect) -> CGRect {
        CGRect(x: rect.minX, y: mainHeight - rect.maxY, width: rect.width, height: rect.height)
    }

    static func displayID(of screen: NSScreen) -> CGDirectDisplayID {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }

    static func screen(for displayID: CGDirectDisplayID) -> NSScreen? {
        let wanted = displayID == 0 ? CGMainDisplayID() : displayID
        return NSScreen.screens.first { Self.displayID(of: $0) == wanted } ?? NSScreen.screens.first
    }

    /// Where a window is right now, in Cocoa coordinates. Nil if it is closed.
    static func frame(ofWindow id: CGWindowID) -> CGRect? {
        guard let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]],
            let bounds = list.first?[kCGWindowBounds as String] as? NSDictionary,
            let rect = CGRect(dictionaryRepresentation: bounds)
        else { return nil }
        return flip(rect)
    }
}

/// A window found under the mouse pointer.
struct WindowHit: Equatable {
    let id: CGWindowID
    /// Cocoa coordinates.
    let frame: CGRect
    let title: String

    /// The frontmost normal window under the pointer that is not dejaVu's.
    static func underPointer() -> WindowHit? {
        let mouse = NSEvent.mouseLocation
        let point = CGPoint(x: mouse.x, y: Geometry.mainHeight - mouse.y)
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        // The list is ordered front to back.
        guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else { return nil }
        for info in list {
            guard
                info[kCGWindowLayer as String] as? Int == 0,
                (info[kCGWindowOwnerPID as String] as? Int32) != getpid(),
                (info[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                let id = info[kCGWindowNumber as String] as? CGWindowID,
                let boundsDictionary = info[kCGWindowBounds as String] as? NSDictionary,
                let bounds = CGRect(dictionaryRepresentation: boundsDictionary),
                bounds.width >= 50, bounds.height >= 50,
                bounds.contains(point)
            else { continue }
            let app = info[kCGWindowOwnerName as String] as? String ?? "Window"
            let name = info[kCGWindowName as String] as? String ?? ""
            return WindowHit(id: id, frame: Geometry.flip(bounds), title: name.isEmpty ? app : "\(app) — \(name)")
        }
        return nil
    }
}

/// The full-screen picker. It dims every display and lets the user either
/// click a window (the window under the pointer lights up) or drag out an area.
final class SelectionController {
    enum Mode { case window, area }
    enum Choice {
        case window(WindowHit)
        /// `rect` is in points from the display's top left corner.
        case area(display: CGDirectDisplayID, rect: CGRect)
    }

    private(set) var mode = Mode.window
    private(set) var hover: WindowHit?
    private var windows: [NSWindow] = []
    private var completion: ((Choice?) -> Void)?

    var isActive: Bool { !windows.isEmpty }

    func begin(mode: Mode, completion: @escaping (Choice?) -> Void) {
        guard !isActive else { return }
        self.mode = mode
        self.completion = completion
        hover = nil

        for screen in NSScreen.screens {
            let window = OverlayWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.setFrame(screen.frame, display: false)
            window.level = .screenSaver
            window.isOpaque = false
            window.backgroundColor = .clear
            window.hasShadow = false
            window.isReleasedWhenClosed = false
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
            window.contentView = SelectionView(controller: self, screen: screen)
            windows.append(window)
        }
        NSApp.activate(ignoringOtherApps: true)
        for window in windows {
            window.makeKeyAndOrderFront(nil)
            window.makeFirstResponder(window.contentView)
        }
        if mode == .window { updateHover() }
    }

    func finish(_ choice: Choice?) {
        guard isActive else { return }
        windows.forEach { $0.orderOut(nil) }
        windows = []
        let completion = completion
        self.completion = nil
        completion?(choice)
    }

    func updateHover() {
        let hit = WindowHit.underPointer()
        guard hit != hover else { return }
        hover = hit
        windows.forEach { $0.contentView?.needsDisplay = true }
    }
}

/// Borderless windows cannot take keyboard input unless they say they can.
/// The picker needs it for the Esc key.
private final class OverlayWindow: NSWindow {
    override var canBecomeKey: Bool { true }
}

private final class SelectionView: NSView {
    private unowned let controller: SelectionController
    private let screen: NSScreen
    private var dragStart: CGPoint?
    private var dragRect: CGRect?

    init(controller: SelectionController, screen: NSScreen) {
        self.controller = controller
        self.screen = screen
        super.init(frame: CGRect(origin: .zero, size: screen.frame.size))
        addTrackingArea(NSTrackingArea(
            rect: .zero, options: [.mouseMoved, .activeAlways, .inVisibleRect], owner: self, userInfo: nil))
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: controller.mode == .area ? .crosshair : .pointingHand)
    }

    // MARK: Input

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { controller.finish(nil) }  // 53 is Esc
    }

    override func mouseMoved(with event: NSEvent) {
        if controller.mode == .window { controller.updateHover() }
    }

    override func mouseDown(with event: NSEvent) {
        switch controller.mode {
        case .window:
            controller.updateHover()
            if let hit = controller.hover { controller.finish(.window(hit)) }
        case .area:
            dragStart = convert(event.locationInWindow, from: nil)
            dragRect = nil
            needsDisplay = true
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard controller.mode == .area, let dragStart else { return }
        let point = convert(event.locationInWindow, from: nil)
        dragRect = CGRect(
            x: min(dragStart.x, point.x), y: min(dragStart.y, point.y),
            width: abs(point.x - dragStart.x), height: abs(point.y - dragStart.y)
        ).intersection(bounds)
        needsDisplay = true
    }

    override func mouseUp(with event: NSEvent) {
        guard controller.mode == .area else { return }
        defer {
            dragStart = nil
            dragRect = nil
            needsDisplay = true
        }
        // Ignore accidental clicks and tiny drags.
        guard let rect = dragRect?.integral, rect.width >= 20, rect.height >= 20 else { return }
        // This view measures y from the bottom. The recorder wants it from the top.
        let fromTop = CGRect(x: rect.minX, y: bounds.height - rect.maxY, width: rect.width, height: rect.height)
        controller.finish(.area(display: Geometry.displayID(of: screen), rect: fromTop))
    }

    // MARK: Drawing

    override func draw(_ dirtyRect: NSRect) {
        NSColor.black.withAlphaComponent(0.35).setFill()
        bounds.fill()

        var selected: CGRect?
        var caption: String?
        switch controller.mode {
        case .window:
            if let hit = controller.hover {
                // Move from whole-desktop coordinates into this display's view.
                selected = hit.frame.offsetBy(dx: -screen.frame.minX, dy: -screen.frame.minY)
                caption = hit.title
            }
        case .area:
            if let dragRect {
                selected = dragRect
                caption = "\(Int(dragRect.width)) × \(Int(dragRect.height))"
            }
        }

        if let selected, selected.intersects(bounds) {
            // Cut a clear hole in the dimming, so the choice stays bright.
            NSColor.clear.setFill()
            selected.fill(using: .copy)
            NSColor.controlAccentColor.withAlphaComponent(0.12).setFill()
            selected.fill(using: .sourceOver)
            let border = NSBezierPath(rect: selected.insetBy(dx: 1.5, dy: 1.5))
            border.lineWidth = 3
            NSColor.controlAccentColor.setStroke()
            border.stroke()
            if let caption {
                drawPill(caption, centeredAt: CGPoint(x: selected.midX, y: selected.midY), size: 15)
            }
        }

        let hint = controller.mode == .window
            ? "Click a window to record it.  Esc cancels."
            : "Drag to choose the area to record.  Esc cancels."
        drawPill(hint, centeredAt: CGPoint(x: bounds.midX, y: bounds.maxY - 90), size: 17)
    }

    private func drawPill(_ text: String, centeredAt center: CGPoint, size: CGFloat) {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: size, weight: .medium),
            .foregroundColor: NSColor.white,
        ]
        let textSize = (text as NSString).size(withAttributes: attributes)
        var pill = CGRect(
            x: center.x - textSize.width / 2 - 14, y: center.y - textSize.height / 2 - 8,
            width: textSize.width + 28, height: textSize.height + 16)
        // Keep the pill on this display.
        pill.origin.x = min(max(pill.minX, 8), max(8, bounds.maxX - pill.width - 8))
        pill.origin.y = min(max(pill.minY, 8), max(8, bounds.maxY - pill.height - 8))
        NSColor.black.withAlphaComponent(0.78).setFill()
        NSBezierPath(roundedRect: pill, xRadius: pill.height / 2, yRadius: pill.height / 2).fill()
        (text as NSString).draw(at: CGPoint(x: pill.minX + 14, y: pill.minY + 8), withAttributes: attributes)
    }
}

/// Briefly draws a coloured frame around the part of the screen being
/// recorded, then fades it out. Clicks pass through it.
enum Highlighter {
    private static var windows: [NSWindow] = []

    /// `frame` is in Cocoa coordinates.
    static func flash(_ frame: CGRect, label: String) {
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.setFrame(frame, display: false)
        window.level = .screenSaver
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        window.contentView = FrameView(label: label)
        window.orderFrontRegardless()
        windows.append(window)

        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.5
                window.animator().alphaValue = 0
            }, completionHandler: {
                window.orderOut(nil)
                windows.removeAll { $0 === window }
            })
        }
    }

    private final class FrameView: NSView {
        private let label: String

        init(label: String) {
            self.label = label
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { fatalError("not used") }

        override func draw(_ dirtyRect: NSRect) {
            NSColor.controlAccentColor.withAlphaComponent(0.10).setFill()
            bounds.fill()
            let border = NSBezierPath(rect: bounds.insetBy(dx: 3, dy: 3))
            border.lineWidth = 6
            NSColor.controlAccentColor.setStroke()
            border.stroke()

            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 15, weight: .semibold),
                .foregroundColor: NSColor.white,
            ]
            let size = (label as NSString).size(withAttributes: attributes)
            let pill = CGRect(
                x: bounds.midX - size.width / 2 - 14, y: bounds.midY - size.height / 2 - 8,
                width: size.width + 28, height: size.height + 16)
            guard pill.width < bounds.width - 12, pill.height < bounds.height - 12 else { return }
            NSColor.black.withAlphaComponent(0.78).setFill()
            NSBezierPath(roundedRect: pill, xRadius: pill.height / 2, yRadius: pill.height / 2).fill()
            (label as NSString).draw(at: CGPoint(x: pill.minX + 14, y: pill.minY + 8), withAttributes: attributes)
        }
    }
}
