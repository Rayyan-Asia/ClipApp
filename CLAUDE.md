# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Build & Run

This is a pure Xcode project — no package manager, no SPM dependencies.

```bash
# Debug build (command line)
xcodebuild -project ClipApp.xcodeproj -scheme ClipApp -configuration Debug build

# Release build
xcodebuild -project ClipApp.xcodeproj -scheme ClipApp -configuration Release build

# Open in Xcode (preferred for iterating)
open ClipApp.xcodeproj
```

There are no automated tests. The app requires macOS 12.3+ and Apple Silicon for the hardware H.264 encoder.

**Required permissions** (granted at first run via System Settings):
- Screen Recording
- Microphone

## Architecture

The app is a menu-bar-only macOS app (`LSUIElement = true`, no Dock icon). It runs a continuous capture pipeline in the background and saves the last N seconds on a global hotkey.

### Data flow

```
SCStream (ScreenCaptureKit)
    → VTCompressionSession (H.264, M1 hardware)
    → CircularBuffer (rolling window, thread-safe)
                        ↑
AVAudioEngine (mic tap) ─┤
CoreAudio IOProc (system audio tap) ─┘

Hotkey / menu trigger
    → ClipExporter drains CircularBuffer
    → AVAssetWriter muxes → ~/Movies/Clips/<timestamp>.mov
```

### File roles

| File | Role |
|---|---|
| `CircularBuffer.swift` | Thread-safe rolling store of `CMSampleBuffer`s by track (video/mic/system). Evicts by PTS. `windowDuration` is mutable live. |
| `ScreenRecorder.swift` | ScreenCaptureKit stream → VideoToolbox H.264 encode → CircularBuffer. `@MainActor`. |
| `AudioCapture.swift` | AVAudioEngine mic tap + CoreAudio IOProc on default output device. `startCapture(micEnabled:systemAudioEnabled:)` / `restart(...)`. |
| `ClipExporter.swift` | Drains CircularBuffer, writes `.mov` via `AVAssetWriter`. Video is passthrough (already H.264); audio is encoded PCM→AAC. Reads `AppSettings.shared.outputDirectory`. |
| `HotkeyManager.swift` | Carbon `RegisterEventHotKey`. Carbon event handler installed once; hotkey can be swapped with `reregister(keyCode:modifiers:)`. |
| `AppSettings.swift` | `ObservableObject` singleton over `UserDefaults`. All user-configurable values as `@Published` vars. Hotkey display string helpers live here. |
| `HotkeyRecorderView.swift` | `NSViewRepresentable` wrapping a custom `NSView` that captures key combinations. Click-to-record interaction. |
| `SettingsView.swift` | SwiftUI preferences window (3 tabs: Recording, Audio, Hotkey). Opened via Cmd+, or menu item. |
| `ClipAppApp.swift` | `@main` entry, `AppDelegate`. Wires pipeline, owns Combine subscriptions that react to settings changes. |

### Settings → pipeline reactivity (Combine, in AppDelegate)

| Setting changed | Effect |
|---|---|
| `windowDuration` | `circularBuffer.windowDuration = newVal` — live, no buffer clear |
| `isRecordingEnabled` | Start or stop screen + audio capture |
| `isMicEnabled` / `isSystemAudioEnabled` | `audioCapture.restart(micEnabled:systemAudioEnabled:)` (debounced 200 ms) |
| `hotkeyKeyCode` / `hotkeyModifiers` | `hotkeyManager.reregister(keyCode:modifiers:)` (debounced 300 ms) |
| `outputDirectory` | No action — read fresh on each export |

### Key constraints

- **App Sandbox is disabled** (`com.apple.security.app-sandbox = false`) — required for the CoreAudio IOProc system-audio tap. Enabling sandbox would break system audio capture and require an Audio Server plug-in instead.
- `VTCompressionSession` is created with `kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder = true` — will fail on non-Apple-Silicon hardware.
- `ScreenRecorder` is `@MainActor`; frame encoding dispatches back to MainActor via a `Task`. The `StreamOutput` SCStreamOutput bridge is `nonisolated`.
- `CircularBuffer` uses `NSLock` directly (not `actor`) because it is called from both MainActor and background audio callbacks.
- Clip files are named `Clip_<yyyy-MM-dd_HH-mm-ss>.mov` and saved to `AppSettings.shared.outputDirectory` (default: `~/Movies/Clips/`).
