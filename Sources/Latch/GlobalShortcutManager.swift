import Carbon
import LatchCore

/// A Carbon hot key for the lock shortcut: it needs no permission and fires whichever app has focus.
/// While locked the tap drops the physical keys before Carbon sees them, and the shortcut only ever
/// locks, so a posted ⌃⌥L can't unlock.
@MainActor
final class GlobalShortcutManager {
    private static let signature: OSType = 0x4C54_4348  // "LTCH"
    private static let lockID: UInt32 = 1
    private var handler: EventHandlerRef?
    private var registered: EventHotKeyRef?
    private var down = false
    var onPress: (() -> Void)?

    func install() throws {
        guard handler == nil else { return }
        var events = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))
        ]
        let pointer = Unmanaged.passUnretained(self).toOpaque()
        let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, data in
            guard let data, let event else { return OSStatus(eventNotHandledErr) }
            var identifier = EventHotKeyID()
            let result = GetEventParameter(event, EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &identifier)
            guard result == noErr, identifier.signature == GlobalShortcutManager.signature,
                  identifier.id == GlobalShortcutManager.lockID else { return OSStatus(eventNotHandledErr) }
            // Carbon delivers this application event on the main thread.
            MainActor.assumeIsolated {
                let manager = Unmanaged<GlobalShortcutManager>.fromOpaque(data).takeUnretainedValue()
                manager.keyEvent(released: GetEventKind(event) == UInt32(kEventHotKeyReleased))
            }
            return noErr
        }, events.count, &events, pointer, &handler)
        guard status == noErr else { throw ShortcutError.install(status) }
    }

    /// The tap drops the shortcut's own key-up once the lock is on, so Carbon never sees the release
    /// and the next press would be taken for a repeat (QA S1). Called whenever a lock starts or ends.
    func resetPressState() { down = false }

    /// A press counts once until its release; key repeat sends more presses.
    func keyEvent(released: Bool) {
        if released {
            down = false
        } else if !down {
            down = true
            onPress?()
        }
    }

    func register(_ shortcut: Shortcut) throws {
        guard registered == nil else { return }
        var modifiers: UInt32 = 0
        if shortcut.control { modifiers |= UInt32(controlKey) }
        if shortcut.option { modifiers |= UInt32(optionKey) }
        if shortcut.command { modifiers |= UInt32(cmdKey) }
        if shortcut.shift { modifiers |= UInt32(shiftKey) }
        var ref: EventHotKeyRef?
        let result = RegisterEventHotKey(shortcut.keyCode, modifiers, EventHotKeyID(signature: Self.signature, id: Self.lockID),
                                         GetApplicationEventTarget(), 0, &ref)
        guard result == noErr, let ref else { throw ShortcutError.taken(result) }
        registered = ref
    }
}

enum ShortcutError: Error {
    case install(OSStatus)
    case taken(OSStatus)
}
