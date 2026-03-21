# ClipApp 1.0 — macOS Instant Replay for Apple Silicon

A lightweight, menu-bar-only macOS app for instant replay recording on Apple Silicon Macs (M1/M2/M3+).

## Features

- **30-second rolling buffer** (configurable 10–300s) of your screen
- **One-touch save** with Cmd+Shift+S global hotkey
- **Mic + system audio** capture for gameplay/tutorial videos
- **Hardware H.264 encoding** (~3x faster, 20% smaller files than software)
- **No Dock icon** — menu bar only, minimal overhead
- **Zero dependencies** — pure Xcode project, no package managers

## System Requirements

- **macOS 12.3+** (Big Sur, Monterey, Ventura, Sonoma)
- **Apple Silicon Mac** (M1, M2, M3 or newer)
- Microphone + Screen Recording permissions (requested on first launch)

## Installation

1. Download `ClipApp-1.0.zip`
2. Unzip and move `ClipApp.app` to `/Applications`
3. Launch from Applications or Spotlight (Cmd+Space)
4. Grant permissions when prompted

## Usage

1. **Start recording**: Click "Start" in the dashboard or use the menu bar icon
2. **Save a clip**: Press **Cmd+Shift+S** or click "Save Last 30s" in the menu
3. **Adjust settings**: Cmd+, opens preferences (duration, audio sources, hotkey)
4. Clips save to `~/Movies/Clips/` as `.mov` files

## Audio

- **Microphone**: Capture your voice or gaming headset mic
- **System audio**: Capture game/app audio playing on your Mac
- Both can be toggled independently in settings

## Known Limitations

- Requires explicit Screen Recording + Microphone permissions (macOS security)
- System audio capture requires the default output device to be running
- Non-Apple-Silicon Macs are not supported (no hardware H.264 encoder)

## Keyboard Shortcuts

| Action | Shortcut |
|--------|----------|
| Save clip | Cmd+Shift+S (default, customizable) |
| Settings | Cmd+, |
| Quit | Cmd+Q |

## Version History

### 1.0 (2026-03-21)

- Initial release
- Per-track circular buffer with independent eviction (prevents cross-timeline data loss)
- Synchronous SCK processing (fixes system audio dropout)
- Apple Silicon host-time conversion fix (30s clips instead of 77s)
- Mic PTS normalization for audio/video sync
- Dashboard UI with device selection and settings
- Full mic + system audio support

## Architecture

```
SCStream (ScreenCaptureKit)
    ↓ H.264 + host-time PTS
VideoToolbox Encoder
    ↓
Circular Buffer (per-track eviction, 30s window)
    ↑
AVAudioEngine (mic tap)
CoreAudio IOProc (system audio)
    ↓
User presses hotkey / menu
    ↓
Drain → AVAssetWriter mux → ~/.mov
```

## Troubleshooting

**No audio in clips?**
- Check that Microphone and System Audio are enabled in settings
- Verify permissions in System Settings > Privacy > Microphone/Screen Recording
- System audio requires app/game audio to be playing through the default output device

**Video only at beginning?**
- Ensure you're using the latest version (1.0+)
- Check Xcode logs for PTS range values if audio/video misalignment persists

**High CPU usage?**
- This is normal during recording (H.264 encoding). Usage drops when idle.
- Reduce clip duration in settings if needed.

## License

Proprietary. All rights reserved.

## Support

For issues or feedback, check the source code on GitHub or contact the developer.
