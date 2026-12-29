import Carbon.HIToolbox

/// A keyboard shortcut that works in any app. Carbon's is still the only kind that needs no
/// permission from the user.
@MainActor
final class HotKey {
    private let action: () -> Void
    private var key: EventHotKeyRef?
    private var handler: EventHandlerRef?

    /// Whether macOS accepted the shortcut.
    var isOn: Bool { key != nil }

    /// `keyCode` and `modifiers` are Carbon's, like `kVK_ANSI_V` and `cmdKey | shiftKey`. It lasts
    /// as long as the app: nothing takes it back.
    init(keyCode: Int, modifiers: Int, action: @escaping () -> Void) {
        self.action = action
        var pressed = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetEventDispatcherTarget(), { _, _, context in
            guard let context else { return OSStatus(eventNotHandledErr) }
            MainActor.assumeIsolated { Unmanaged<HotKey>.fromOpaque(context).takeUnretainedValue().action() }
            return noErr
        }, 1, &pressed, Unmanaged.passRetained(self).toOpaque(), &handler)
        RegisterEventHotKey(UInt32(keyCode), UInt32(modifiers), EventHotKeyID(signature: 0x434C_4950 /* CLIP */, id: 1),
                            GetEventDispatcherTarget(), 0, &key)
    }
}
