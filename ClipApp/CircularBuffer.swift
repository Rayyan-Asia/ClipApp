import Foundation
import CoreMedia

/// Thread-safe circular buffer that holds the last N seconds of CMSampleBuffers.
/// Old samples are evicted once their presentation timestamp falls outside the window.
final class CircularBuffer {

    // MARK: - Types

    enum Track: Hashable {
        case video
        case audioMic
        case audioSystem
    }

    private struct Entry {
        let buffer: CMSampleBuffer
        let track: Track
        let pts: CMTime
    }

    // MARK: - Properties

    /// Seconds to retain. Writes are thread-safe — the change takes effect on the next append.
    var windowDuration: Double {
        get { lock.withLock { _windowDuration } }
        set { lock.withLock { _windowDuration = newValue } }
    }
    private var _windowDuration: Double
    private var entries: [Entry] = []
    private let lock = NSLock()

    // MARK: - Init

    init(windowDuration: Double = 30.0) {
        self._windowDuration = windowDuration
    }

    // MARK: - Public API

    // Diagnostic counters (not behind lock — only approximate)
    private var _copyFailCount = 0
    private var _firstPTS: [Track: Bool] = [:]

    /// Discards all buffered samples across all tracks.
    func clear() {
        lock.withLock { entries.removeAll() }
        _firstPTS = [:]
    }

    /// Append a new sample buffer. Automatically evicts samples older than `windowDuration`.
    func append(_ sampleBuffer: CMSampleBuffer, track: Track) {
        let copyBuffer: CMSampleBuffer
        do {
            copyBuffer = try sampleBuffer.deepCopy()
        } catch {
            _copyFailCount += 1
            if _copyFailCount <= 10 || _copyFailCount % 100 == 0 {
                print("[CircularBuffer] deepCopy failed for \(track) (total fails: \(_copyFailCount)): \(error)")
            }
            return
        }
        let pts = CMSampleBufferGetPresentationTimeStamp(copyBuffer)
        let entry = Entry(buffer: copyBuffer, track: track, pts: pts)

        // Log the first PTS for each track to detect timeline mismatches.
        if _firstPTS[track] == nil {
            _firstPTS[track] = true
            print("[CircularBuffer] First PTS for \(track): \(CMTimeGetSeconds(pts))s")
        }

        lock.lock()
        entries.append(entry)
        // Evict only entries from the SAME track to avoid cross-timeline conflicts.
        // Different sources (SCK video/audio vs AVAudioEngine mic) may use different
        // PTS epochs (e.g., SCK uses session-relative time while mic uses host time).
        evictOldEntries(relativeTo: pts, track: track)
        lock.unlock()
    }

    /// Drains and clears all retained sample buffers, split by track.
    func drain() -> (video: [CMSampleBuffer], audioMic: [CMSampleBuffer], audioSystem: [CMSampleBuffer]) {
        lock.lock()
        let snapshot = entries
        entries.removeAll()
        lock.unlock()

        var video: [CMSampleBuffer] = []
        var mic: [CMSampleBuffer] = []
        var system: [CMSampleBuffer] = []

        for e in snapshot {
            switch e.track {
            case .video:       video.append(e.buffer)
            case .audioMic:    mic.append(e.buffer)
            case .audioSystem: system.append(e.buffer)
            }
        }
        return (video, mic, system)
    }

    /// Current number of buffered samples.
    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return entries.count
    }

    // MARK: - Private

    private func evictOldEntries(relativeTo latestPTS: CMTime, track: Track) {
        let cutoff = CMTimeSubtract(latestPTS, CMTimeMakeWithSeconds(_windowDuration, preferredTimescale: 600))
        entries.removeAll { $0.track == track && CMTimeCompare($0.pts, cutoff) < 0 }
    }
}

// MARK: - CMSampleBuffer deep copy helper

private extension CMSampleBuffer {
    /// True deep copy: duplicates the underlying audio data bytes so the buffer
    /// remains valid after ScreenCaptureKit reuses its internal ring buffer.
    /// For video (no CMBlockBuffer — compressed frames own their data), falls
    /// back to a standard CMSampleBufferCreateCopy.
    func deepCopy() throws -> CMSampleBuffer {
        guard let blockBuffer = CMSampleBufferGetDataBuffer(self),
              let formatDesc = CMSampleBufferGetFormatDescription(self) else {
            // Video or no data — shallow copy is fine (VT creates unique buffers)
            var copy: CMSampleBuffer?
            let status = CMSampleBufferCreateCopy(allocator: kCFAllocatorDefault, sampleBuffer: self, sampleBufferOut: &copy)
            guard status == noErr, let result = copy else {
                throw NSError(domain: "CircularBuffer", code: Int(status))
            }
            return result
        }

        // Audio: copy raw data bytes into new memory so the buffer survives
        // after ScreenCaptureKit reuses its internal ring buffer.
        let length = CMBlockBufferGetDataLength(blockBuffer)
        guard length > 0 else {
            var copy: CMSampleBuffer?
            let status = CMSampleBufferCreateCopy(allocator: kCFAllocatorDefault, sampleBuffer: self, sampleBufferOut: &copy)
            guard status == noErr, let result = copy else {
                throw NSError(domain: "CircularBuffer", code: Int(status))
            }
            return result
        }

        let numSamples = CMSampleBufferGetNumSamples(self)

        // Copy raw bytes out of SCK's ring buffer first.
        let rawData = UnsafeMutablePointer<UInt8>.allocate(capacity: length)
        var st = CMBlockBufferCopyDataBytes(blockBuffer, atOffset: 0, dataLength: length, destination: rawData)
        guard st == noErr else {
            rawData.deallocate()
            throw NSError(domain: "CircularBuffer", code: Int(st))
        }

        // SCK system audio arrives as non-interleaved Float32 stereo
        // (flags=41 = kAudioFormatFlagIsFloat|kAudioFormatFlagIsNonInterleaved|...,
        //  mBytesPerFrame=4 per channel, layout: [L0..L(n-1)][R0..R(n-1)]).
        // AVAssetWriter's AAC encoder expects interleaved PCM, so we must
        // re-arrange the samples and update the format description accordingly.
        var finalData: UnsafeMutablePointer<UInt8> = rawData
        var finalFormatDesc: CMAudioFormatDescription = formatDesc
        var finalFrameSize = length / max(numSamples, 1)

        if let asbdPtr = CMAudioFormatDescriptionGetStreamBasicDescription(formatDesc) {
            let asbd = asbdPtr.pointee
            let isNonInterleaved = (asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
            let isFloat32       = (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0 && asbd.mBitsPerChannel == 32
            let isStereo        = asbd.mChannelsPerFrame == 2

            if isNonInterleaved && isFloat32 && isStereo {
                // Interleave: [L0..L(n-1)][R0..R(n-1)] → [L0 R0 L1 R1 ...]
                let interleavedData = UnsafeMutablePointer<UInt8>.allocate(capacity: length)
                let srcF = UnsafeRawPointer(rawData).bindMemory(to: Float32.self, capacity: numSamples * 2)
                let dstF = UnsafeMutableRawPointer(interleavedData).bindMemory(to: Float32.self, capacity: numSamples * 2)
                for i in 0..<numSamples {
                    dstF[i * 2]     = srcF[i]               // Left channel
                    dstF[i * 2 + 1] = srcF[numSamples + i]  // Right channel
                }
                rawData.deallocate()
                finalData = interleavedData

                // Build interleaved format description
                var interleavedASBD = asbd
                interleavedASBD.mFormatFlags &= ~kAudioFormatFlagIsNonInterleaved
                interleavedASBD.mBytesPerFrame  = asbd.mBytesPerFrame  * asbd.mChannelsPerFrame  // 4 → 8
                interleavedASBD.mBytesPerPacket = asbd.mBytesPerPacket * asbd.mChannelsPerFrame

                var newFmtDesc: CMAudioFormatDescription?
                let fmtSt = CMAudioFormatDescriptionCreate(
                    allocator: kCFAllocatorDefault,
                    asbd: &interleavedASBD,
                    layoutSize: 0, layout: nil,
                    magicCookieSize: 0, magicCookie: nil,
                    extensions: nil,
                    formatDescriptionOut: &newFmtDesc
                )
                guard fmtSt == noErr, let newFmtDesc else {
                    interleavedData.deallocate()
                    throw NSError(domain: "CircularBuffer", code: Int(fmtSt))
                }
                finalFormatDesc = newFmtDesc
                finalFrameSize  = Int(interleavedASBD.mBytesPerFrame)  // 8 bytes per interleaved frame
            }
        }

        var newBlock: CMBlockBuffer?
        st = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: finalData, blockLength: length,
            blockAllocator: kCFAllocatorDefault,  // CF will free `finalData` when block is released
            customBlockSource: nil,
            offsetToData: 0, dataLength: length,
            flags: 0, blockBufferOut: &newBlock
        )
        guard st == noErr, let newBlock else {
            finalData.deallocate()
            throw NSError(domain: "CircularBuffer", code: Int(st))
        }

        // Preserve the EXACT timing info array from the original
        var timingCount: CMItemCount = 0
        CMSampleBufferGetSampleTimingInfoArray(self, entryCount: 0, arrayToFill: nil, entriesNeededOut: &timingCount)
        var timingArray = [CMSampleTimingInfo](repeating: .init(), count: max(timingCount, 1))
        if timingCount > 0 {
            CMSampleBufferGetSampleTimingInfoArray(self, entryCount: timingCount, arrayToFill: &timingArray, entriesNeededOut: nil)
        } else {
            // Fallback: construct timing from the buffer's PTS
            timingCount = 1
            timingArray[0] = CMSampleTimingInfo(
                duration: CMSampleBufferGetDuration(self),
                presentationTimeStamp: CMSampleBufferGetPresentationTimeStamp(self),
                decodeTimeStamp: .invalid
            )
        }

        var frameSize = finalFrameSize
        var result: CMSampleBuffer?
        st = CMSampleBufferCreate(
            allocator: kCFAllocatorDefault,
            dataBuffer: newBlock, dataReady: true,
            makeDataReadyCallback: nil, refcon: nil,
            formatDescription: finalFormatDesc,
            sampleCount: numSamples,
            sampleTimingEntryCount: timingCount, sampleTimingArray: &timingArray,
            sampleSizeEntryCount: 1, sampleSizeArray: &frameSize,
            sampleBufferOut: &result
        )
        guard st == noErr, let result else {
            throw NSError(domain: "CircularBuffer", code: Int(st))
        }
        return result
    }
}
