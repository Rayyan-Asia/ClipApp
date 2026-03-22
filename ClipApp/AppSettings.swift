import Foundation
import Carbon
import Combine

/// Single source of truth for all user-configurable settings.
/// Backed by UserDefaults; changes are published via Combine.
final class AppSettings: ObservableObject {

    static let shared = AppSettings()

    // MARK: - Recording

    @Published var isRecordingEnabled: Bool {
        didSet { ud.set(isRecordingEnabled, forKey: K.isRecordingEnabled) }
    }

    /// Buffer window in seconds (10 – 300).
    @Published var windowDuration: Double {
        didSet { ud.set(windowDuration, forKey: K.windowDuration) }
    }

    @Published var outputDirectory: URL {
        didSet { ud.set(outputDirectory.path, forKey: K.outputDirectory) }
    }

    /// CGDirectDisplayID of the display to capture, or 0 for "auto" (primary).
    @Published var selectedDisplayID: UInt32 {
        didSet { ud.set(Int(selectedDisplayID), forKey: K.selectedDisplayID) }
    }

    // MARK: - Audio

    @Published var isMicEnabled: Bool {
        didSet { ud.set(isMicEnabled, forKey: K.isMicEnabled) }
    }

    @Published var isSystemAudioEnabled: Bool {
        didSet { ud.set(isSystemAudioEnabled, forKey: K.isSystemAudioEnabled) }
    }

    /// UID of the selected mic device, or `nil` / `"default"` for the system default.
    @Published var selectedMicDeviceUID: String {
        didSet { ud.set(selectedMicDeviceUID, forKey: K.selectedMicDeviceUID) }
    }

    // MARK: - Hotkey

    /// Carbon virtual key code (kVK_*). Default: 1 = 'S'
    @Published var hotkeyKeyCode: UInt32 {
        didSet { ud.set(Int(hotkeyKeyCode), forKey: K.hotkeyKeyCode) }
    }

    /// Carbon modifier mask (cmdKey | shiftKey | …). Default: ⌘⇧
    @Published var hotkeyModifiers: UInt32 {
        didSet { ud.set(Int(hotkeyModifiers), forKey: K.hotkeyModifiers) }
    }

    // MARK: - Derived

    var hotkeyDisplayString: String {
        Self.displayString(keyCode: hotkeyKeyCode, carbonModifiers: hotkeyModifiers)
    }

    static var defaultOutputDirectory: URL {
        let movies = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first!
        return movies.appendingPathComponent("Clips")
    }

    // MARK: - Init

    private let ud = UserDefaults.standard

    private init() {
        isRecordingEnabled   = ud.object(forKey: K.isRecordingEnabled)   as? Bool   ?? false
        windowDuration       = ud.object(forKey: K.windowDuration)       as? Double ?? 30.0
        isMicEnabled         = ud.object(forKey: K.isMicEnabled)         as? Bool   ?? true
        isSystemAudioEnabled = ud.object(forKey: K.isSystemAudioEnabled) as? Bool   ?? true
        selectedMicDeviceUID = ud.string(forKey: K.selectedMicDeviceUID) ?? "default"
        selectedDisplayID    = UInt32(ud.object(forKey: K.selectedDisplayID) as? Int ?? 0)

        if let path = ud.string(forKey: K.outputDirectory) {
            outputDirectory = URL(fileURLWithPath: path)
        } else {
            outputDirectory = Self.defaultOutputDirectory
        }

        // Default hotkey: Cmd+Shift+S
        let savedKC   = ud.object(forKey: K.hotkeyKeyCode)   as? Int
        let savedMods = ud.object(forKey: K.hotkeyModifiers) as? Int
        hotkeyKeyCode   = UInt32(savedKC   ?? 1)                         // kVK_ANSI_S
        hotkeyModifiers = UInt32(savedMods ?? (cmdKey | shiftKey))
    }

    // MARK: - Hotkey display helpers

    static func displayString(keyCode: UInt32, carbonModifiers: UInt32) -> String {
        var s = ""
        let m = Int(carbonModifiers)
        if m & controlKey != 0 { s += "⌃" }
        if m & optionKey  != 0 { s += "⌥" }
        if m & shiftKey   != 0 { s += "⇧" }
        if m & cmdKey     != 0 { s += "⌘" }
        s += keyCodeCharacter(keyCode)
        return s
    }

    /// Maps Carbon / HID virtual key codes to printable labels.
    static func keyCodeCharacter(_ kc: UInt32) -> String {
        let table: [UInt32: String] = [
            0: "A", 1: "S", 2: "D", 3: "F", 4: "H", 5: "G", 6: "Z", 7: "X",
            8: "C", 9: "V", 11: "B", 12: "Q", 13: "W", 14: "E", 15: "R",
            16: "Y", 17: "T", 18: "1", 19: "2", 20: "3", 21: "4", 22: "6",
            23: "5", 24: "=", 25: "9", 26: "7", 27: "-", 28: "8", 29: "0",
            30: "]", 31: "O", 32: "U", 33: "[", 34: "I", 35: "P",
            37: "L", 38: "J", 39: "'", 40: "K", 41: ";", 42: "\\", 43: ",",
            44: "/", 45: "N", 46: "M", 47: ".", 48: "⇥", 49: "Space",
            51: "⌫", 53: "⎋", 96: "F5", 97: "F6", 98: "F7", 99: "F3",
            100: "F8", 101: "F9", 103: "F11", 109: "F10", 111: "F12",
            115: "↖", 116: "⇞", 117: "⌦", 118: "F4", 119: "↘", 120: "F2",
            121: "⇟", 122: "F1", 123: "←", 124: "→", 125: "↓", 126: "↑",
        ]
        return table[kc] ?? "(\(kc))"
    }

    // MARK: - UserDefaults keys

    private enum K {
        static let isRecordingEnabled   = "isRecordingEnabled"
        static let windowDuration       = "windowDuration"
        static let outputDirectory      = "outputDirectory"
        static let isMicEnabled         = "isMicEnabled"
        static let isSystemAudioEnabled = "isSystemAudioEnabled"
        static let selectedMicDeviceUID = "selectedMicDeviceUID"
        static let selectedDisplayID    = "selectedDisplayID"
        static let hotkeyKeyCode        = "hotkeyKeyCode"
        static let hotkeyModifiers      = "hotkeyModifiers"
    }
}

// MARK: - NSEvent modifier → Carbon modifier conversion (used by HotkeyRecorderView)

import AppKit

extension AppSettings {
    static func carbonModifiers(from nsFlags: NSEvent.ModifierFlags) -> UInt32 {
        var result: UInt32 = 0
        if nsFlags.contains(.command) { result |= UInt32(cmdKey) }
        if nsFlags.contains(.shift)   { result |= UInt32(shiftKey) }
        if nsFlags.contains(.option)  { result |= UInt32(optionKey) }
        if nsFlags.contains(.control) { result |= UInt32(controlKey) }
        return result
    }
}
