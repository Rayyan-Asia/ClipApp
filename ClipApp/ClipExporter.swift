import Foundation
import AVFoundation
import CoreMedia

/// Drains the CircularBuffer and muxes video + audio into a .mov file.
/// The entire AVAssetWriter pipeline runs on a dedicated background queue
/// to avoid MainActor interference.
final class ClipExporter {

    private let circularBuffer: CircularBuffer
    private let exportQueue = DispatchQueue(label: "com.clipapp.export", qos: .userInitiated)

    /// Cached output directory — set from MainActor before each export.
    private var outputDirectory: URL = AppSettings.defaultOutputDirectory

    init(circularBuffer: CircularBuffer) {
        self.circularBuffer = circularBuffer
    }

    // MARK: - Public API

    /// Call from MainActor to snapshot the output directory before dispatching.
    @MainActor
    func prepareOutputDirectory() {
        outputDirectory = AppSettings.shared.outputDirectory
    }

    @discardableResult
    func exportClip() async throws -> URL {
        // Snapshot settings on MainActor before going to background
        await prepareOutputDirectory()

        let (videoBuffers, micBuffers, systemBuffers) = circularBuffer.drain()

        print("[ClipExporter] Drained — video: \(videoBuffers.count), mic: \(micBuffers.count), sys: \(systemBuffers.count)")

        guard !videoBuffers.isEmpty else {
            throw ExportError.emptyBuffer
        }

        let decodableVideo = Array(videoBuffers.drop(while: { !$0.isSyncFrame }))
        guard !decodableVideo.isEmpty else {
            print("[ClipExporter] No sync frames in \(videoBuffers.count) video buffers")
            throw ExportError.emptyBuffer
        }

        let sessionStart = CMSampleBufferGetPresentationTimeStamp(decodableVideo[0])
        let trimmedMic = micBuffers.filter {
            CMTimeCompare(CMSampleBufferGetPresentationTimeStamp($0), sessionStart) >= 0
        }
        let trimmedSys = systemBuffers.filter {
            CMTimeCompare(CMSampleBufferGetPresentationTimeStamp($0), sessionStart) >= 0
        }

        print("[ClipExporter] Writing \(decodableVideo.count) video, \(trimmedMic.count) mic, \(trimmedSys.count) sys")

        let dir = outputDirectory  // already snapshotted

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

    // MARK: - Synchronous export (runs entirely on background queue)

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

        // Create destination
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

        // Write all tracks INTERLEAVED to avoid the writer stalling.
        // AVAssetWriter for .mov expects roughly time-ordered samples across
        // all inputs. Writing all video (0-30s) then audio (starting at 0s)
        // causes the writer to buffer indefinitely.
        writeInterleaved(
            videoInput: videoInput, video: video,
            audioTracks: [
                micInput.map { (input: $0, buffers: mic) },
                sysInput.map { (input: $0, buffers: sys) },
            ].compactMap { $0 },
            writer: writer
        )

        // Finish writing (blocking wait)
        let sem = DispatchSemaphore(value: 0)
        writer.finishWriting { sem.signal() }
        let result = sem.wait(timeout: .now() + 15.0)
        if result == .timedOut {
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

    // MARK: - Interleaved writer

    /// Writes video and audio buffers in roughly time-interleaved order so the
    /// AVAssetWriter can mux them without stalling.
    private func writeInterleaved(
        videoInput: AVAssetWriterInput,
        video: [CMSampleBuffer],
        audioTracks: [(input: AVAssetWriterInput, buffers: [CMSampleBuffer])],
        writer: AVAssetWriter
    ) {
        var vi = 0
        var audioIndices = audioTracks.map { _ in 0 }
        var stallCount = 0
        let maxStall = 5000  // 5 seconds of 1ms polls = give up

        while writer.status == .writing {
            var didWrite = false

            // Video
            if vi < video.count, videoInput.isReadyForMoreMediaData {
                if videoInput.append(video[vi]) {
                    vi += 1
                    didWrite = true
                } else {
                    print("[ClipExporter] video: append failed at \(vi), error: \(writer.error?.localizedDescription ?? "nil")")
                    break
                }
            }

            // Audio tracks
            for (ai, track) in audioTracks.enumerated() {
                let idx = audioIndices[ai]
                if idx < track.buffers.count, track.input.isReadyForMoreMediaData {
                    if track.input.append(track.buffers[idx]) {
                        audioIndices[ai] += 1
                        didWrite = true
                    } else {
                        print("[ClipExporter] audio[\(ai)]: append failed at \(idx), error: \(writer.error?.localizedDescription ?? "nil")")
                        break
                    }
                }
            }

            // Check completion
            let videoDone = vi >= video.count
            let audioDone = zip(audioIndices, audioTracks).allSatisfy { $0.0 >= $0.1.buffers.count }
            if videoDone && audioDone { break }

            if !didWrite {
                stallCount += 1
                if stallCount > maxStall {
                    print("[ClipExporter] writeInterleaved: stalled for 5s, aborting (vi=\(vi)/\(video.count))")
                    break
                }
                Thread.sleep(forTimeInterval: 0.001)
            } else {
                stallCount = 0
            }
        }

        print("[ClipExporter] video: appended \(vi)/\(video.count)")
        for (ai, track) in audioTracks.enumerated() {
            print("[ClipExporter] audio[\(ai)]: appended \(audioIndices[ai])/\(track.buffers.count)")
        }

        videoInput.markAsFinished()
        audioTracks.forEach { $0.input.markAsFinished() }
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
