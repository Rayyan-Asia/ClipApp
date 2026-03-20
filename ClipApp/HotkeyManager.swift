import Foundation
import Carbon
import AppKit

/// Registers a global hotkey (Cmd+Shift+S) using the Carbon Event Manager.
/// When triggered, fires the provided callback on the main queue.
final class HotkeyManager {

    // MARK: - Properties

    private var hotKeyRef: EventHotKeyRef?
    private var eventHandlerRef: EventHandlerRef?
    private let handler: @MainActor () -> Void

    // MARK: - Hotkey identity

    private let hotkeyID = EventHotKeyID(signature: fourCC("CLPA"), id: 1)

    // MARK: - Init / Deinit

    init(handler: @escaping @MainActor () -> Void) {
        self.handler = handler
    }

    deinit {
        unregister()
    }

    // MARK: - Public API

    /// Register the hotkey using values from AppSettings.
    func register() {
        let s = AppSettings.shared
        register(keyCode: s.hotkeyKeyCode, modifiers: s.hotkeyModifiers)
    }

    /// Register with explicit key code + Carbon modifier mask.
    func register(keyCode: UInt32, modifiers: UInt32) {
        // Install the Carbon event handler once; it lives for the app's lifetime.
        if eventHandlerRef == nil {
            var eventSpec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                          eventKind: UInt32(kEventHotKeyPressed))
            let selfPtr = Unmanaged.passRetained(self).toOpaque()

            InstallEventHandler(
                GetApplicationEventTarget(),
                { (_, event, userData) -> OSStatus in
                    guard let userData else { return OSStatus(eventNotHandledErr) }
                    var receivedID = EventHotKeyID()
                    GetEventParameter(event,
                                      EventParamName(kEventParamDirectObject),
                                      EventParamType(typeEventHotKeyID),
                                      nil,
                                      MemoryLayout<EventHotKeyID>.size,
                                      nil,
                                      &receivedID)
                    if receivedID.signature == fourCC("CLPA") && receivedID.id == 1 {
                        let mgr = Unmanaged<HotkeyManager>.fromOpaque(userData).takeUnretainedValue()
                        DispatchQueue.main.async {
                            Task { @MainActor in mgr.handler() }
                        }
                        return noErr
                    }
                    return OSStatus(eventNotHandledErr)
                },
                1,
                &eventSpec,
                selfPtr,
                &eventHandlerRef
            )
        }

        // Unregister any previous hotkey before registering the new one.
        if let hk = hotKeyRef {
            UnregisterEventHotKey(hk)
            hotKeyRef = nil
        }

        RegisterEventHotKey(keyCode, modifiers, hotkeyID, GetApplicationEventTarget(), 0, &hotKeyRef)
    }

    /// Update the registered hotkey without reinstalling the event handler.
    func reregister(keyCode: UInt32, modifiers: UInt32) {
        register(keyCode: keyCode, modifiers: modifiers)
    }

    func unregister() {
        if let hk = hotKeyRef {
            UnregisterEventHotKey(hk)
            hotKeyRef = nil
        }
        if let eh = eventHandlerRef {
            RemoveEventHandler(eh)
            eventHandlerRef = nil
        }
    }
}

// MARK: - FourCC helper

private func fourCC(_ string: String) -> OSType {
    var result: OSType = 0
    for scalar in string.unicodeScalars.prefix(4) {
        result = (result << 8) | OSType(scalar.value)
    }
    return result
}
