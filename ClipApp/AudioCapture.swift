import Foundation
import AVFoundation
import CoreMedia
import CoreAudio

/// Captures microphone audio via AVAudioEngine.
/// System audio is now captured directly by ScreenRecorder via SCK (macOS 13+).
@MainActor
final class AudioCapture: NSObject, ObservableObject {

    // MARK: - State

    @Published private(set) var isRunning = false

    // MARK: - Dependencies

    private let circularBuffer: CircularBuffer

    // MARK: - Mic (AVAudioEngine)

    private var engine = AVAudioEngine()
    private var micConverter: AVAudioConverter?
    private var micTapInstalled = false

    // MARK: - Init

    init(circularBuffer: CircularBuffer) {
        self.circularBuffer = circularBuffer
        super.init()
    }

    // MARK: - Public API

    /// Start audio capture. Mic failure is non-fatal — recording continues without mic audio.
    func startCapture(micEnabled: Bool = true, systemAudioEnabled: Bool = true) {
        guard !isRunning else { return }
        if micEnabled {
            // Check microphone permission first
            let authStatus = AVCaptureDevice.authorizationStatus(for: .audio)
            print("[AudioCapture] Mic authorization status: \(authStatus.rawValue) (0=notDetermined, 1=restricted, 2=denied, 3=authorized)")

            switch authStatus {
            case .notDetermined:
                // Request permission — mic won't work this session, but will next time.
                AVCaptureDevice.requestAccess(for: .audio) { granted in
                    print("[AudioCapture] Mic permission \(granted ? "granted" : "denied") — restart recording to use mic.")
                }
                print("[AudioCapture] Mic permission not yet determined — skipping mic this session.")
            case .denied, .restricted:
                print("[AudioCapture] Mic permission denied/restricted. Grant in System Settings > Privacy > Microphone.")
            case .authorized:
                do {
                    try startMicCapture()
                } catch {
                    print("[AudioCapture] Mic unavailable: \(error)")
                }
            @unknown default:
                break
            }
        }
        // systemAudioEnabled is respected by ScreenRecorder's SCK audio path.
        isRunning = true
    }

    func stopCapture() {
        guard isRunning else { return }
        if micTapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            micTapInstalled = false
        }
        engine.stop()
        isRunning = false
    }

    /// Stop then restart with new source configuration. Does not clear the circular buffer.
    func restart(micEnabled: Bool, systemAudioEnabled: Bool) {
        stopCapture()
        // Recreate the engine so the new input device takes effect.
        engine = AVAudioEngine()
        startCapture(micEnabled: micEnabled, systemAudioEnabled: systemAudioEnabled)
    }

    // MARK: - Device enumeration

    /// Returns all available audio input devices (microphones).
    static func availableInputDevices() -> [(uid: String, name: String)] {
        var propAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject),
                                             &propAddress, 0, nil, &dataSize) == noErr else { return [] }

        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject),
                                         &propAddress, 0, nil, &dataSize, &deviceIDs) == noErr else { return [] }

        var results: [(uid: String, name: String)] = []
        for id in deviceIDs {
            // Check if device has input channels
            var inputScope = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyStreamConfiguration,
                mScope: kAudioDevicePropertyScopeInput,
                mElement: kAudioObjectPropertyElementMain
            )
            var bufListSize: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(id, &inputScope, 0, nil, &bufListSize) == noErr,
                  bufListSize > 0 else { continue }

            let bufListPtr = UnsafeMutablePointer<AudioBufferList>.allocate(capacity: 1)
            defer { bufListPtr.deallocate() }
            guard AudioObjectGetPropertyData(id, &inputScope, 0, nil, &bufListSize, bufListPtr) == noErr else { continue }
            let inputChannels = (0..<Int(bufListPtr.pointee.mNumberBuffers)).reduce(0) { total, i in
                total + Int(UnsafeMutableAudioBufferListPointer(bufListPtr)[i].mNumberChannels)
            }
            guard inputChannels > 0 else { continue }

            // Get UID
            var uidProp = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceUID,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var uid: CFString = "" as CFString
            var uidSize = UInt32(MemoryLayout<CFString>.size)
            guard AudioObjectGetPropertyData(id, &uidProp, 0, nil, &uidSize, &uid) == noErr else { continue }

            // Get name
            var nameProp = AudioObjectPropertyAddress(
                mSelector: kAudioObjectPropertyName,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var name: CFString = "" as CFString
            var nameSize = UInt32(MemoryLayout<CFString>.size)
            guard AudioObjectGetPropertyData(id, &nameProp, 0, nil, &nameSize, &name) == noErr else { continue }

            results.append((uid: uid as String, name: name as String))
        }
        return results
    }

    // MARK: - Microphone via AVAudioEngine

    private func startMicCapture() throws {
        // Always start with a fresh engine so cached formats from a previous
        // device don't cause a mismatch.
        engine = AVAudioEngine()

        let input = engine.inputNode

        // Set the selected input device on the AudioUnit if non-default.
        let selectedUID = AppSettings.shared.selectedMicDeviceUID
        print("[AudioCapture] Selected mic device UID: '\(selectedUID)'")
        if selectedUID != "default",
           let deviceID = Self.audioDeviceID(forUID: selectedUID) {
            var devID = deviceID
            let setStatus = AudioUnitSetProperty(
                input.audioUnit!,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                0,
                &devID,
                UInt32(MemoryLayout<AudioDeviceID>.size)
            )
            if setStatus != noErr {
                print("[AudioCapture] WARNING: AudioUnitSetProperty failed with status \(setStatus)")
            }
        }

        // Use the engine's own negotiated format — NOT a separate CoreAudio query.
        // AVAudioEngine may negotiate a different sample rate (e.g. 48000) than what
        // CoreAudio reports as the device's nominal rate (e.g. 44100). The tap format
        // MUST match what the engine's input node actually outputs.
        let hwFormat = input.outputFormat(forBus: 0)

        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0 else {
            throw NSError(domain: "AudioCapture", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "Input node has invalid format"])
        }

        print("[AudioCapture] Engine negotiated format: \(hwFormat)")

        // Target: same sample rate as engine, stereo, float32
        let outputFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: hwFormat.sampleRate,
            channels: 2,
            interleaved: false
        )!

        // Create converter if channel count or format differs.
        if hwFormat != outputFormat {
            micConverter = AVAudioConverter(from: hwFormat, to: outputFormat)
        } else {
            micConverter = nil
        }

        let buf = circularBuffer
        nonisolated(unsafe) var micTapCount = 0
        nonisolated(unsafe) var micConvertFailCount = 0

        // Install tap using the engine's own format — guaranteed to match.
        input.installTap(onBus: 0, bufferSize: 4096, format: hwFormat) { [weak self] pcmBuffer, time in
            guard let self else { return }
            micTapCount += 1
            if micTapCount <= 3 || micTapCount % 500 == 0 {
                print("[AudioCapture] Mic tap callback #\(micTapCount): \(pcmBuffer.frameLength) frames")
            }
            let converted = self.convert(pcmBuffer, using: self.micConverter, to: outputFormat) ?? pcmBuffer
            if let sb = converted.asCMSampleBuffer(presentationTime: time.toCMTime()) {
                buf.append(sb, track: .audioMic)
            } else {
                micConvertFailCount += 1
                if micConvertFailCount <= 5 {
                    print("[AudioCapture] WARNING: asCMSampleBuffer returned nil (fail #\(micConvertFailCount))")
                }
            }
        }
        micTapInstalled = true

        engine.prepare()
        try engine.start()
    }

    /// Resolves a device UID string to an AudioDeviceID by scanning all devices.
    private static func audioDeviceID(forUID uid: String) -> AudioDeviceID? {
        var propAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject),
                                             &propAddress, 0, nil, &dataSize) == noErr else { return nil }
        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject),
                                         &propAddress, 0, nil, &dataSize, &deviceIDs) == noErr else { return nil }

        for id in deviceIDs {
            var uidProp = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDeviceUID,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var cfUID: CFString = "" as CFString
            var uidSize = UInt32(MemoryLayout<CFString>.size)
            guard AudioObjectGetPropertyData(id, &uidProp, 0, nil, &uidSize, &cfUID) == noErr else { continue }
            if (cfUID as String) == uid { return id }
        }
        return nil
    }

    private func convert(_ buffer: AVAudioPCMBuffer,
                         using converter: AVAudioConverter?,
                         to format: AVAudioFormat) -> AVAudioPCMBuffer? {
        guard let converter else { return nil }
        let ratio = format.sampleRate / buffer.format.sampleRate
        let outFrames = AVAudioFrameCount(Double(buffer.frameLength) * ratio)
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: outFrames) else { return nil }
        var error: NSError?
        var consumed = false
        converter.convert(to: out, error: &error) { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            outStatus.pointee = .haveData
            consumed = true
            return buffer
        }
        return error == nil ? out : nil
    }
}

// MARK: - AVAudioPCMBuffer → CMSampleBuffer

private extension AVAudioPCMBuffer {
    func asCMSampleBuffer(presentationTime pts: CMTime) -> CMSampleBuffer? {
        let frameCount = Int(frameLength)
        let numChannels = Int(format.channelCount)
        let sampleRate = format.sampleRate
        let bytesPerSample = 4  // float32

        var asbd = AudioStreamBasicDescription(
            mSampleRate: sampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: UInt32(bytesPerSample),
            mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(bytesPerSample),
            mChannelsPerFrame: UInt32(numChannels),
            mBitsPerChannel: 32,
            mReserved: 0
        )

        var fmtDesc: CMAudioFormatDescription?
        guard CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd,
                                             layoutSize: 0, layout: nil,
                                             magicCookieSize: 0, magicCookie: nil,
                                             extensions: nil, formatDescriptionOut: &fmtDesc) == noErr,
              let fmtDesc else { return nil }

        var sb: CMSampleBuffer?
        let status = CMAudioSampleBufferCreateWithPacketDescriptions(
            allocator: nil,
            dataBuffer: nil,
            dataReady: false,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: fmtDesc,
            sampleCount: frameCount,
            presentationTimeStamp: pts,
            packetDescriptions: nil,
            sampleBufferOut: &sb
        )
        guard status == noErr, let sb else { return nil }

        let totalBytes = frameCount * numChannels * bytesPerSample
        var blockBuf: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(
            allocator: nil, memoryBlock: nil, blockLength: totalBytes,
            blockAllocator: nil, customBlockSource: nil,
            offsetToData: 0, dataLength: totalBytes, flags: 0,
            blockBufferOut: &blockBuf
        )
        guard let blockBuf else { return nil }

        var offset = 0
        if let channelData = floatChannelData {
            for ch in 0..<numChannels {
                let src = channelData[ch]
                let chBytes = frameCount * bytesPerSample
                CMBlockBufferReplaceDataBytes(with: src, blockBuffer: blockBuf,
                                             offsetIntoDestination: offset, dataLength: chBytes)
                offset += chBytes
            }
        }

        CMSampleBufferSetDataBuffer(sb, newValue: blockBuf)
        CMSampleBufferSetDataReady(sb)
        return sb
    }
}

// MARK: - AVAudioTime → CMTime

private extension AVAudioTime {
    func toCMTime() -> CMTime {
        if isHostTimeValid {
            // Convert mach_absolute_time ticks to nanoseconds using the proper
            // timebase. On Apple Silicon the timebase is NOT 1:1 (~24ns/tick),
            // so dividing by NSEC_PER_SEC directly gives the wrong result.
            let nanos = AudioConvertHostTimeToNanos(hostTime)
            let seconds = Double(nanos) / Double(NSEC_PER_SEC)
            return CMTimeMakeWithSeconds(seconds, preferredTimescale: 90000)
        }
        return CMTimeMakeWithSeconds(Double(sampleTime) / sampleRate, preferredTimescale: 90000)
    }
}
