import Foundation
import QuartzCore

/// Thread-safe master playback clock anchored either to the audio hardware clock
/// or a monotonic host clock for video-only / muted-fallback playback.
public final class SyncClock: @unchecked Sendable {
    private let lock = NSLock()
    private var anchorMediaTime: TimeInterval = 0
    private var anchorHostTime: CFTimeInterval = CACurrentMediaTime()
    private var paused: Bool = true
    private var rate: Double = 1.0
    private var hasAudioClockAnchor: Bool = false

    public init() {}

    public var isPaused: Bool {
        lock.lock()
        defer { lock.unlock() }
        return paused
    }

    public var playbackRate: Double {
        lock.lock()
        defer { lock.unlock() }
        return rate
    }

    public func setPaused(_ shouldPause: Bool, hostTime: CFTimeInterval = CACurrentMediaTime()) {
        lock.lock()
        defer { lock.unlock() }
        guard paused != shouldPause else { return }
        if shouldPause {
            anchorMediaTime = computeMediaTimeLocked(atHostTime: hostTime)
            anchorHostTime = hostTime
            paused = true
        } else {
            anchorHostTime = hostTime
            paused = false
        }
    }

    public func setRate(_ newRate: Double, hostTime: CFTimeInterval = CACurrentMediaTime()) {
        lock.lock()
        defer { lock.unlock() }
        let clamped = max(0.25, min(4.0, newRate))
        anchorMediaTime = computeMediaTimeLocked(atHostTime: hostTime)
        anchorHostTime = hostTime
        rate = clamped
    }

    public func reset(to mediaTime: TimeInterval, paused: Bool, hostTime: CFTimeInterval = CACurrentMediaTime()) {
        lock.lock()
        defer { lock.unlock() }
        self.anchorMediaTime = max(0, mediaTime)
        self.anchorHostTime = hostTime
        self.paused = paused
        self.hasAudioClockAnchor = false
    }

    /// Updates the master clock from the hardware audio ring-buffer timestamp.
    public func syncToAudioClock(audioPTS: TimeInterval, hostTime: CFTimeInterval = CACurrentMediaTime()) {
        lock.lock()
        defer { lock.unlock() }
        guard !paused else { return }

        if !hasAudioClockAnchor {
            anchorMediaTime = audioPTS
            anchorHostTime = hostTime
            hasAudioClockAnchor = true
            return
        }

        let estimated = computeMediaTimeLocked(atHostTime: hostTime)
        let drift = audioPTS - estimated
        // Smooth tiny callback jitter (< 15ms) and snap larger jumps cleanly.
        if abs(drift) > 0.015 {
            anchorMediaTime = audioPTS
            anchorHostTime = hostTime
        } else {
            anchorMediaTime = estimated + drift * 0.25
            anchorHostTime = hostTime
        }
    }

    public func currentMediaTime(atHostTime hostTime: CFTimeInterval = CACurrentMediaTime()) -> TimeInterval {
        lock.lock()
        defer { lock.unlock() }
        return computeMediaTimeLocked(atHostTime: hostTime)
    }

    private func computeMediaTimeLocked(atHostTime hostTime: CFTimeInterval) -> TimeInterval {
        if paused {
            return anchorMediaTime
        }
        let elapsed = max(0, hostTime - anchorHostTime)
        return max(0, anchorMediaTime + elapsed * rate)
    }
}
