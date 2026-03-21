import SwiftUI
import AppKit
import Carbon

// MARK: - Root preferences window

struct SettingsView: View {
    var body: some View {
        TabView {
            RecordingSettingsTab()
                .tabItem { Label("Recording", systemImage: "record.circle") }

            AudioSettingsTab()
                .tabItem { Label("Audio", systemImage: "waveform") }

            HotkeySettingsTab()
                .tabItem { Label("Hotkey", systemImage: "keyboard") }
        }
        .padding(20)
        .frame(width: 420)
    }
}

// MARK: - Tab 1: Recording

private struct RecordingSettingsTab: View {
    @ObservedObject private var settings = AppSettings.shared

    var body: some View {
        Form {
            Section {
                Toggle("Enable recording", isOn: $settings.isRecordingEnabled)
                    .help("Pause or resume continuous background recording.")
            }

            Section("Buffer") {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Clip length")
                        Spacer()
                        Text("\(Int(settings.windowDuration)) seconds")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                    Slider(
                        value: $settings.windowDuration,
                        in: 10...300,
                        step: 5
                    ) {
                        EmptyView()
                    } minimumValueLabel: {
                        Text("10s").font(.caption).foregroundStyle(.secondary)
                    } maximumValueLabel: {
                        Text("5m").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .help("How many seconds of footage to keep in the rolling buffer.")
            }

            Section("Save location") {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Image(systemName: "folder")
                            .foregroundStyle(.secondary)
                        Text(settings.outputDirectory.abbreviatingWithTilde)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        Button("Choose…") { chooseDirectory() }
                    }

                    Button("Reset to default") {
                        settings.outputDirectory = AppSettings.defaultOutputDirectory
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(Color.accentColor)
                    .font(.callout)
                }
            }
        }
        .groupedFormStyle()
    }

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

// MARK: - Tab 2: Audio

private struct AudioSettingsTab: View {
    @ObservedObject private var settings = AppSettings.shared

    var body: some View {
        Form {
            Section("Sources") {
                Toggle("Microphone", isOn: $settings.isMicEnabled)
                    .help("Capture audio from your default input device.")

                Toggle("System audio", isOn: $settings.isSystemAudioEnabled)
                    .help("Capture audio played through your speakers / headphones.")
            }

            Section {
                HStack(spacing: 6) {
                    Image(systemName: "info.circle")
                        .foregroundStyle(.secondary)
                    Text("Changes apply immediately — the current buffer is preserved.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .groupedFormStyle()
    }
}

// MARK: - Tab 3: Hotkey

private struct HotkeySettingsTab: View {
    @ObservedObject private var settings = AppSettings.shared

    var body: some View {
        Form {
            Section("Save clip shortcut") {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Shortcut")
                        Spacer()
                        HotkeyRecorderView(
                            keyCode: $settings.hotkeyKeyCode,
                            modifiers: $settings.hotkeyModifiers
                        )
                        .frame(width: 160, height: 28)
                    }
                    .help("Click the field, then press the key combination you want to use.")

                    HStack {
                        Spacer()
                        Button("Reset to default (⌘⇧S)") {
                            settings.hotkeyKeyCode   = 1               // kVK_ANSI_S
                            settings.hotkeyModifiers = UInt32(cmdKey | shiftKey)
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(Color.accentColor)
                        .font(.callout)
                    }
                }
            }

            Section {
                HStack(spacing: 6) {
                    Image(systemName: "info.circle")
                        .foregroundStyle(.secondary)
                    Text("The shortcut works system-wide even when other apps are focused.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .groupedFormStyle()
    }
}

// MARK: - Compatibility helpers

private extension View {
    /// Applies `.formStyle(.grouped)` on macOS 13+; no-op on 12.
    @ViewBuilder func groupedFormStyle() -> some View {
        if #available(macOS 13.0, *) {
            self.formStyle(.grouped)
        } else {
            self
        }
    }
}

// abbreviatingWithTilde is defined in DashboardView.swift as an internal extension.

// MARK: - Preview

#Preview {
    SettingsView()
}
