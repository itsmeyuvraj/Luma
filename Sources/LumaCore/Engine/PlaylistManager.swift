import Foundation
import Observation

public struct PlaylistItem: Identifiable, Hashable, Sendable {
    public let id: UUID
    public let url: URL
    public let title: String

    public init(id: UUID = UUID(), url: URL) {
        self.id = id
        self.url = url
        self.title = url.deletingPathExtension().lastPathComponent
    }
}

@Observable
public final class PlaylistManager: @unchecked Sendable {
    public private(set) var items: [PlaylistItem] = []
    public private(set) var currentIndex: Int?
    public var autoAdvance: Bool = true

    public static let videoExtensions: Set<String> = [
        "mkv", "mp4", "mov", "m4v", "webm", "avi", "ts", "m2ts", "flv", "wmv", "mpg", "mpeg"
    ]
    public static let audioExtensions: Set<String> = [
        "flac", "mp3", "aac", "m4a", "ogg", "opus", "wav", "alac"
    ]

    private var discoveryGeneration: UInt64 = 0

    public init() {}

    public var currentItem: PlaylistItem? {
        guard let idx = currentIndex, items.indices.contains(idx) else { return nil }
        return items[idx]
    }

    public var hasNext: Bool {
        guard let idx = currentIndex else { return false }
        return idx + 1 < items.count
    }

    public var hasPrevious: Bool {
        guard let idx = currentIndex else { return false }
        return idx > 0
    }

    public func loadFromSingleURL(_ url: URL) {
        discoveryGeneration &+= 1
        guard url.isFileURL else {
            items = [PlaylistItem(url: url)]
            currentIndex = 0
            return
        }

        let standardized = url.standardizedFileURL
        let siblings = Self.discoverSiblingMediaURLs(around: standardized)

        if siblings.isEmpty {
            items = [PlaylistItem(url: standardized)]
            currentIndex = 0
        } else {
            items = siblings.map { PlaylistItem(url: $0) }
            currentIndex = items.firstIndex(where: { $0.url == standardized }) ?? 0
        }
    }

    /// Seeds the opened item immediately and discovers sibling folder items on a background queue.
    @MainActor
    public func loadFromSingleURLAsync(_ url: URL) {
        discoveryGeneration &+= 1
        let gen = discoveryGeneration
        guard url.isFileURL else {
            items = [PlaylistItem(url: url)]
            currentIndex = 0
            return
        }

        let standardized = url.standardizedFileURL
        items = [PlaylistItem(url: standardized)]
        currentIndex = 0

        DispatchQueue.global(qos: .utility).async { [weak self] in
            let siblings = Self.discoverSiblingMediaURLs(around: standardized)
            guard !siblings.isEmpty else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.discoveryGeneration == gen else { return }
                self.items = siblings.map { PlaylistItem(url: $0) }
                self.currentIndex = self.items.firstIndex(where: { $0.url == standardized }) ?? 0
            }
        }
    }

    private static func discoverSiblingMediaURLs(around standardized: URL) -> [URL] {
        let ext = standardized.pathExtension.lowercased()
        let allowedExts: Set<String>
        if Self.videoExtensions.contains(ext) {
            allowedExts = Self.videoExtensions
        } else if Self.audioExtensions.contains(ext) {
            allowedExts = Self.audioExtensions
        } else {
            allowedExts = [ext]
        }

        let folder = standardized.deletingLastPathComponent()
        let contents = (try? FileManager.default.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )) ?? []

        return contents
            .filter { allowedExts.contains($0.pathExtension.lowercased()) }
            .map { $0.standardizedFileURL }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    public func setQueue(urls: [URL], startAt index: Int = 0) {
        let valid = urls.map { $0.isFileURL ? $0.standardizedFileURL : $0 }
        guard !valid.isEmpty else { return }
        items = valid.map { PlaylistItem(url: $0) }
        currentIndex = min(max(0, index), items.count - 1)
    }

    public func append(urls: [URL]) {
        let existingURLs = Set(items.map(\.url))
        let additions = urls
            .map { $0.isFileURL ? $0.standardizedFileURL : $0 }
            .filter { !existingURLs.contains($0) }
            .map { PlaylistItem(url: $0) }
        items.append(contentsOf: additions)
        if currentIndex == nil, !items.isEmpty {
            currentIndex = 0
        }
    }

    public func select(item: PlaylistItem) -> PlaylistItem? {
        guard let idx = items.firstIndex(where: { $0.id == item.id }) else { return nil }
        currentIndex = idx
        return items[idx]
    }

    public func advanceToNext() -> PlaylistItem? {
        guard let idx = currentIndex, idx + 1 < items.count else { return nil }
        currentIndex = idx + 1
        return items[idx + 1]
    }

    public func advanceToPrevious() -> PlaylistItem? {
        guard let idx = currentIndex, idx - 1 >= 0 else { return nil }
        currentIndex = idx - 1
        return items[idx - 1]
    }

    public func remove(id: UUID) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        items.remove(at: idx)
        if items.isEmpty {
            currentIndex = nil
        } else if let cur = currentIndex {
            if cur == idx {
                currentIndex = min(idx, items.count - 1)
            } else if cur > idx {
                currentIndex = cur - 1
            }
        }
    }
}
