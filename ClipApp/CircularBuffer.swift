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
    func deepCopy() throws -> CMSampleBuffer {
        var copy: CMSampleBuffer?
        let status = CMSampleBufferCreateCopy(allocator: kCFAllocatorDefault, sampleBuffer: self, sampleBufferOut: &copy)
        guard status == noErr, let result = copy else {
            throw NSError(domain: "CircularBuffer", code: Int(status))
        }
        return result
    }
}
