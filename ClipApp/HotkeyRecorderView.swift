import AppKit
import SwiftUI
import Carbon

// MARK: - SwiftUI wrapper

/// A control that, when clicked, captures the next key combination pressed
/// and writes it back to the provided bindings.
struct HotkeyRecorderView: NSViewRepresentable {
    @Binding var keyCode: UInt32
    @Binding var modifiers: UInt32

    func makeNSView(context: Context) -> HotkeyField {
        let field = HotkeyField()
        field.onKeyRecorded = { kc, mods in
            keyCode = kc
            modifiers = mods
        }
        return field
    }

    func updateNSView(_ field: HotkeyField, context: Context) {
        field.currentDisplay = AppSettings.displayString(keyCode: keyCode, carbonModifiers: modifiers)
    }
}

// MARK: - Custom NSView

final class HotkeyField: NSView {

    // MARK: - Public API

    var onKeyRecorded: ((UInt32, UInt32) -> Void)?

    var currentDisplay: String = "" {
        didSet { needsDisplay = true }
    }

    // MARK: - State

    private var isRecording = false
    private var monitor: Any?

    // MARK: - NSView overrides

    override var acceptsFirstResponder: Bool { true }
    override var isOpaque: Bool { false }

    override func mouseDown(with event: NSEvent) {
        isRecording ? stopRecording(cancelled: true) : startRecording()
    }

    override func keyDown(with event: NSEvent) {
        guard isRecording else { super.keyDown(with: event); return }
        // Escape cancels
        if event.keyCode == 53 { stopRecording(cancelled: true); return }
        let mods = AppSettings.carbonModifiers(from: event.modifierFlags)
        // Require at least one modifier (prevents capturing plain letters)
        guard mods != 0 else { return }
        onKeyRecorded?(UInt32(event.keyCode), mods)
        stopRecording(cancelled: false)
    }

    // Eat modifier-only events while recording so they don't propagate
    override func flagsChanged(with event: NSEvent) {
        guard isRecording else { super.flagsChanged(with: event); return }
        needsDisplay = true   // repaint to show live modifier preview
    }

    // MARK: - Recording lifecycle

    private func startRecording() {
        isRecording = true
        needsDisplay = true
        window?.makeFirstResponder(self)

        // Global monitor so the key press is captured even if focus slips
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
            guard let self, self.isRecording else { return event }
            if event.type == .keyDown {
                self.keyDown(with: event)
                return nil   // consume the event
            }
            return event
        }
    }

    private func stopRecording(cancelled: Bool) {
        isRecording = false
        if let m = monitor { NSEvent.removeMonitor(m); monitor = nil }
        needsDisplay = true
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        let bounds = self.bounds

        // Background pill
        let pillPath = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 6, yRadius: 6)
        if isRecording {
            NSColor.controlAccentColor.withAlphaComponent(0.15).setFill()
        } else {
            NSColor.controlBackgroundColor.setFill()
        }
        pillPath.fill()

        // Border
        (isRecording ? NSColor.controlAccentColor : NSColor.separatorColor).setStroke()
        pillPath.lineWidth = isRecording ? 1.5 : 1
        pillPath.stroke()

        // Label
        let label: String
        if isRecording {
            // Show live modifiers if any are held
            let liveModifiers = AppSettings.carbonModifiers(from: NSEvent.modifierFlags)
            let modStr = AppSettings.displayString(keyCode: 0, carbonModifiers: liveModifiers)
                .replacingOccurrences(of: AppSettings.keyCodeCharacter(0), with: "")
            label = modStr.isEmpty ? "Type shortcut…" : "\(modStr)…"
        } else {
            label = currentDisplay.isEmpty ? "Click to record" : currentDisplay
        }

        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 13, weight: .medium),
            .foregroundColor: isRecording ? NSColor.controlAccentColor : NSColor.labelColor,
        ]
        let str = NSAttributedString(string: label, attributes: attrs)
        let strSize = str.size()
        let origin = CGPoint(
            x: (bounds.width - strSize.width) / 2,
            y: (bounds.height - strSize.height) / 2
        )
        str.draw(at: origin)
    }

    override var intrinsicContentSize: NSSize { NSSize(width: 160, height: 28) }
}
