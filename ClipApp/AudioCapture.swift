import Foundation
import AVFoundation
import CoreAudio
import AudioToolbox
import CoreMedia

/// Captures microphone audio via AVAudioEngine and system (loopback) audio via
/// a CoreAudio process tap. Both streams are pushed into the shared CircularBuffer
/// as AAC-encoded CMSampleBuffers (encoded lazily by the exporter, stored as PCM here).
@MainActor
final class AudioCapture: NSObject, ObservableObject {

    // MARK: - State

    @Published private(set) var isRunning = false

    // MARK: - Dependencies

    private let circularBuffer: CircularBuffer

    // MARK: - Mic (AVAudioEngine)

    private let engine = AVAudioEngine()
    private var micConverter: AVAudioConverter?

    // MARK: - System audio (CoreAudio tap)

    private var tapAggregateDeviceID: AudioDeviceID = kAudioObjectUnknown
    private var tapProcID: AudioDeviceIOProcID?

    // MARK: - Init

    init(circularBuffer: CircularBuffer) {
        self.circularBuffer = circularBuffer
        super.init()
    }

    // MARK: - Public API

    /// Start audio capture. Pass the current user settings for which sources to enable.
    func startCapture(micEnabled: Bool = true, systemAudioEnabled: Bool = true) throws {
        guard !isRunning else { return }
        if micEnabled {
            try startMicCapture()
        }
        if systemAudioEnabled {
            // System audio tap — best-effort; fails gracefully if permission denied
            try? startSystemAudioTap()
        }
        isRunning = true
    }

    func stopCapture() {
        guard isRunning else { return }
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        stopSystemAudioTap()
        isRunning = false
    }

    /// Stop then restart with new source configuration. Does not clear the circular buffer.
    func restart(micEnabled: Bool, systemAudioEnabled: Bool) throws {
        stopCapture()
        try startCapture(micEnabled: micEnabled, systemAudioEnabled: systemAudioEnabled)
    }

    // MARK: - Microphone via AVAudioEngine

    private func startMicCapture() throws {
        let input = engine.inputNode
        let inputFormat = input.outputFormat(forBus: 0)

        // Target: 44100 Hz, stereo, float32
        let outputFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 44100,
            channels: 2,
            interleaved: false
        )!

        if inputFormat != outputFormat {
            micConverter = AVAudioConverter(from: inputFormat, to: outputFormat)
        }

        let buf = circularBuffer

        input.installTap(onBus: 0, bufferSize: 4096, format: inputFormat) { [weak self] pcmBuffer, time in
            guard let self else { return }
            let converted = self.convert(pcmBuffer, using: self.micConverter, to: outputFormat) ?? pcmBuffer
            if let sb = converted.asCMSampleBuffer(presentationTime: time.toCMTime()) {
                buf.append(sb, track: .audioMic)
            }
        }

        engine.prepare()
        try engine.start()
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

    // MARK: - System audio via CoreAudio process tap

    private func startSystemAudioTap() throws {
        // Use the default output device as the tap source.
        var defaultOutput = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &defaultOutput) == noErr,
              defaultOutput != kAudioObjectUnknown else { return }

        // Install an IOProc on the output device to capture its rendered audio.
        let buf = circularBuffer
        let status = AudioDeviceCreateIOProcIDWithBlock(&tapProcID, defaultOutput, nil) { inNow, inInputData, inInputTime, outOutputData, inOutputTime in
            // We tap input to the output device — this gives us system audio going to speakers.
            guard let inputData = inInputData, inputData.pointee.mNumberBuffers > 0 else { return }
            let abl = inputData.pointee
            let buffer = abl.mBuffers
            let byteCount = Int(buffer.mDataByteSize)
            guard byteCount > 0, let data = buffer.mData else { return }

            // Build a simple CMSampleBuffer from the raw PCM bytes.
            let numChannels = Int(buffer.mNumberChannels)
            let sampleRate = 44100.0
            let bytesPerSample = 4  // Float32
            let frameCount = byteCount / (numChannels * bytesPerSample)
            guard frameCount > 0 else { return }

            var asbd = AudioStreamBasicDescription(
                mSampleRate: sampleRate,
                mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                mBytesPerPacket: UInt32(numChannels * bytesPerSample),
                mFramesPerPacket: 1,
                mBytesPerFrame: UInt32(numChannels * bytesPerSample),
                mChannelsPerFrame: UInt32(numChannels),
                mBitsPerChannel: 32,
                mReserved: 0
            )
            var formatDesc: CMAudioFormatDescription?
            guard CMAudioFormatDescriptionCreate(allocator: nil, asbd: &asbd,
                                                 layoutSize: 0, layout: nil,
                                                 magicCookieSize: 0, magicCookie: nil,
                                                 extensions: nil, formatDescriptionOut: &formatDesc) == noErr,
                  let formatDesc else { return }

            let pts = CMTimeMakeWithSeconds(inNow.pointee.mSampleTime / sampleRate,
                                           preferredTimescale: 44100)
            var timing = CMSampleTimingInfo(duration: CMTimeMake(value: Int64(frameCount), timescale: 44100),
                                            presentationTimeStamp: pts,
                                            decodeTimeStamp: .invalid)
            var sb: CMSampleBuffer?
            var frames = frameCount
            CMSampleBufferCreate(allocator: nil, dataBuffer: nil, dataReady: false,
                                 makeDataReadyCallback: nil, refcon: nil,
                                 formatDescription: formatDesc, sampleCount: frames,
                                 sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                 sampleSizeEntryCount: 0, sampleSizeArray: nil,
                                 sampleBufferOut: &sb)

            guard let sb else { return }

            // Copy raw PCM bytes into a CMBlockBuffer attached to sb.
            var blockBuffer: CMBlockBuffer?
            CMBlockBufferCreateWithMemoryBlock(
                allocator: nil, memoryBlock: nil, blockLength: byteCount,
                blockAllocator: nil, customBlockSource: nil,
                offsetToData: 0, dataLength: byteCount, flags: 0, blockBufferOut: &blockBuffer
            )
            guard let blockBuffer else { return }
            CMBlockBufferReplaceDataBytes(with: data, blockBuffer: blockBuffer, offsetIntoDestination: 0, dataLength: byteCount)
            CMSampleBufferSetDataBuffer(sb, newValue: blockBuffer)
            CMSampleBufferSetDataReady(sb)

            buf.append(sb, track: .audioSystem)
        }

        guard status == noErr else { return }
        tapAggregateDeviceID = defaultOutput
        AudioDeviceStart(defaultOutput, tapProcID)
    }

    private func stopSystemAudioTap() {
        guard tapAggregateDeviceID != kAudioObjectUnknown,
              let procID = tapProcID else { return }
        AudioDeviceStop(tapAggregateDeviceID, procID)
        AudioDeviceDestroyIOProcID(tapAggregateDeviceID, procID)
        tapProcID = nil
        tapAggregateDeviceID = kAudioObjectUnknown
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

        var timing = CMSampleTimingInfo(
            duration: CMTimeMake(value: 1, timescale: Int32(sampleRate)),
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid
        )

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

        // Copy PCM data into a block buffer
        let totalBytes = frameCount * numChannels * bytesPerSample
        var blockBuf: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(
            allocator: nil, memoryBlock: nil, blockLength: totalBytes,
            blockAllocator: nil, customBlockSource: nil,
            offsetToData: 0, dataLength: totalBytes, flags: 0,
            blockBufferOut: &blockBuf
        )
        guard let blockBuf else { return nil }

        // Non-interleaved: write each channel plane sequentially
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
            let seconds = Double(hostTime) / Double(NSEC_PER_SEC)
            return CMTimeMakeWithSeconds(seconds, preferredTimescale: 44100)
        }
        return CMTimeMakeWithSeconds(sampleTime / sampleRate, preferredTimescale: 44100)
    }
}
