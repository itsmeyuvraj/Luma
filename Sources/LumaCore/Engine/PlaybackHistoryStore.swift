import CryptoKit
import Foundation

public struct MediaHistoryEntry: Codable, Hashable, Sendable, Identifiable {
    public let fileKey: String
    public var lastPosition: TimeInterval
    public var duration: TimeInterval
    public var audioTrackID: Int32?
    public var subtitleTrackID: Int32?
    public var scalingModeRaw: Int32?
    public var aspectRatioRaw: String?
    public var updatedAt: Date

    public var id: String { fileKey }

    public var url: URL {
        if fileKey.hasPrefix("/") {
            return URL(fileURLWithPath: fileKey)
        }
        return URL(string: fileKey) ?? URL(fileURLWithPath: fileKey)
    }

    public var fileName: String {
        let name = url.lastPathComponent
        return name.isEmpty ? fileKey : name
    }

    public var displayTitle: String {
        let stem = url.deletingPathExtension().lastPathComponent
        return stem.isEmpty ? fileName : stem
    }

    public var parentFolderName: String {
        guard url.isFileURL else { return url.host ?? "" }
        return url.deletingLastPathComponent().lastPathComponent
    }

    public var hasResumePosition: Bool {
        guard lastPosition > 3.0 else { return false }
        if duration > 0 && lastPosition >= duration * 0.96 {
            return false
        }
        return true
    }

    public var progressFraction: Double {
        guard duration > 0, hasResumePosition else { return 0 }
        return min(1.0, max(0.0, lastPosition / duration))
    }

    public init(
        fileKey: String,
        lastPosition: TimeInterval,
        duration: TimeInterval,
        audioTrackID: Int32? = nil,
        subtitleTrackID: Int32? = nil,
        scalingModeRaw: Int32? = nil,
        aspectRatioRaw: String? = nil,
        updatedAt: Date = Date()
    ) {
        self.fileKey = fileKey
        self.lastPosition = lastPosition
        self.duration = duration
        self.audioTrackID = audioTrackID
        self.subtitleTrackID = subtitleTrackID
        self.scalingModeRaw = scalingModeRaw
        self.aspectRatioRaw = aspectRatioRaw
        self.updatedAt = updatedAt
    }
}

/// Thread-safe JSON store persisting per-file resume position and track/scaling preferences.
public final class PlaybackHistoryStore: @unchecked Sendable {
    private let lock = NSLock()
    private let ioQueue = DispatchQueue(label: "com.luma.history.io", qos: .utility)
    private let storeURL: URL
    private let maxEntries: Int
    private var entries: [String: MediaHistoryEntry] = [:]
    private var pendingSnapshot: [MediaHistoryEntry]?
    private var hasPendingWrite = false

    public init(storeURL: URL? = nil, maxEntries: Int = 500) {
        if let storeURL {
            self.storeURL = storeURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
            self.storeURL = appSupport
                .appendingPathComponent("Luma", isDirectory: true)
                .appendingPathComponent("playback_history.json")
        }
        self.maxEntries = maxEntries
        loadFromDisk()
    }

    public func entry(for url: URL) -> MediaHistoryEntry? {
        let key = keyForURL(url)
        lock.lock()
        defer { lock.unlock() }
        return entries[key]
    }

    public func resumePosition(for url: URL) -> TimeInterval? {
        guard let item = entry(for: url), item.hasResumePosition else { return nil }
        return item.lastPosition
    }

    /// Returns recently opened entries sorted newest-first, optionally filtering out missing local files.
    public func recentEntries(limit: Int = 12, onlyExistingFiles: Bool = true) -> [MediaHistoryEntry] {
        guard limit > 0 else { return [] }
        lock.lock()
        let sorted = entries.values.sorted { $0.updatedAt > $1.updatedAt }
        lock.unlock()

        var results: [MediaHistoryEntry] = []
        results.reserveCapacity(min(limit, sorted.count))
        for item in sorted {
            if onlyExistingFiles {
                let targetURL = item.url
                if targetURL.isFileURL && !FileManager.default.fileExists(atPath: targetURL.path) {
                    continue
                }
            }
            results.append(item)
            if results.count >= limit {
                break
            }
        }
        return results
    }

    public func removeEntry(forFileKey fileKey: String) {
        lock.lock()
        let removed = entries.removeValue(forKey: fileKey)
        let snapshot = removed != nil ? Array(entries.values) : nil
        if snapshot != nil {
            pendingSnapshot = nil
            hasPendingWrite = false
        }
        lock.unlock()
        if let snapshot {
            ioQueue.sync {
                writeToDisk(snapshot)
            }
        }
    }

    public func removeEntry(for url: URL) {
        removeEntry(forFileKey: keyForURL(url))
    }

    public func clearAll() {
        lock.lock()
        let hadEntries = !entries.isEmpty
        entries.removeAll()
        pendingSnapshot = nil
        hasPendingWrite = false
        lock.unlock()
        if hadEntries {
            ioQueue.sync {
                writeToDisk([])
            }
        }
    }

    public func saveProgress(
        for url: URL,
        position: TimeInterval,
        duration: TimeInterval,
        audioTrackID: Int32? = nil,
        subtitleTrackID: Int32? = nil,
        scalingMode: VideoScalingMode? = nil,
        aspectRatio: VideoAspectRatioMode? = nil,
        flushImmediately: Bool = true
    ) {
        let key = keyForURL(url)
        let normalizedPos = (duration > 0 && position >= duration * 0.96) ? 0.0 : max(0.0, position)

        lock.lock()
        var current = entries[key] ?? MediaHistoryEntry(fileKey: key, lastPosition: 0, duration: duration)
        current.lastPosition = normalizedPos
        current.duration = max(current.duration, duration)
        if let audioTrackID, audioTrackID >= 0 {
            current.audioTrackID = audioTrackID
        }
        if let subtitleTrackID {
            current.subtitleTrackID = subtitleTrackID
        }
        if let scalingMode {
            current.scalingModeRaw = scalingMode.rawValue
        }
        if let aspectRatio {
            current.aspectRatioRaw = aspectRatio.rawValue
        }
        current.updatedAt = Date()
        entries[key] = current
        pruneLocked()
        let snapshot = Array(entries.values)
        if flushImmediately {
            pendingSnapshot = nil
            hasPendingWrite = false
            lock.unlock()
            ioQueue.sync {
                writeToDisk(snapshot)
            }
            return
        }

        pendingSnapshot = snapshot
        let shouldSchedule = !hasPendingWrite
        if shouldSchedule {
            hasPendingWrite = true
        }
        lock.unlock()

        if shouldSchedule {
            ioQueue.async { [weak self] in
                self?.drainPendingWrites()
            }
        }
    }

    /// Blocks briefly until any queued asynchronous history write has landed on disk.
    public func flush() {
        ioQueue.sync {
            drainPendingWrites()
        }
    }

    private func drainPendingWrites() {
        while true {
            lock.lock()
            guard let snapshot = pendingSnapshot else {
                hasPendingWrite = false
                lock.unlock()
                return
            }
            pendingSnapshot = nil
            lock.unlock()

            writeToDisk(snapshot)
        }
    }

    private func keyForURL(_ url: URL) -> String {
        url.isFileURL ? url.standardizedFileURL.path : url.absoluteString
    }

    private func pruneLocked() {
        guard entries.count > maxEntries else { return }
        let sorted = entries.values.sorted { $0.updatedAt > $1.updatedAt }
        entries = Dictionary(uniqueKeysWithValues: sorted.prefix(maxEntries).map { ($0.fileKey, $0) })
    }

    private func loadFromDisk() {
        guard FileManager.default.fileExists(atPath: storeURL.path),
              let data = try? Data(contentsOf: storeURL),
              let decoded = try? JSONDecoder().decode([MediaHistoryEntry].self, from: data) else {
            return
        }
        lock.lock()
        entries = Dictionary(uniqueKeysWithValues: decoded.map { ($0.fileKey, $0) })
        lock.unlock()
    }

    private func writeToDisk(_ snapshot: [MediaHistoryEntry]) {
        let dir = storeURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        guard let encoded = try? JSONEncoder().encode(snapshot) else { return }
        try? encoded.write(to: storeURL, options: [.atomic])
    }

    // MARK: - Waveform & Silence Cache

    private func waveformCacheURL(for mediaURL: URL) -> URL {
        let digest = SHA256.hash(data: Data(keyForURL(mediaURL).utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return storeURL.deletingLastPathComponent()
            .appendingPathComponent("waveforms", isDirectory: true)
            .appendingPathComponent("\(hex).json")
    }

    public func loadCachedWaveform(for mediaURL: URL) -> AudioWaveformEnvelope? {
        let url = waveformCacheURL(for: mediaURL)
        guard let data = try? Data(contentsOf: url),
              let envelope = try? JSONDecoder().decode(AudioWaveformEnvelope.self, from: data) else {
            return nil
        }
        return envelope
    }

    public func saveCachedWaveform(_ envelope: AudioWaveformEnvelope, for mediaURL: URL) {
        let target = waveformCacheURL(for: mediaURL)
        ioQueue.async {
            let dir = target.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            if let data = try? JSONEncoder().encode(envelope) {
                try? data.write(to: target, options: [.atomic])
            }
        }
    }
}
