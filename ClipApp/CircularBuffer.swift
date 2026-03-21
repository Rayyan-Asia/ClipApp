import Foundation
import CoreMedia

/// Thread-safe circular buffer that holds the last N seconds of CMSampleBuffers.
/// Old samples are evicted once their presentation timestamp falls outside the window.
final class CircularBuffer {

    // MARK: - Types

    enum Track {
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

    /// Append a new sample buffer. Automatically evicts samples older than `windowDuration`.
    func append(_ sampleBuffer: CMSampleBuffer, track: Track) {
        guard let copyBuffer = try? sampleBuffer.deepCopy() else { return }
        let pts = CMSampleBufferGetPresentationTimeStamp(copyBuffer)
        let entry = Entry(buffer: copyBuffer, track: track, pts: pts)

        lock.lock()
        entries.append(entry)
        evictOldEntries(relativeTo: pts)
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

    private func evictOldEntries(relativeTo latestPTS: CMTime) {
        let cutoff = CMTimeSubtract(latestPTS, CMTimeMakeWithSeconds(_windowDuration, preferredTimescale: 600))
        entries.removeAll { CMTimeCompare($0.pts, cutoff) < 0 }
    }
}

// MARK: - CMSampleBuffer deep copy helper

private extension CMSampleBuffer {
    func deepCopy() throws -> CMSampleBuffer {
        var copy: CMSampleBuffer?
        let status = CMSampleBufferCreateCopy(allocator: kCFAllocatorDefault, sampleBuffer: self, sampleBufferOut: &copy)
        guard status == noErr, let result = copy else {
            throw NSError(domain: "CircularBuffer", code: Int(status))
        }
        return result
    }
}
