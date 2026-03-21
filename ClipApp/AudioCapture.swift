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
        var results: [(uid: String, name: String)] = []
        for id in allDeviceIDs() {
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
            let inputChannels = (0..<Int(bufListPtr.pointee.mNumberBuffers)).reduce(0) {
                $0 + Int(UnsafeMutableAudioBufferListPointer(bufListPtr)[$1].mNumberChannels)
            }
            guard inputChannels > 0 else { continue }

            guard let uid = stringProperty(kAudioDevicePropertyDeviceUID, of: id),
                  let name = stringProperty(kAudioObjectPropertyName, of: id) else { continue }
            results.append((uid: uid, name: name))
        }
        return results
    }

    // MARK: - Microphone via AVAudioEngine

    private func startMicCapture() throws {
        // Always start with a fresh engine so cached formats from a previous
        // device don't cause a mismatch.
        engine = AVAudioEngine()

        let input = engine.inputNode

        // Resolve which mic device to use.
        let selectedUID = AppSettings.shared.selectedMicDeviceUID
        let resolvedUID: String?
        if selectedUID == "default" {
            // When set to "default", prefer the built-in microphone to avoid
            // switching Bluetooth headphones from A2DP to HFP (which destroys
            // audio output quality). Only fall back to the system default if
            // no built-in mic is found.
            resolvedUID = Self.builtInMicUID()
            if let uid = resolvedUID {
                print("[AudioCapture] Resolved 'default' to built-in mic: '\(uid)'")
            } else {
                print("[AudioCapture] No built-in mic found, using system default")
            }
        } else {
            resolvedUID = selectedUID
            print("[AudioCapture] Selected mic device UID: '\(selectedUID)'")
        }

        if let uid = resolvedUID, let deviceID = Self.audioDeviceID(forUID: uid) {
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

        // Query the ACTUAL hardware sample rate from the Audio Unit's input scope
        // (bus 1 = hardware input side of the AUHAL). AVAudioEngine's
        // inputNode.outputFormat(forBus:) can report a rate that doesn't match
        // the hardware (e.g. 48 kHz when the mic runs at 44.1 kHz), causing
        // "Format mismatch / config change pending" and a failed tap.
        let au = input.audioUnit!
        var hardwareASBD = AudioStreamBasicDescription()
        var asbdSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        let queryStatus = AudioUnitGetProperty(
            au,
            kAudioUnitProperty_StreamFormat,
            kAudioUnitScope_Input,
            1, // bus 1 = hardware input side of AUHAL
            &hardwareASBD,
            &asbdSize
        )

        let hwRate: Double
        let hwChannels: UInt32
        if queryStatus == noErr, hardwareASBD.mSampleRate > 0 {
            hwRate = hardwareASBD.mSampleRate
            hwChannels = max(1, hardwareASBD.mChannelsPerFrame)
            print("[AudioCapture] Hardware mic format: \(hwRate) Hz, \(hwChannels) ch")
        } else {
            // Fallback to engine's reported format
            let engineFmt = input.outputFormat(forBus: 0)
            hwRate = engineFmt.sampleRate
            hwChannels = max(1, engineFmt.channelCount)
            print("[AudioCapture] Could not query hardware format (status \(queryStatus)), using engine: \(hwRate) Hz, \(hwChannels) ch")
        }

        guard hwRate > 0 else {
            throw NSError(domain: "AudioCapture", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "Input node has invalid format"])
        }

        // Create tap format that matches the actual hardware — avoids the
        // "Format mismatch / config change pending" error.
        let tapFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: hwRate,
            channels: hwChannels,
            interleaved: false
        )!

        print("[AudioCapture] Installing tap at \(hwRate) Hz, \(hwChannels) ch")

        // Target: same sample rate, stereo, float32
        let outputFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: hwRate,
            channels: 2,
            interleaved: false
        )!

        // Create converter if channel count or format differs.
        if tapFormat != outputFormat {
            micConverter = AVAudioConverter(from: tapFormat, to: outputFormat)
        } else {
            micConverter = nil
        }

        let buf = circularBuffer
        nonisolated(unsafe) var micTapCount = 0
        nonisolated(unsafe) var micConvertFailCount = 0

        // Install tap using the actual hardware format — prevents mismatch.
        input.installTap(onBus: 0, bufferSize: 4096, format: tapFormat) { [weak self] pcmBuffer, time in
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

    /// Returns all audio device IDs on the system.
    private static func allDeviceIDs() -> [AudioDeviceID] {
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
        return deviceIDs
    }

    /// Returns a string property for a given device.
    private static func stringProperty(_ selector: AudioObjectPropertySelector,
                                       of device: AudioDeviceID) -> String? {
        var prop = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: CFString = "" as CFString
        var size = UInt32(MemoryLayout<CFString>.size)
        guard AudioObjectGetPropertyData(device, &prop, 0, nil, &size, &value) == noErr else { return nil }
        return value as String
    }

    /// Resolves a device UID string to an AudioDeviceID.
    private static func audioDeviceID(forUID uid: String) -> AudioDeviceID? {
        allDeviceIDs().first { stringProperty(kAudioDevicePropertyDeviceUID, of: $0) == uid }
    }

    /// Returns the UID of the built-in microphone, if present.
    static func builtInMicUID() -> String? {
        for id in allDeviceIDs() {
            // Check transport type — built-in devices use kAudioDeviceTransportTypeBuiltIn
            var transportType: UInt32 = 0
            var transportSize = UInt32(MemoryLayout<UInt32>.size)
            var transportProp = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyTransportType,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            guard AudioObjectGetPropertyData(id, &transportProp, 0, nil, &transportSize, &transportType) == noErr,
                  transportType == kAudioDeviceTransportTypeBuiltIn else { continue }

            // Check it has input channels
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
            let inputChannels = (0..<Int(bufListPtr.pointee.mNumberBuffers)).reduce(0) {
                $0 + Int(UnsafeMutableAudioBufferListPointer(bufListPtr)[$1].mNumberChannels)
            }
            guard inputChannels > 0 else { continue }

            if let uid = stringProperty(kAudioDevicePropertyDeviceUID, of: id) {
                return uid
            }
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
