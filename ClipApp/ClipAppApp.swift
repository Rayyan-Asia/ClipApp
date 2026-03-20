import SwiftUI
import AppKit
import Combine

// MARK: - App Entry Point

@main
struct ClipAppApp: App {

    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        // Preferences window — opens via Cmd+, or via the menu item below
        Settings {
            SettingsView()
        }
    }
}

// MARK: - AppDelegate

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {

    // Core pipeline
    private let circularBuffer = CircularBuffer(windowDuration: AppSettings.shared.windowDuration)
    private var screenRecorder: ScreenRecorder!
    private var audioCapture: AudioCapture!
    private var clipExporter: ClipExporter!
    private var hotkeyManager: HotkeyManager!

    // Menu bar
    private var statusItem: NSStatusItem?
    private var saveMenuItem: NSMenuItem?
    private var recordingToggleItem: NSMenuItem?

    // State
    private var isSaving = false
    private var cancellables = Set<AnyCancellable>()

    // MARK: - Lifecycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        screenRecorder = ScreenRecorder(circularBuffer: circularBuffer)
        audioCapture   = AudioCapture(circularBuffer: circularBuffer)
        clipExporter   = ClipExporter(circularBuffer: circularBuffer)

        setupStatusItem()
        setupHotkey()
        observeSettings()

        if AppSettings.shared.isRecordingEnabled {
            Task { await startRecording() }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        hotkeyManager.unregister()
        Task { await screenRecorder.stopCapture() }
        audioCapture.stopCapture()
    }

    // MARK: - Settings observation (Combine)

    private func observeSettings() {
        let s = AppSettings.shared

        // Buffer duration → update CircularBuffer live
        s.$windowDuration
            .dropFirst()
            .sink { [weak self] newVal in
                self?.circularBuffer.windowDuration = newVal
                self?.rebuildMenu()        // update "Save Last Xs" label
            }
            .store(in: &cancellables)

        // Recording enabled toggle → start/stop capture
        s.$isRecordingEnabled
            .dropFirst()
            .sink { [weak self] enabled in
                guard let self else { return }
                Task {
                    if enabled {
                        await self.startRecording()
                    } else {
                        await self.stopRecording()
                    }
                }
            }
            .store(in: &cancellables)

        // Audio source toggles → restart audio with new flags
        Publishers.CombineLatest(s.$isMicEnabled, s.$isSystemAudioEnabled)
            .dropFirst()
            .debounce(for: .milliseconds(200), scheduler: RunLoop.main)
            .sink { [weak self] mic, sys in
                guard let self, AppSettings.shared.isRecordingEnabled else { return }
                try? self.audioCapture.restart(micEnabled: mic, systemAudioEnabled: sys)
            }
            .store(in: &cancellables)

        // Hotkey change → re-register
        Publishers.CombineLatest(s.$hotkeyKeyCode, s.$hotkeyModifiers)
            .dropFirst()
            .debounce(for: .milliseconds(300), scheduler: RunLoop.main)
            .sink { [weak self] kc, mods in
                self?.hotkeyManager.reregister(keyCode: kc, modifiers: mods)
                self?.rebuildMenu()        // update displayed shortcut label
            }
            .store(in: &cancellables)
    }

    // MARK: - Recording

    private func startRecording() async {
        do {
            let s = AppSettings.shared
            try await screenRecorder.startCapture()
            try audioCapture.startCapture(
                micEnabled: s.isMicEnabled,
                systemAudioEnabled: s.isSystemAudioEnabled
            )
            updateMenuBarIcon(recording: true)
            recordingToggleItem?.title = "Pause Recording"
        } catch {
            showErrorAlert("Failed to start recording: \(error.localizedDescription)")
            updateMenuBarIcon(recording: false)
        }
    }

    private func stopRecording() async {
        await screenRecorder.stopCapture()
        audioCapture.stopCapture()
        updateMenuBarIcon(recording: false)
        recordingToggleItem?.title = "Resume Recording"
    }

    // MARK: - Save clip

    @objc private func saveClipNow() {
        guard !isSaving else { return }
        isSaving = true
        updateMenuBarIcon(saving: true)

        Task {
            do {
                let url = try await clipExporter.exportClip()
                isSaving = false
                updateMenuBarIcon(recording: AppSettings.shared.isRecordingEnabled)
                showSaveNotification(url: url)
            } catch {
                isSaving = false
                updateMenuBarIcon(recording: AppSettings.shared.isRecordingEnabled)
                showErrorAlert("Save failed: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Hotkey

    private func setupHotkey() {
        hotkeyManager = HotkeyManager { [weak self] in self?.saveClipNow() }
        hotkeyManager.register()      // reads keyCode + modifiers from AppSettings
    }

    // MARK: - Status item / menu

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        rebuildMenu()
        updateMenuBarIcon(recording: false)
    }

    private func rebuildMenu() {
        let s = AppSettings.shared
        let menu = NSMenu()

        // App header
        let title = NSMenuItem(title: "ClipApp", action: nil, keyEquivalent: "")
        title.isEnabled = false
        menu.addItem(title)
        menu.addItem(.separator())

        // Save clip
        let hotkeyLabel = s.hotkeyDisplayString
        let duration = Int(s.windowDuration)
        let save = NSMenuItem(
            title: "Save Last \(duration)s  \(hotkeyLabel)",
            action: #selector(saveClipNow),
            keyEquivalent: ""
        )
        save.target = self
        menu.addItem(save)
        saveMenuItem = save

        // Pause / Resume
        let isRecording = s.isRecordingEnabled
        let toggle = NSMenuItem(
            title: isRecording ? "Pause Recording" : "Resume Recording",
            action: #selector(menuToggleRecording),
            keyEquivalent: ""
        )
        toggle.target = self
        menu.addItem(toggle)
        recordingToggleItem = toggle

        menu.addItem(.separator())

        // Open clips folder
        let open = NSMenuItem(title: "Open Clips Folder", action: #selector(menuOpenFolder), keyEquivalent: "")
        open.target = self
        menu.addItem(open)

        // Preferences
        let prefs = NSMenuItem(title: "Preferences…", action: #selector(menuOpenPreferences), keyEquivalent: ",")
        prefs.target = self
        menu.addItem(prefs)

        menu.addItem(.separator())

        menu.addItem(NSMenuItem(title: "Quit ClipApp", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))

        statusItem?.menu = menu
    }

    @objc private func menuToggleRecording() {
        AppSettings.shared.isRecordingEnabled.toggle()
    }

    @objc private func menuOpenFolder() {
        let dir = AppSettings.shared.outputDirectory
        // Create the folder if it doesn't exist yet so Finder can open it
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        NSWorkspace.shared.open(dir)
    }

    @objc private func menuOpenPreferences() {
        NSApp.activate(ignoringOtherApps: true)
        if #available(macOS 13, *) {
            NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
        } else {
            NSApp.sendAction(Selector(("showPreferencesWindow:")), to: nil, from: nil)
        }
    }

    // MARK: - Status bar icon

    private func updateMenuBarIcon(recording: Bool = false, saving: Bool = false) {
        guard let button = statusItem?.button else { return }
        if saving {
            button.image = NSImage(systemSymbolName: "arrow.down.circle.fill", accessibilityDescription: "Saving")
            button.image?.isTemplate = true
            button.contentTintColor = nil
            button.toolTip = "ClipApp — saving clip…"
        } else if recording {
            button.image = NSImage(systemSymbolName: "record.circle.fill", accessibilityDescription: "Recording")
            button.image?.isTemplate = false
            button.contentTintColor = .systemRed
            button.toolTip = "ClipApp — recording (\(AppSettings.shared.hotkeyDisplayString) to save)"
        } else {
            button.image = NSImage(systemSymbolName: "record.circle", accessibilityDescription: "Idle")
            button.image?.isTemplate = true
            button.contentTintColor = nil
            button.toolTip = "ClipApp — paused"
        }
    }

    // MARK: - Notifications / Alerts

    private func showSaveNotification(url: URL) {
        let content = UNMutableNotificationContent()
        content.title = "Clip saved"
        content.body = url.lastPathComponent
        content.sound = .default
        let req = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req)
    }

    private func showErrorAlert(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "ClipApp Error"
        alert.informativeText = message
        alert.alertStyle = .warning
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}

// MARK: - UNUserNotificationCenter import

import UserNotifications
