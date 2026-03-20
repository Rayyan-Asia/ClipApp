import Foundation
import AVFoundation
import CoreMedia
import VideoToolbox

/// Drains the CircularBuffer and muxes video + audio into a .mov file
/// saved to ~/Movies/Clips using AVFoundation's asset writer pipeline.
@MainActor
final class ClipExporter {

    // MARK: - Dependencies

    private let circularBuffer: CircularBuffer

    // MARK: - Init

    init(circularBuffer: CircularBuffer) {
        self.circularBuffer = circularBuffer
    }

    // MARK: - Public API

    /// Save the current buffer contents to ~/Movies/Clips/<timestamp>.mov.
    /// Returns the URL of the saved file.
    @discardableResult
    func exportClip() async throws -> URL {
        let (videoBuffers, micBuffers, systemBuffers) = circularBuffer.drain()

        guard !videoBuffers.isEmpty else {
            throw ExportError.emptyBuffer
        }

        // Destination
        let destURL = try makeDestinationURL()

        // Infer video dimensions from the first buffer's format description
        guard let firstVideo = videoBuffers.first,
              let fmtDesc = CMSampleBufferGetFormatDescription(firstVideo),
              let ext = CMFormatDescriptionGetExtensions(fmtDesc) as? [String: Any],
              let dimensions = (ext["SampleDescriptionExtensionAtoms"] != nil
                                ? nil
                                : Optional(CMVideoFormatDescriptionGetDimensions(fmtDesc))) else {
            throw ExportError.invalidFormat
        }

        let videoSize = CGSize(width: Int(dimensions.width), height: Int(dimensions.height))

        // Asset writer
        let writer = try AVAssetWriter(outputURL: destURL, fileType: .mov)

        // Video track — passthrough (already H.264 from VT)
        let videoInput = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: nil,   // nil = passthrough for already-encoded data
            sourceFormatHint: fmtDesc
        )
        videoInput.expectsMediaDataInRealTime = false
        writer.add(videoInput)

        // Mic audio track
        let micInput: AVAssetWriterInput? = micBuffers.isEmpty ? nil : makeAudioInput(
            from: micBuffers.first,
            label: "Microphone"
        )
        if let micInput { writer.add(micInput) }

        // System audio track
        let sysInput: AVAssetWriterInput? = systemBuffers.isEmpty ? nil : makeAudioInput(
            from: systemBuffers.first,
            label: "SystemAudio"
        )
        if let sysInput { writer.add(sysInput) }

        guard writer.startWriting() else {
            throw writer.error ?? ExportError.writerFailed
        }

        // Find the earliest PTS across all tracks for the session start
        let sessionStart = earliestPTS(in: videoBuffers + micBuffers + systemBuffers)
        writer.startSession(atSourceTime: sessionStart)

        // Write video
        await write(buffers: videoBuffers, to: videoInput)

        // Write mic
        if let micInput {
            await write(buffers: micBuffers, to: micInput)
        }

        // Write system audio
        if let sysInput {
            await write(buffers: systemBuffers, to: sysInput)
        }

        // Finalise
        await writer.finishWriting()

        if writer.status == .failed {
            throw writer.error ?? ExportError.writerFailed
        }

        return destURL
    }

    // MARK: - Helpers

    private func makeDestinationURL() throws -> URL {
        // Use the directory from AppSettings — defaults to ~/Movies/Clips
        let dir = AppSettings.shared.outputDirectory
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let fmt = DateFormatter()
        fmt.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        let name = "Clip_\(fmt.string(from: Date())).mov"
        return dir.appendingPathComponent(name)
    }

    private func makeAudioInput(from sampleBuffer: CMSampleBuffer?,
                                label: String) -> AVAssetWriterInput? {
        guard let sb = sampleBuffer,
              let fmtDesc = CMSampleBufferGetFormatDescription(sb) else { return nil }

        // Encode PCM → AAC via AVAssetWriterInput's built-in encoder
        let outputSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 44100,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 192_000
        ]

        let input = AVAssetWriterInput(
            mediaType: .audio,
            outputSettings: outputSettings,
            sourceFormatHint: fmtDesc
        )
        input.expectsMediaDataInRealTime = false
        return input
    }

    private func earliestPTS(in buffers: [CMSampleBuffer]) -> CMTime {
        buffers
            .map { CMSampleBufferGetPresentationTimeStamp($0) }
            .min(by: { CMTimeCompare($0, $1) < 0 }) ?? .zero
    }

    /// Writes sample buffers to an AVAssetWriterInput on a background thread.
    private func write(buffers: [CMSampleBuffer], to input: AVAssetWriterInput) async {
        guard !buffers.isEmpty else { return }
        return await withCheckedContinuation { continuation in
            var index = 0
            let queue = DispatchQueue(label: "clipapp.writer.\(input.mediaType.rawValue)")
            input.requestMediaDataWhenReady(on: queue) {
                while input.isReadyForMoreMediaData {
                    if index < buffers.count {
                        input.append(buffers[index])
                        index += 1
                    } else {
                        input.markAsFinished()
                        continuation.resume()
                        return
                    }
                }
            }
        }
    }

    // MARK: - Errors

    enum ExportError: LocalizedError {
        case emptyBuffer
        case invalidFormat
        case writerFailed

        var errorDescription: String? {
            switch self {
            case .emptyBuffer:   return "Nothing in the clip buffer yet."
            case .invalidFormat: return "Could not read video format description."
            case .writerFailed:  return "AVAssetWriter failed to write the clip."
            }
        }
    }
}

// MARK: - Convenience: get dimensions without the fiddly extension dict check

private extension CMSampleBuffer {
    var videoDimensions: CMVideoDimensions? {
        guard let fmt = CMSampleBufferGetFormatDescription(self),
              CMFormatDescriptionGetMediaType(fmt) == kCMMediaType_Video else { return nil }
        return CMVideoFormatDescriptionGetDimensions(fmt)
    }
}
