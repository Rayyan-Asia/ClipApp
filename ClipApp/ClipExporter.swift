import Foundation
import AVFoundation
import CoreMedia

/// Drains the CircularBuffer and muxes video + audio into a .mov file.
/// The entire AVAssetWriter pipeline runs on a dedicated background queue.
final class ClipExporter {

    private let circularBuffer: CircularBuffer
    private let exportQueue = DispatchQueue(label: "com.clipapp.export", qos: .userInitiated)

    /// Cached output directory — set from MainActor before each export.
    private var outputDirectory: URL = AppSettings.defaultOutputDirectory

    init(circularBuffer: CircularBuffer) {
        self.circularBuffer = circularBuffer
    }

    // MARK: - Public API

    @MainActor
    func prepareOutputDirectory() {
        outputDirectory = AppSettings.shared.outputDirectory
    }

    @discardableResult
    func exportClip() async throws -> URL {
        await prepareOutputDirectory()

        let (videoBuffers, micBuffers, systemBuffers) = circularBuffer.drain()
        print("[ClipExporter] Drained — video: \(videoBuffers.count), mic: \(micBuffers.count), sys: \(systemBuffers.count)")

        guard !videoBuffers.isEmpty else { throw ExportError.emptyBuffer }

        let decodableVideo = Array(videoBuffers.drop(while: { !$0.isSyncFrame }))
        guard !decodableVideo.isEmpty else {
            print("[ClipExporter] No sync frames in \(videoBuffers.count) video buffers")
            throw ExportError.emptyBuffer
        }

        let sessionStart = CMSampleBufferGetPresentationTimeStamp(decodableVideo[0])
        let sessionEnd = CMSampleBufferGetPresentationTimeStamp(decodableVideo.last!)

        // System audio is from SCK (same PTS timeline as video) — trim to video range.
        let trimmedSys = systemBuffers.filter {
            let pts = CMSampleBufferGetPresentationTimeStamp($0)
            return CMTimeCompare(pts, sessionStart) >= 0 && CMTimeCompare(pts, sessionEnd) <= 0
        }

        // Mic audio uses AVAudioTime.hostTime (mach_absolute_time / NSEC_PER_SEC)
        // which may be on a different PTS timeline than SCK video. Detect and
        // normalize if needed.
        let trimmedMic: [CMSampleBuffer]
        if let firstMic = micBuffers.first {
            let micStart = CMSampleBufferGetPresentationTimeStamp(firstMic)
            let offset = CMTimeSubtract(micStart, sessionStart)
            let offsetSec = CMTimeGetSeconds(offset)

            if abs(offsetSec) > 1.0 {
                // PTS timelines differ — remap mic PTS to align with video.
                print("[ClipExporter] Mic PTS offset from video: \(offsetSec)s — remapping mic timestamps")
                trimmedMic = micBuffers.compactMap { buf -> CMSampleBuffer? in
                    let origPTS = CMSampleBufferGetPresentationTimeStamp(buf)
                    let newPTS = CMTimeSubtract(origPTS, offset)
                    // Only keep mic within video time range
                    guard CMTimeCompare(newPTS, sessionStart) >= 0,
                          CMTimeCompare(newPTS, sessionEnd) <= 0 else { return nil }
                    return Self.retimed(buf, newPTS: newPTS)
                }
            } else {
                // Same timeline — trim to video range
                trimmedMic = micBuffers.filter {
                    let pts = CMSampleBufferGetPresentationTimeStamp($0)
                    return CMTimeCompare(pts, sessionStart) >= 0 && CMTimeCompare(pts, sessionEnd) <= 0
                }
            }
        } else {
            trimmedMic = []
        }

        // Log PTS ranges for diagnosis
        let vidStart = CMTimeGetSeconds(sessionStart)
        let vidEnd = CMTimeGetSeconds(sessionEnd)
        print("[ClipExporter] Video PTS range: \(vidStart)s — \(vidEnd)s (duration: \(vidEnd - vidStart)s)")
        if let firstSys = trimmedSys.first, let lastSys = trimmedSys.last {
            let s0 = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(firstSys))
            let s1 = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(lastSys))
            print("[ClipExporter] System audio PTS range: \(s0)s — \(s1)s")
        }
        if let firstMic = trimmedMic.first, let lastMic = trimmedMic.last {
            let m0 = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(firstMic))
            let m1 = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(lastMic))
            print("[ClipExporter] Mic audio PTS range: \(m0)s — \(m1)s")
        }
        print("[ClipExporter] Writing \(decodableVideo.count) video, \(trimmedMic.count) mic, \(trimmedSys.count) sys")

        let dir = outputDirectory

        return try await withCheckedThrowingContinuation { continuation in
            let vBufs = decodableVideo
            let mBufs = trimmedMic
            let sBufs = trimmedSys
            let start = sessionStart
            self.exportQueue.async {
                do {
                    let url = try self.exportSync(
                        video: vBufs, mic: mBufs, sys: sBufs,
                        sessionStart: start, outputDir: dir
                    )
                    continuation.resume(returning: url)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    // MARK: - Synchronous export (background queue only)

    private func exportSync(
        video: [CMSampleBuffer],
        mic: [CMSampleBuffer],
        sys: [CMSampleBuffer],
        sessionStart: CMTime,
        outputDir: URL
    ) throws -> URL {

        guard let fmtDesc = CMSampleBufferGetFormatDescription(video[0]) else {
            throw ExportError.invalidFormat
        }

        try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)
        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let destURL = outputDir.appendingPathComponent("Clip_\(fmt.string(from: Date())).mov")

        let writer = try AVAssetWriter(outputURL: destURL, fileType: .mov)

        // Video — H.264 passthrough
        let videoInput = AVAssetWriterInput(
            mediaType: .video, outputSettings: nil, sourceFormatHint: fmtDesc
        )
        videoInput.expectsMediaDataInRealTime = false
        writer.add(videoInput)

        // Audio inputs
        let micInput: AVAssetWriterInput? = mic.isEmpty ? nil : makeAudioInput(matching: mic)
        if let micInput { writer.add(micInput) }

        let sysInput: AVAssetWriterInput? = sys.isEmpty ? nil : makeAudioInput(matching: sys)
        if let sysInput { writer.add(sysInput) }

        guard writer.startWriting() else {
            print("[ClipExporter] startWriting failed: \(writer.error?.localizedDescription ?? "?")")
            try? FileManager.default.removeItem(at: destURL)
            throw writer.error ?? ExportError.writerFailed
        }

        writer.startSession(atSourceTime: sessionStart)

        // Use Apple's recommended pull model: requestMediaDataWhenReady on
        // separate serial queues per input. AVAssetWriter handles interleaving
        // internally. A DispatchGroup coordinates completion of all inputs.
        let group = DispatchGroup()

        group.enter()
        let videoQueue = DispatchQueue(label: "clip.write.video")
        writePull(buffers: video, to: videoInput, on: videoQueue, writer: writer, label: "video") {
            group.leave()
        }

        if let micInput {
            group.enter()
            let micQueue = DispatchQueue(label: "clip.write.mic")
            writePull(buffers: mic, to: micInput, on: micQueue, writer: writer, label: "mic") {
                group.leave()
            }
        }

        if let sysInput {
            group.enter()
            let sysQueue = DispatchQueue(label: "clip.write.sys")
            writePull(buffers: sys, to: sysInput, on: sysQueue, writer: writer, label: "sys") {
                group.leave()
            }
        }

        // Wait for all inputs to finish (timeout 30s for safety)
        let groupResult = group.wait(timeout: .now() + 30.0)
        if groupResult == .timedOut {
            print("[ClipExporter] Input writing timed out after 30s")
            // Mark any remaining inputs as finished so finishWriting can proceed
            videoInput.markAsFinished()
            micInput?.markAsFinished()
            sysInput?.markAsFinished()
        }

        // Finish writing
        let sem = DispatchSemaphore(value: 0)
        writer.finishWriting { sem.signal() }
        let finishResult = sem.wait(timeout: .now() + 15.0)
        if finishResult == .timedOut {
            print("[ClipExporter] finishWriting timed out")
        }

        guard writer.status != .failed else {
            print("[ClipExporter] Writer failed: \(writer.error?.localizedDescription ?? "?")")
            try? FileManager.default.removeItem(at: destURL)
            throw writer.error ?? ExportError.writerFailed
        }

        let fileSize = (try? FileManager.default.attributesOfItem(atPath: destURL.path)[.size] as? Int64) ?? 0
        print("[ClipExporter] Saved \(destURL.lastPathComponent) (\(fileSize) bytes)")

        if fileSize == 0 {
            try? FileManager.default.removeItem(at: destURL)
            throw ExportError.writerFailed
        }

        return destURL
    }

    // MARK: - Pull-model writer (Apple's recommended pattern)

    /// Uses requestMediaDataWhenReady to let AVAssetWriter pull data at its own
    /// pace. Each input runs on its own serial queue. The writer handles
    /// interleaving internally.
    private func writePull(
        buffers: [CMSampleBuffer],
        to input: AVAssetWriterInput,
        on queue: DispatchQueue,
        writer: AVAssetWriter,
        label: String,
        completion: @escaping () -> Void
    ) {
        var index = 0
        input.requestMediaDataWhenReady(on: queue) { [weak input] in
            guard let input else { completion(); return }

            while input.isReadyForMoreMediaData {
                guard writer.status == .writing else {
                    print("[ClipExporter] \(label): writer no longer writing at \(index)")
                    input.markAsFinished()
                    completion()
                    return
                }
                if index < buffers.count {
                    if !input.append(buffers[index]) {
                        print("[ClipExporter] \(label): append failed at \(index), error: \(writer.error?.localizedDescription ?? "nil")")
                        input.markAsFinished()
                        completion()
                        return
                    }
                    index += 1
                } else {
                    // All buffers written
                    print("[ClipExporter] \(label): appended \(index)/\(buffers.count) buffers")
                    input.markAsFinished()
                    completion()
                    return
                }
            }
        }
    }

    // MARK: - Helpers

    private func makeAudioInput(matching buffers: [CMSampleBuffer]) -> AVAssetWriterInput {
        var channels = 2
        var sampleRate = 44100.0
        if let first = buffers.first,
           let fmtDesc = CMSampleBufferGetFormatDescription(first) {
            if let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(fmtDesc) {
                channels = max(1, Int(asbd.pointee.mChannelsPerFrame))
                sampleRate = asbd.pointee.mSampleRate > 0 ? asbd.pointee.mSampleRate : 44100.0
            }
        }

        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: channels,
            AVEncoderBitRateKey: 128_000 * channels
        ]
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        return input
    }

    // MARK: - PTS remapping

    /// Creates a copy of the sample buffer with a new presentation timestamp.
    private static func retimed(_ buffer: CMSampleBuffer, newPTS: CMTime) -> CMSampleBuffer? {
        var timing = CMSampleTimingInfo(
            duration: CMSampleBufferGetDuration(buffer),
            presentationTimeStamp: newPTS,
            decodeTimeStamp: .invalid
        )
        var count: CMItemCount = 0
        CMSampleBufferGetSampleTimingInfoArray(buffer, entryCount: 0, arrayToFill: nil, entriesNeededOut: &count)
        var out: CMSampleBuffer?
        let status = CMSampleBufferCreateCopyWithNewTiming(
            allocator: kCFAllocatorDefault,
            sampleBuffer: buffer,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleBufferOut: &out
        )
        return status == noErr ? out : nil
    }

    // MARK: - Errors

    enum ExportError: LocalizedError {
        case emptyBuffer
        case invalidFormat
        case writerFailed

        var errorDescription: String? {
            switch self {
            case .emptyBuffer:   return "No footage yet — wait a moment and try again."
            case .invalidFormat: return "Could not read video format description."
            case .writerFailed:  return "AVAssetWriter failed to write the clip."
            }
        }
    }
}

// MARK: - Sync-frame detection

private extension CMSampleBuffer {
    var isSyncFrame: Bool {
        let attachments = CMSampleBufferGetSampleAttachmentsArray(self, createIfNecessary: false)
            as? [[CFString: Any]]
        guard let first = attachments?.first else { return true }
        return first[kCMSampleAttachmentKey_NotSync] as? Bool != true
    }
}
