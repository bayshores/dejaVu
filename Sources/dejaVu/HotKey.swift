import Carbon.HIToolbox

/// A keyboard shortcut that works while any app is in front.
/// It uses the old Carbon hot key API because that one needs no
/// Accessibility permission.
final class HotKey {
    private static var action: (() -> Void)?
    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    /// False when macOS refused the shortcut, usually because another app has it.
    private(set) var isRegistered = false

    /// `keyCode` is a `kVK_…` constant. `modifiers` are Carbon flags such as `cmdKey`.
    init(keyCode: Int, modifiers: Int, action: @escaping () -> Void) {
        HotKey.action = action
        var eventType = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        InstallEventHandler(
            GetApplicationEventTarget(),
            { _, _, _ in
                HotKey.action?()
                return noErr
            },
            1,
            &eventType,
            nil,
            &handlerRef
        )
        let id = EventHotKeyID(signature: OSType(0x646A_5675), id: 1)  // "djVu"
        let status = RegisterEventHotKey(UInt32(keyCode), UInt32(modifiers), id, GetApplicationEventTarget(), 0, &hotKeyRef)
        isRegistered = status == noErr
    }

    deinit {
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        if let handlerRef { RemoveEventHandler(handlerRef) }
    }
}
