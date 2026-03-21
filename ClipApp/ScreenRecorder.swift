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

        // 1. Pick the main display
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = content.displays.first else {
            throw RecorderError.noDisplay
        }

        // 2. Build stream config
        let cfg = SCStreamConfiguration()
        cfg.width  = display.width  * 2   // Retina
        cfg.height = display.height * 2
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(targetFPS))
        cfg.queueDepth = 6
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        cfg.showsCursor = true
        if #available(macOS 13.0, *) {
            cfg.capturesAudio = true
            cfg.sampleRate = 44100
            cfg.channelCount = 2
        }

        // 3. Create VTCompressionSession (hardware H.264)
        try setupCompressionSession(width: cfg.width, height: cfg.height)

        // 4. Start SCStream
        let filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
        let output = StreamOutput(encoder: self)
        self.streamOutput = output

        let s = SCStream(filter: filter, configuration: cfg, delegate: output)
        try s.addStreamOutput(output, type: .screen, sampleHandlerQueue: .global(qos: .userInitiated))
        if #available(macOS 13.0, *) {
            try s.addStreamOutput(output, type: .audio, sampleHandlerQueue: .global(qos: .userInitiated))
        }
        try await s.startCapture()
        self.stream = s

        isRunning = true
        statusMessage = "Recording"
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

    // MARK: - Frame encoding + system audio passthrough

    // Diagnostic counter for system audio callbacks from SCK
    nonisolated(unsafe) private var _sysAudioCallbackCount = 0

    /// Called from SCK's background callback queue. Processes synchronously —
    /// SCK sample buffers are only valid during the callback.
    nonisolated func appendSystemAudio(_ sampleBuffer: CMSampleBuffer) {
        // Read setting directly from UserDefaults (thread-safe) to avoid
        // MainActor hop that would outlive the SCK buffer's validity.
        let enabled = UserDefaults.standard.object(forKey: "isSystemAudioEnabled") as? Bool ?? true
        guard enabled else { return }
        _sysAudioCallbackCount += 1
        if _sysAudioCallbackCount <= 3 || _sysAudioCallbackCount % 500 == 0 {
            let numSamples = CMSampleBufferGetNumSamples(sampleBuffer)
            print("[ScreenRecorder] System audio callback #\(_sysAudioCallbackCount): \(numSamples) samples")
        }
        circularBuffer.append(sampleBuffer, track: .audioSystem)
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
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        print("[ScreenRecorder] Stream stopped with error: \(error.localizedDescription)")
    }
}
