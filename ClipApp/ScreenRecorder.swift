import Foundation
import ScreenCaptureKit
import VideoToolbox
import CoreMedia
import CoreVideo

/// Captures the primary display using ScreenCaptureKit and encodes frames with
/// VideoToolbox H.264 (M1 hardware media engine). Encoded sample buffers are
/// pushed into the shared CircularBuffer.
@MainActor
final class ScreenRecorder: NSObject, ObservableObject {

    // MARK: - State

    @Published private(set) var isRunning = false
    @Published private(set) var statusMessage = "Idle"

    // MARK: - Dependencies
    // nonisolated(unsafe): CircularBuffer is thread-safe (NSLock internally).
    // Accessed from SCK's background callback queue — no MainActor hop needed.
    nonisolated(unsafe) private let circularBuffer: CircularBuffer

    // MARK: - SCK objects

    private var stream: SCStream?
    private var streamOutput: StreamOutput?

    // MARK: - VideoToolbox
    // nonisolated(unsafe): Only mutated on MainActor (setup/teardown), but read
    // from SCK callback thread. VTCompressionSessionEncodeFrame is thread-safe.
    nonisolated(unsafe) private var compressionSession: VTCompressionSession?

    // MARK: - Config

    private let targetFPS: Int = 30
    private let bitrateBPS: Int = 8_000_000   // 8 Mbps

    // MARK: - Init

    init(circularBuffer: CircularBuffer) {
        self.circularBuffer = circularBuffer
        super.init()
    }

    // MARK: - Public API

    func startCapture() async throws {
        guard !isRunning else { return }

        let s = AppSettings.shared

        // 1. Pick the target display (also triggers the Screen Recording permission prompt)
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let selectedID = s.selectedDisplayID
        let display: SCDisplay
        if selectedID != 0,
           let match = content.displays.first(where: { $0.displayID == selectedID }) {
            display = match
        } else if let primary = content.displays.first {
            display = primary
        } else {
            throw RecorderError.noDisplay
        }

        // 2. Build stream config — use actual pixel dimensions from CoreGraphics
        //    to handle non-Retina external monitors and avoid exceeding encoder limits.
        let cfg = SCStreamConfiguration()
        let cgMode = CGDisplayCopyDisplayMode(display.displayID)
        let pixelW = cgMode?.pixelWidth  ?? display.width * 2
        let pixelH = cgMode?.pixelHeight ?? display.height * 2
        cfg.width  = pixelW
        cfg.height = pixelH
        print("[ScreenRecorder] Display \(display.displayID): logical \(display.width)×\(display.height), capture \(pixelW)×\(pixelH)")
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(targetFPS))
        cfg.queueDepth = 6
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        cfg.showsCursor = true

        // System audio via SCK
        if #available(macOS 13.0, *) {
            cfg.capturesAudio = s.isSystemAudioEnabled
            cfg.sampleRate = 48000
            cfg.channelCount = 2
            cfg.excludesCurrentProcessAudio = false
        }

        // Microphone via SCK — avoids AVAudioEngine which disrupts SCK audio
        // delivery on macOS Tahoe and triggers Bluetooth HFP switching.
        if #available(macOS 15.0, *) {
            cfg.captureMicrophone = s.isMicEnabled
            if s.isMicEnabled {
                let micUID = s.selectedMicDeviceUID
                if micUID == "default" {
                    if let builtIn = AudioCapture.builtInMicUID() {
                        cfg.microphoneCaptureDeviceID = builtIn
                        print("[ScreenRecorder] Mic: using built-in device '\(builtIn)'")
                    } else {
                        print("[ScreenRecorder] Mic: using system default (no built-in found)")
                    }
                } else {
                    cfg.microphoneCaptureDeviceID = micUID
                    print("[ScreenRecorder] Mic: using selected device '\(micUID)'")
                }
            }
        }

        // 3. Clamp to H.264 hardware encoder max (4096×2304 on Apple Silicon).
        //    Scale down proportionally if the display exceeds this.
        let maxW = 4096
        let maxH = 2304
        var encodeW = cfg.width
        var encodeH = cfg.height
        if encodeW > maxW || encodeH > maxH {
            let scale = min(Double(maxW) / Double(encodeW), Double(maxH) / Double(encodeH))
            encodeW = Int(Double(encodeW) * scale) & ~1  // keep even
            encodeH = Int(Double(encodeH) * scale) & ~1
            cfg.width = encodeW
            cfg.height = encodeH
            print("[ScreenRecorder] Clamped capture resolution to \(encodeW)×\(encodeH)")
        }

        // 4. Create VTCompressionSession (hardware H.264)
        try setupCompressionSession(width: cfg.width, height: cfg.height)

        // 4. Start SCStream
        let filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
        let output = StreamOutput(encoder: self)
        self.streamOutput = output

        let scStream = SCStream(filter: filter, configuration: cfg, delegate: output)
        try scStream.addStreamOutput(output, type: .screen, sampleHandlerQueue: .global(qos: .userInitiated))
        if #available(macOS 13.0, *) {
            try scStream.addStreamOutput(output, type: .audio, sampleHandlerQueue: .global(qos: .userInitiated))
        }
        if #available(macOS 15.0, *), s.isMicEnabled {
            try scStream.addStreamOutput(output, type: .microphone, sampleHandlerQueue: .global(qos: .userInitiated))
        }
        try await scStream.startCapture()
        self.stream = scStream

        isRunning = true
        statusMessage = "Recording"
    }

    /// Updates audio settings on the live SCK stream without restarting video.
    func updateAudioSettings(micEnabled: Bool, systemAudioEnabled: Bool) async {
        guard let stream else { return }
        let cfg = SCStreamConfiguration()
        if #available(macOS 13.0, *) {
            cfg.capturesAudio = systemAudioEnabled
            cfg.sampleRate = 48000
            cfg.channelCount = 2
            cfg.excludesCurrentProcessAudio = false
        }
        if #available(macOS 15.0, *) {
            cfg.captureMicrophone = micEnabled
            if micEnabled {
                let micUID = AppSettings.shared.selectedMicDeviceUID
                if micUID == "default" {
                    if let builtIn = AudioCapture.builtInMicUID() {
                        cfg.microphoneCaptureDeviceID = builtIn
                    }
                } else {
                    cfg.microphoneCaptureDeviceID = micUID
                }
            }
        }
        do {
            try await stream.updateConfiguration(cfg)
            print("[ScreenRecorder] Updated audio config: mic=\(micEnabled), sys=\(systemAudioEnabled)")
        } catch {
            print("[ScreenRecorder] Failed to update audio config: \(error)")
        }
    }

    func stopCapture() async {
        guard isRunning else { return }
        try? await stream?.stopCapture()
        stream = nil
        streamOutput = nil
        if let session = compressionSession {
            VTCompressionSessionInvalidate(session)
            compressionSession = nil
        }
        isRunning = false
        statusMessage = "Idle"
    }

    // MARK: - VideoToolbox setup

    private func setupCompressionSession(width: Int, height: Int) throws {
        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(width),
            height: Int32(height),
            codecType: kCMVideoCodecType_H264,
            encoderSpecification: [
                kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true
            ] as CFDictionary,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: nil,
            refcon: nil,
            compressionSessionOut: &session
        )
        guard status == noErr, let session else {
            throw RecorderError.vtSessionFailed(status)
        }

        // Configure session
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime,           value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate,
                             value: NSNumber(value: bitrateBPS))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel,
                             value: kVTProfileLevel_H264_High_AutoLevel)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_H264EntropyMode,
                             value: kVTH264EntropyMode_CABAC)
        // Force a keyframe every 2 seconds (60 frames at 30fps).
        // This limits how much the circular buffer loses when trimming to
        // the first keyframe, and ensures the exported clip is seekable.
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval,
                             value: NSNumber(value: targetFPS * 2))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration,
                             value: NSNumber(value: 2.0))
        VTCompressionSessionPrepareToEncodeFrames(session)

        self.compressionSession = session
    }

    // MARK: - Frame encoding + audio passthrough

    // Diagnostic counters for audio callbacks from SCK
    nonisolated(unsafe) private var _sysAudioCallbackCount = 0
    nonisolated(unsafe) private var _micAudioCallbackCount = 0

    /// Called from SCK's background callback queue for system audio.
    nonisolated func appendSystemAudio(_ sampleBuffer: CMSampleBuffer) {
        let enabled = UserDefaults.standard.object(forKey: "isSystemAudioEnabled") as? Bool ?? true
        guard enabled else { return }
        _sysAudioCallbackCount += 1
        if _sysAudioCallbackCount == 1 || _sysAudioCallbackCount == 100 {
            // Log format details and sample data
            if let fmt = CMSampleBufferGetFormatDescription(sampleBuffer),
               let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fmt) {
                let a = asbd.pointee
                print("[ScreenRecorder] System audio format: \(a.mSampleRate)Hz, \(a.mChannelsPerFrame)ch, bpf=\(a.mBytesPerFrame), bpp=\(a.mBytesPerPacket), flags=\(a.mFormatFlags), fpp=\(a.mFramesPerPacket)")
            }
            if let bb = CMSampleBufferGetDataBuffer(sampleBuffer) {
                let len = CMBlockBufferGetDataLength(bb)
                print("[ScreenRecorder] System audio block buffer length: \(len)")
                // Check if data is silence by reading first few float samples
                var data = [UInt8](repeating: 0, count: min(len, 32))
                CMBlockBufferCopyDataBytes(bb, atOffset: 0, dataLength: data.count, destination: &data)
                let floats = data.withUnsafeBytes { $0.bindMemory(to: Float32.self) }
                let vals = (0..<min(floats.count, 8)).map { String(format: "%.6f", floats[$0]) }
                print("[ScreenRecorder] System audio first samples (#\(_sysAudioCallbackCount)): [\(vals.joined(separator: ", "))]")
            }
        }
        if _sysAudioCallbackCount <= 5 || _sysAudioCallbackCount % 100 == 0 {
            let numSamples = CMSampleBufferGetNumSamples(sampleBuffer)
            let pts = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
            print("[ScreenRecorder] System audio callback #\(_sysAudioCallbackCount): \(numSamples) samples, PTS=\(pts)s")
        }
        circularBuffer.append(sampleBuffer, track: .audioSystem)
    }

    /// Called from SCK's background callback queue for microphone audio.
    nonisolated func appendMicAudio(_ sampleBuffer: CMSampleBuffer) {
        let enabled = UserDefaults.standard.object(forKey: "isMicEnabled") as? Bool ?? true
        guard enabled else { return }
        _micAudioCallbackCount += 1
        if _micAudioCallbackCount <= 5 || _micAudioCallbackCount % 100 == 0 {
            let numSamples = CMSampleBufferGetNumSamples(sampleBuffer)
            let pts = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
            print("[ScreenRecorder] Mic audio callback #\(_micAudioCallbackCount): \(numSamples) samples, PTS=\(pts)s")
        }
        circularBuffer.append(sampleBuffer, track: .audioMic)
    }

    /// Called from SCK's background callback queue. Encodes synchronously —
    /// VTCompressionSessionEncodeFrame is documented as thread-safe.
    nonisolated func encodeFrame(_ sampleBuffer: CMSampleBuffer) {
        guard let session = self.compressionSession else { return }
        guard let imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let duration = CMSampleBufferGetDuration(sampleBuffer)

        let buf = self.circularBuffer
        VTCompressionSessionEncodeFrame(
            session,
            imageBuffer: imageBuffer,
            presentationTimeStamp: pts,
            duration: duration,
            frameProperties: nil,
            infoFlagsOut: nil
        ) { status, _, encoded in
            guard status == noErr, let encoded else { return }
            buf.append(encoded, track: .video)
        }
    }

    // MARK: - Display enumeration

    /// Returns the list of available displays from ScreenCaptureKit.
    static func availableDisplays() async -> [(id: CGDirectDisplayID, name: String, width: Int, height: Int)] {
        guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) else {
            return []
        }
        return content.displays.map { d in
            (id: d.displayID, name: displayName(for: d), width: d.width, height: d.height)
        }
    }

    /// Builds a human-readable name for a display (e.g. "Built-in Retina Display — 1728×1117").
    private static func displayName(for display: SCDisplay) -> String {
        // Try to get the localized name from CGDisplayCreateUUIDString or IOKit
        let id = display.displayID
        let w = display.width
        let h = display.height

        if CGDisplayIsBuiltin(id) != 0 {
            return "Built-in Display — \(w)×\(h)"
        }
        return "Display \(id) — \(w)×\(h)"
    }

    // MARK: - Errors

    enum RecorderError: LocalizedError {
        case noDisplay
        case vtSessionFailed(OSStatus)

        var errorDescription: String? {
            switch self {
            case .noDisplay: return "No display found."
            case .vtSessionFailed(let s): return "VTCompressionSession failed: \(s)"
            }
        }
    }
}

// MARK: - SCStreamOutput bridge (must be non-isolated)

private final class StreamOutput: NSObject, SCStreamOutput, SCStreamDelegate {
    private weak var encoder: ScreenRecorder?
    init(encoder: ScreenRecorder) { self.encoder = encoder }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        if type == .screen {
            encoder?.encodeFrame(sampleBuffer)
        } else if #available(macOS 13.0, *), type == .audio {
            encoder?.appendSystemAudio(sampleBuffer)
        } else if #available(macOS 15.0, *), type == .microphone {
            encoder?.appendMicAudio(sampleBuffer)
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        print("[ScreenRecorder] Stream stopped with error: \(error.localizedDescription)")
    }
}
