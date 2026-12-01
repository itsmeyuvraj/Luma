import Foundation

/// Bounded blocking queue for demuxed AVPackets with byte-budget backpressure and epoch tagging.
public final class PacketQueue: @unchecked Sendable {
    private let condition = NSCondition()
    private var packets: [AVPacketBox] = []
    private var totalBytes: Int = 0
    private let maxBytes: Int
    private var isAborted = false
    private var isEOF = false
    private var currentEpoch: UInt64 = 0

    public init(maxBytes: Int) {
        self.maxBytes = maxBytes
    }

    public var epoch: UInt64 {
        condition.lock()
        defer { condition.unlock() }
        return currentEpoch
    }

    public var count: Int {
        condition.lock()
        defer { condition.unlock() }
        return packets.count
    }

    public var reachedEOF: Bool {
        condition.lock()
        defer { condition.unlock() }
        return isEOF && packets.isEmpty
    }

    public func push(_ packet: AVPacketBox) -> Bool {
        condition.lock()
        defer { condition.unlock() }

        while totalBytes >= maxBytes && !isAborted && packet.epoch == currentEpoch {
            condition.wait()
        }

        if isAborted || packet.epoch != currentEpoch {
            return false
        }

        packets.append(packet)
        totalBytes += packet.byteSize
        condition.broadcast()
        return true
    }

    public enum PopResult: Sendable {
        case packet(AVPacketBox)
        case eof
        case aborted
    }

    public func pop() -> PopResult {
        condition.lock()
        defer { condition.unlock() }

        while packets.isEmpty && !isAborted && !isEOF {
            condition.wait()
        }

        if isAborted {
            return .aborted
        }
        if let first = packets.first {
            packets.removeFirst()
            totalBytes = max(0, totalBytes - first.byteSize)
            condition.broadcast()
            return .packet(first)
        }
        return .eof
    }

    public func markEOF() {
        condition.lock()
        isEOF = true
        condition.broadcast()
        condition.unlock()
    }

    /// Blocks while at EOF on the same epoch until a seek flush or abort wakes the worker thread.
    public func waitAfterEOF(expectedEpoch: UInt64) {
        condition.lock()
        while isEOF && !isAborted && packets.isEmpty && currentEpoch == expectedEpoch {
            condition.wait()
        }
        condition.unlock()
    }

    public func flush(newEpoch: UInt64) {
        condition.lock()
        currentEpoch = newEpoch
        packets.removeAll(keepingCapacity: true)
        totalBytes = 0
        isEOF = false
        condition.broadcast()
        condition.unlock()
    }

    public func abort() {
        condition.lock()
        isAborted = true
        packets.removeAll()
        totalBytes = 0
        condition.broadcast()
        condition.unlock()
    }

    public func resetForReuse(newEpoch: UInt64) {
        condition.lock()
        isAborted = false
        isEOF = false
        currentEpoch = newEpoch
        packets.removeAll(keepingCapacity: true)
        totalBytes = 0
        condition.broadcast()
        condition.unlock()
    }
}

/// Bounded queue holding decoded video frames ready for Metal presentation.
public final class VideoFrameQueue: @unchecked Sendable {
    private let condition = NSCondition()
    private var frames: [DecodedVideoFrame] = []
    private let capacity: Int
    private var isAborted = false
    private var isEOF = false
    private var currentEpoch: UInt64 = 0

    public init(capacity: Int = 8) {
        self.capacity = capacity
    }

    public func push(_ frame: DecodedVideoFrame) -> Bool {
        condition.lock()
        defer { condition.unlock() }

        while frames.count >= capacity && !isAborted && frame.epoch == currentEpoch {
            condition.wait()
        }

        if isAborted || frame.epoch != currentEpoch {
            return false
        }

        frames.append(frame)
        condition.broadcast()
        return true
    }

    public func peek() -> DecodedVideoFrame? {
        condition.lock()
        defer { condition.unlock() }
        return frames.first
    }

    public func popIfAvailable() -> DecodedVideoFrame? {
        condition.lock()
        defer { condition.unlock() }
        guard !frames.isEmpty else { return nil }
        let first = frames.removeFirst()
        condition.broadcast()
        return first
    }

    /// Pops one frame synchronously (used for frame-stepping when paused).
    public func popBlocking(timeout: TimeInterval = 0.25) -> DecodedVideoFrame? {
        condition.lock()
        defer { condition.unlock() }
        let deadline = Date(timeIntervalSinceNow: timeout)
        while frames.isEmpty && !isAborted && !isEOF {
            if !condition.wait(until: deadline) {
                break
            }
        }
        guard !frames.isEmpty else { return nil }
        let first = frames.removeFirst()
        condition.broadcast()
        return first
    }

    public var reachedEOF: Bool {
        condition.lock()
        defer { condition.unlock() }
        return isEOF && frames.isEmpty
    }

    public func markEOF() {
        condition.lock()
        isEOF = true
        condition.broadcast()
        condition.unlock()
    }

    public func flush(newEpoch: UInt64) {
        condition.lock()
        currentEpoch = newEpoch
        frames.removeAll(keepingCapacity: true)
        isEOF = false
        condition.broadcast()
        condition.unlock()
    }

    public func abort() {
        condition.lock()
        isAborted = true
        frames.removeAll()
        condition.broadcast()
        condition.unlock()
    }

    public func resetForReuse(newEpoch: UInt64) {
        condition.lock()
        isAborted = false
        isEOF = false
        currentEpoch = newEpoch
        frames.removeAll(keepingCapacity: true)
        condition.broadcast()
        condition.unlock()
    }
}
