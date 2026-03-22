import SwiftUI
import AppKit
import Combine

// MARK: - App Entry Point

@main
struct ClipAppApp: App {

    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        // No visible scene — the dashboard window is managed by AppDelegate.
        // A Settings scene is not needed; all config lives in the dashboard.
        Settings { EmptyView() }
    }
}

// MARK: - AppDelegate

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {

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

    // Dashboard window
    private var dashboardWindow: NSWindow?

    // State
    private var isSaving = false
    private var cancellables = Set<AnyCancellable>()

    // MARK: - Lifecycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        screenRecorder = ScreenRecorder(circularBuffer: circularBuffer)
        audioCapture   = AudioCapture(circularBuffer: circularBuffer)
        clipExporter   = ClipExporter(circularBuffer: circularBuffer)

        // Always start idle — the user must press Start in the dashboard.
        // This must happen before observeSettings() so the Combine subscription
        // doesn't see it as a "change" and try to stop a non-existent capture.
        AppSettings.shared.isRecordingEnabled = false

        setupStatusItem()
        setupHotkey()
        observeSettings()

        // Show the dashboard so the user can configure and start recording.
        showDashboard()
    }

    func applicationWillTerminate(_ notification: Notification) {
        hotkeyManager.unregister()
        Task { await screenRecorder.stopCapture() }
    }

    // Re-open the dashboard when the Dock icon is clicked (if visible).
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showDashboard()
        return true
    }

    // MARK: - Dashboard window

    @objc func showDashboard() {
        if let w = dashboardWindow {
            // Already exists — just bring it forward
            NSApp.setActivationPolicy(.regular)
            w.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let hosting = NSHostingController(rootView: DashboardView())
        let window = NSWindow(contentViewController: hosting)
        window.title = "ClipApp"
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.setContentSize(NSSize(width: 440, height: 520))
        window.center()
        window.delegate = self

        dashboardWindow = window

        NSApp.setActivationPolicy(.regular)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    // NSWindowDelegate — when the dashboard closes, hide from Dock.
    func windowWillClose(_ notification: Notification) {
        guard (notification.object as? NSWindow) === dashboardWindow else { return }
        dashboardWindow = nil
        NSApp.setActivationPolicy(.accessory)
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

        // Display change → restart capture to pick up the new display
        s.$selectedDisplayID
            .dropFirst()
            .removeDuplicates()
            .debounce(for: .milliseconds(500), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, AppSettings.shared.isRecordingEnabled else { return }
                print("[AppDelegate] Display changed — restarting capture")
                Task {
                    await self.screenRecorder.stopCapture()
                    self.circularBuffer.clear()
                    try? await self.screenRecorder.startCapture()
                }
            }
            .store(in: &cancellables)

        // Audio source toggles or mic device change → update SCK stream config
        Publishers.CombineLatest3(s.$isMicEnabled, s.$isSystemAudioEnabled, s.$selectedMicDeviceUID)
            .dropFirst()
            .debounce(for: .milliseconds(200), scheduler: RunLoop.main)
            .sink { [weak self] mic, sys, _ in
                guard let self, AppSettings.shared.isRecordingEnabled else { return }
                Task { await self.screenRecorder.updateAudioSettings(micEnabled: mic, systemAudioEnabled: sys) }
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
            print("[AppDelegate] Starting screen capture (mic=\(s.isMicEnabled), sys=\(s.isSystemAudioEnabled))...")
            // All audio (system + mic) is now captured through SCK — no AVAudioEngine needed.
            try await screenRecorder.startCapture()
            print("[AppDelegate] Screen capture started.")
            updateMenuBarIcon(recording: true)
            recordingToggleItem?.title = "Pause Recording"
        } catch {
            AppSettings.shared.isRecordingEnabled = false
            updateMenuBarIcon(recording: false)
            recordingToggleItem?.title = "Resume Recording"
            showErrorAlert("Failed to start recording: \(error.localizedDescription)")
        }
    }

    private func stopRecording() async {
        await screenRecorder.stopCapture()
        circularBuffer.clear()
        updateMenuBarIcon(recording: false)
        recordingToggleItem?.title = "Resume Recording"
    }

    // MARK: - Save clip

    @objc private func saveClipNow() {
        guard !isSaving else {
            print("[AppDelegate] Save already in progress, ignoring.")
            return
        }
        isSaving = true
        updateMenuBarIcon(saving: true)

        Task {
            // Guarantee isSaving is always reset, even if exportClip() hangs/crashes.
            defer {
                isSaving = false
                updateMenuBarIcon(recording: AppSettings.shared.isRecordingEnabled)
            }
            do {
                let url = try await clipExporter.exportClip()
                showSaveNotification(url: url)
            } catch {
                print("[AppDelegate] Save failed: \(error)")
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

        // Dashboard
        let dashboard = NSMenuItem(title: "Show Dashboard", action: #selector(showDashboard), keyEquivalent: ",")
        dashboard.target = self
        menu.addItem(dashboard)

        // Open clips folder
        let open = NSMenuItem(title: "Open Clips Folder", action: #selector(menuOpenFolder), keyEquivalent: "")
        open.target = self
        menu.addItem(open)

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

    // MARK: - Status bar icon

    private func updateMenuBarIcon(recording: Bool = false, saving: Bool = false) {
        guard let button = statusItem?.button else { return }
        if saving {
            button.image = NSImage(systemSymbolName: "arrow.down.circle.fill", accessibilityDescription: "Saving")
            button.image?.isTemplate = true
            button.contentTintColor = nil
            button.toolTip = "ClipApp — saving clip\u{2026}"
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
