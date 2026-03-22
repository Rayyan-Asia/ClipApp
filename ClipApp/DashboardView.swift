import SwiftUI
import AppKit
import Carbon

// MARK: - Dashboard (main window shown on launch)

struct DashboardView: View {
    @ObservedObject private var settings = AppSettings.shared
    @State private var micDevices: [(uid: String, name: String)] = AudioCapture.availableInputDevices()
    @State private var displays: [(id: CGDirectDisplayID, name: String, width: Int, height: Int)] = []

    var body: some View {
        VStack(spacing: 0) {
            // ── Recording status / toggle ──────────────────────
            recordingHeader
                .padding(.horizontal, 24)
                .padding(.top, 24)
                .padding(.bottom, 16)

            Divider()

            // ── Settings ───────────────────────────────────────
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    recordingSection
                    audioSection
                    hotkeySection
                }
                .padding(24)
            }
        }
        .frame(width: 440, height: 520)
    }

    // MARK: - Recording header

    private var recordingHeader: some View {
        HStack(spacing: 16) {
            // Status indicator
            Circle()
                .fill(settings.isRecordingEnabled ? Color.red : Color.secondary.opacity(0.3))
                .frame(width: 12, height: 12)
                .overlay(
                    Circle()
                        .stroke(settings.isRecordingEnabled ? Color.red.opacity(0.4) : Color.clear, lineWidth: 4)
                )
                .animation(.easeInOut(duration: 0.3), value: settings.isRecordingEnabled)

            VStack(alignment: .leading, spacing: 2) {
                Text(settings.isRecordingEnabled ? "Recording" : "Idle")
                    .font(.headline)
                Text(settings.isRecordingEnabled
                     ? "Keeping last \(Int(settings.windowDuration))s — \(settings.hotkeyDisplayString) to save"
                     : "Press Start to begin capturing")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button(action: { settings.isRecordingEnabled.toggle() }) {
                HStack(spacing: 6) {
                    Image(systemName: settings.isRecordingEnabled ? "stop.fill" : "play.fill")
                    Text(settings.isRecordingEnabled ? "Stop" : "Start")
                }
                .frame(width: 90)
            }
            .controlSize(.large)
            .buttonStyle(.borderedProminent)
            .tint(settings.isRecordingEnabled ? .red : .accentColor)
        }
    }

    // MARK: - Recording settings section

    private var recordingSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                // Clip length
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Clip length")
                        Spacer()
                        Text("\(Int(settings.windowDuration)) seconds")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    Slider(value: $settings.windowDuration, in: 10...300, step: 5) {
                        EmptyView()
                    } minimumValueLabel: {
                        Text("10s").font(.caption).foregroundStyle(.secondary)
                    } maximumValueLabel: {
                        Text("5m").font(.caption).foregroundStyle(.secondary)
                    }
                }

                Divider()

                // Display selection
                VStack(alignment: .leading, spacing: 4) {
                    Group {
                        if displays.isEmpty {
                            HStack {
                                Text("Display")
                                Spacer()
                                ProgressView()
                                    .controlSize(.small)
                            }
                        } else {
                            Picker("Display", selection: Binding<UInt32>(
                                get: { settings.selectedDisplayID },
                                set: { newVal in
                                    guard newVal != settings.selectedDisplayID else { return }
                                    settings.selectedDisplayID = newVal
                                }
                            )) {
                                Text("Auto (Primary)").tag(UInt32(0))
                                ForEach(displays, id: \.id) { d in
                                    Text(d.name).tag(d.id)
                                }
                            }
                        }
                    }
                    .onAppear { refreshDisplays() }

                    HStack(spacing: 6) {
                        Image(systemName: "info.circle")
                            .foregroundStyle(.secondary)
                        Text("Changing display will restart the capture.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Divider()

                // Save location
                VStack(alignment: .leading, spacing: 6) {
                    Text("Save location")
                    HStack {
                        Image(systemName: "folder")
                            .foregroundStyle(.secondary)
                        Text(settings.outputDirectory.abbreviatingWithTilde)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        Button("Choose\u{2026}") { chooseDirectory() }
                    }
                    Button("Reset to default") {
                        settings.outputDirectory = AppSettings.defaultOutputDirectory
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.accentColor)
                    .font(.callout)
                }
            }
            .padding(4)
        } label: {
            Label("Recording", systemImage: "record.circle")
                .font(.headline)
        }
    }

    // MARK: - Audio settings section

    private var audioSection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                Toggle("Microphone", isOn: $settings.isMicEnabled)

                if settings.isMicEnabled {
                    Picker("Input device", selection: $settings.selectedMicDeviceUID) {
                        Text("System Default").tag("default")
                        ForEach(micDevices, id: \.uid) { device in
                            Text(device.name).tag(device.uid)
                        }
                    }
                    .onAppear { refreshMicDevices() }
                    .onChange(of: settings.isMicEnabled) { _ in refreshMicDevices() }
                }

                Toggle("System audio", isOn: $settings.isSystemAudioEnabled)

                HStack(spacing: 6) {
                    Image(systemName: "info.circle")
                        .foregroundStyle(.secondary)
                    Text("Changes apply immediately without clearing the buffer.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.top, 4)
            }
            .padding(4)
        } label: {
            Label("Audio", systemImage: "waveform")
                .font(.headline)
        }
    }

    private func refreshMicDevices() {
        micDevices = AudioCapture.availableInputDevices()
    }

    private func refreshDisplays() {
        Task {
            displays = await ScreenRecorder.availableDisplays()
        }
    }

    // MARK: - Hotkey settings section

    private var hotkeySection: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Save clip shortcut")
                    Spacer()
                    HotkeyRecorderView(
                        keyCode: $settings.hotkeyKeyCode,
                        modifiers: $settings.hotkeyModifiers
                    )
                    .frame(width: 160, height: 28)
                }

                HStack {
                    Spacer()
                    Button("Reset to default (\u{2318}\u{21E7}S)") {
                        settings.hotkeyKeyCode   = 1               // kVK_ANSI_S
                        settings.hotkeyModifiers = UInt32(cmdKey | shiftKey)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.accentColor)
                    .font(.callout)
                }

                HStack(spacing: 6) {
                    Image(systemName: "info.circle")
                        .foregroundStyle(.secondary)
                    Text("The shortcut works system-wide even when other apps are focused.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.top, 4)
            }
            .padding(4)
        } label: {
            Label("Hotkey", systemImage: "keyboard")
                .font(.headline)
        }
    }

    // MARK: - Helpers

    private func chooseDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Select"
        panel.message = "Choose a folder for saved clips"
        panel.directoryURL = settings.outputDirectory

        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK, let url = panel.url {
            settings.outputDirectory = url
        }
    }
}

// MARK: - URL helper (shared)

extension URL {
    /// Replaces the home-directory prefix with ~ for display.
    var abbreviatingWithTilde: String {
        path.replacingOccurrences(
            of: FileManager.default.homeDirectoryForCurrentUser.path,
            with: "~"
        )
    }
}
