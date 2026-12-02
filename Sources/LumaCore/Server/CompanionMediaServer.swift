import CryptoKit
import Darwin
import Foundation
import Network
import Observation

public struct CompanionMediaItem: Codable, Identifiable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let fileName: String
    public let folder: String
    public let sizeBytes: Int64
    public let duration: TimeInterval
    public let mediaPath: String

    public init(
        id: String,
        title: String,
        fileName: String,
        folder: String,
        sizeBytes: Int64,
        duration: TimeInterval,
        mediaPath: String
    ) {
        self.id = id
        self.title = title
        self.fileName = fileName
        self.folder = folder
        self.sizeBytes = sizeBytes
        self.duration = duration
        self.mediaPath = mediaPath
    }
}

public struct CompanionCatalogResponse: Codable, Sendable {
    public let serverName: String
    public let items: [CompanionMediaItem]

    public init(serverName: String, items: [CompanionMediaItem]) {
        self.serverName = serverName
        self.items = items
    }
}

public enum CompanionHTTPRangeParser {
    public static func parse(headerValue: String, fileSize: Int64) -> ClosedRange<Int64>? {
        guard fileSize > 0 else { return nil }
        let trimmed = headerValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("bytes=") else { return nil }
        let spec = String(trimmed.dropFirst(6)).trimmingCharacters(in: .whitespacesAndNewlines)
        // Multi-range requests are rejected in favor of single linear ranges for streaming.
        guard !spec.contains(","), let dashIdx = spec.firstIndex(of: "-") else { return nil }

        let startPart = String(spec[..<dashIdx]).trimmingCharacters(in: .whitespaces)
        let endPart = String(spec[spec.index(after: dashIdx)...]).trimmingCharacters(in: .whitespaces)

        if startPart.isEmpty {
            guard let suffixLen = Int64(endPart), suffixLen > 0 else { return nil }
            let start = max(0, fileSize - suffixLen)
            return start...(fileSize - 1)
        }

        guard let start = Int64(startPart), start >= 0, start < fileSize else { return nil }
        if endPart.isEmpty {
            return start...(fileSize - 1)
        }
        guard let rawEnd = Int64(endPart), rawEnd >= start else { return nil }
        let clampedEnd = min(fileSize - 1, rawEnd)
        return start...clampedEnd
    }
}

/// Lightweight HTTP/1.1 Range-capable media server and Bonjour (`_luma-companion._tcp`) advertiser
/// allowing Apple TV (`LumaTV`) clients on the LAN to browse and stream local media files.
@Observable
public final class CompanionMediaServer: @unchecked Sendable {
    public private(set) var isRunning: Bool = false
    public private(set) var listeningPort: UInt16 = 0
    public private(set) var serverBaseURLString: String?
    public private(set) var sharedFolders: [URL] = []
    public private(set) var lastError: String?

    private struct SharedEntry {
        let item: CompanionMediaItem
        let fileURL: URL
    }

    private let lock = NSLock()
    private let networkQueue = DispatchQueue(label: "com.luma.companion.server", qos: .userInitiated)
    private let historyStore: PlaybackHistoryStore?
    private let advertiseBonjour: Bool
    private let serverName: String

    private var listener: NWListener?
    private var entriesByID: [String: SharedEntry] = [:]
    private var orderedItems: [CompanionMediaItem] = []

    private let foldersDefaultsKey = "luma.companionSharedFolders"
    private let enabledDefaultsKey = "luma.companionServerEnabled"

    public init(
        historyStore: PlaybackHistoryStore? = nil,
        serverName: String? = nil,
        advertiseBonjour: Bool = true,
        loadPersistedFolders: Bool = true
    ) {
        self.historyStore = historyStore
        self.serverName = serverName ?? (Host.current().localizedName ?? "Mac")
        self.advertiseBonjour = advertiseBonjour
        if loadPersistedFolders {
            loadSavedFolders()
        }
        rebuildCatalog()
    }

    deinit {
        stop()
    }

    public var isEnabledPreference: Bool {
        get { UserDefaults.standard.bool(forKey: enabledDefaultsKey) }
        set { UserDefaults.standard.set(newValue, forKey: enabledDefaultsKey) }
    }

    public var sharedItemCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return orderedItems.count
    }

    private final class ReadyLatch: @unchecked Sendable {
        private let lock = NSLock()
        private let semaphore = DispatchSemaphore(value: 0)
        private var signaled = false

        func signalOnce() {
            lock.lock()
            let shouldSignal = !signaled
            signaled = true
            lock.unlock()
            if shouldSignal {
                semaphore.signal()
            }
        }

        func wait(timeout: DispatchTime) {
            _ = semaphore.wait(timeout: timeout)
        }
    }

    public func start(port: UInt16 = 0) {
        lock.lock()
        if listener != nil {
            lock.unlock()
            return
        }
        lock.unlock()

        rebuildCatalog()

        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            let nwListener: NWListener
            if port > 0, let nwPort = NWEndpoint.Port(rawValue: port) {
                nwListener = try NWListener(using: params, on: nwPort)
            } else {
                nwListener = try NWListener(using: params)
            }

            let readyLatch = ReadyLatch()

            nwListener.stateUpdateHandler = { [weak self] state in
                guard let self else {
                    readyLatch.signalOnce()
                    return
                }
                switch state {
                case .ready:
                    let actualPort = nwListener.port?.rawValue ?? 0
                    let hostIP = Self.primaryLANIPv4() ?? "127.0.0.1"
                    let urlString = actualPort > 0 ? "http://\(hostIP):\(actualPort)" : nil

                    if self.advertiseBonjour, actualPort > 0, let urlString {
                        var txt = NWTXTRecord()
                        txt["url"] = urlString
                        txt["port"] = "\(actualPort)"
                        txt["version"] = "1"
                        nwListener.service = NWListener.Service(
                            name: self.serverName,
                            type: "_luma-companion._tcp",
                            domain: nil,
                            txtRecord: txt
                        )
                    }

                    self.updateUI {
                        self.isRunning = true
                        self.listeningPort = actualPort
                        self.serverBaseURLString = urlString
                        self.lastError = nil
                    }
                    readyLatch.signalOnce()
                case .failed(let error):
                    self.updateUI {
                        self.isRunning = false
                        self.listeningPort = 0
                        self.serverBaseURLString = nil
                        self.lastError = error.localizedDescription
                    }
                    readyLatch.signalOnce()
                case .cancelled:
                    self.updateUI {
                        self.isRunning = false
                        self.listeningPort = 0
                        self.serverBaseURLString = nil
                    }
                    readyLatch.signalOnce()
                default:
                    break
                }
            }

            nwListener.newConnectionHandler = { [weak self] conn in
                self?.handleNewConnection(conn)
            }

            lock.lock()
            listener = nwListener
            lock.unlock()

            nwListener.start(queue: networkQueue)
            readyLatch.wait(timeout: .now() + 2.0)
        } catch {
            updateUI {
                self.isRunning = false
                self.lastError = error.localizedDescription
            }
        }
    }

    public func stop() {
        lock.lock()
        let active = listener
        listener = nil
        lock.unlock()
        active?.cancel()

        updateUI {
            self.isRunning = false
            self.listeningPort = 0
            self.serverBaseURLString = nil
        }
    }

    public func addSharedFolder(_ folderURL: URL) {
        let standardized = folderURL.standardizedFileURL
        lock.lock()
        if !sharedFolders.contains(standardized) {
            sharedFolders.append(standardized)
        }
        let persisted = sharedFolders.map(\.path)
        lock.unlock()
        UserDefaults.standard.set(persisted, forKey: foldersDefaultsKey)
        rebuildCatalog()
    }

    public func clearSharedFolders() {
        lock.lock()
        sharedFolders.removeAll()
        lock.unlock()
        UserDefaults.standard.removeObject(forKey: foldersDefaultsKey)
        rebuildCatalog()
    }

    public func addDirectFileForSharing(_ fileURL: URL, duration: TimeInterval = 0) {
        let standardized = fileURL.standardizedFileURL
        guard FileManager.default.isReadableFile(atPath: standardized.path) else { return }
        let attrs = try? FileManager.default.attributesOfItem(atPath: standardized.path)
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        let id = Self.stableID(forPath: standardized.path)
        let title = standardized.deletingPathExtension().lastPathComponent
        let item = CompanionMediaItem(
            id: id,
            title: title.isEmpty ? standardized.lastPathComponent : title,
            fileName: standardized.lastPathComponent,
            folder: standardized.deletingLastPathComponent().lastPathComponent,
            sizeBytes: size,
            duration: duration,
            mediaPath: "/media/\(id)"
        )
        lock.lock()
        if entriesByID[id] == nil {
            entriesByID[id] = SharedEntry(item: item, fileURL: standardized)
            orderedItems.insert(item, at: 0)
        }
        lock.unlock()
    }

    public func rebuildCatalog() {
        lock.lock()
        let folders = sharedFolders
        lock.unlock()

        var discoveredURLs: [URL: TimeInterval] = [:]
        let fm = FileManager.default
        let allowedExts = PlaylistManager.videoExtensions.union(PlaylistManager.audioExtensions)

        for folder in folders {
            guard let items = try? fm.contentsOfDirectory(
                at: folder,
                includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for fileURL in items {
                let ext = fileURL.pathExtension.lowercased()
                guard allowedExts.contains(ext) else { continue }
                discoveredURLs[fileURL.standardizedFileURL] = 0
            }
        }

        if let recent = historyStore?.recentEntries(limit: 40) {
            for entry in recent {
                let u = entry.url
                guard u.isFileURL else { continue }
                let ext = u.pathExtension.lowercased()
                guard allowedExts.contains(ext), fm.isReadableFile(atPath: u.path) else { continue }
                discoveredURLs[u.standardizedFileURL] = entry.duration
            }
        }

        var nextMap: [String: SharedEntry] = [:]
        var nextList: [CompanionMediaItem] = []

        for (fileURL, duration) in discoveredURLs {
            guard fm.isReadableFile(atPath: fileURL.path) else { continue }
            let attrs = try? fm.attributesOfItem(atPath: fileURL.path)
            let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
            let id = Self.stableID(forPath: fileURL.path)
            let title = fileURL.deletingPathExtension().lastPathComponent
            let item = CompanionMediaItem(
                id: id,
                title: title.isEmpty ? fileURL.lastPathComponent : title,
                fileName: fileURL.lastPathComponent,
                folder: fileURL.deletingLastPathComponent().lastPathComponent,
                sizeBytes: size,
                duration: duration,
                mediaPath: "/media/\(id)"
            )
            nextMap[id] = SharedEntry(item: item, fileURL: fileURL)
            nextList.append(item)
        }

        nextList.sort { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }

        lock.lock()
        entriesByID = nextMap
        orderedItems = nextList
        lock.unlock()
    }

    // MARK: - HTTP Connection Handling

    private func handleNewConnection(_ connection: NWConnection) {
        connection.start(queue: networkQueue)
        readHTTPHeader(on: connection, buffer: Data())
    }

    private func readHTTPHeader(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { [weak self] data, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }
            if let error {
                _ = error
                connection.cancel()
                return
            }

            var accumulated = buffer
            if let data {
                accumulated.append(data)
            }

            let separator = Data([13, 10, 13, 10]) // \r\n\r\n
            if let range = accumulated.range(of: separator) {
                let headerData = accumulated.subdata(in: 0..<range.lowerBound)
                self.dispatchHTTPRequest(headerData: headerData, on: connection)
                return
            }

            if accumulated.count > 32_768 || isComplete {
                self.sendSimpleResponse(status: "400 Bad Request", body: Data(), on: connection)
                return
            }

            self.readHTTPHeader(on: connection, buffer: accumulated)
        }
    }

    private func dispatchHTTPRequest(headerData: Data, on connection: NWConnection) {
        guard let rawHeader = String(data: headerData, encoding: .utf8) else {
            sendSimpleResponse(status: "400 Bad Request", body: Data(), on: connection)
            return
        }

        let lines = rawHeader.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            sendSimpleResponse(status: "400 Bad Request", body: Data(), on: connection)
            return
        }

        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else {
            sendSimpleResponse(status: "400 Bad Request", body: Data(), on: connection)
            return
        }

        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])
        let pathOnly = rawTarget.split(separator: "?", maxSplits: 1).first.map(String.init) ?? rawTarget

        guard method == "GET" || method == "HEAD" else {
            sendSimpleResponse(status: "405 Method Not Allowed", body: Data(), on: connection)
            return
        }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                headers[key] = val
            }
        }

        if pathOnly == "/api/catalog" {
            rebuildCatalog()
            lock.lock()
            let catalog = CompanionCatalogResponse(serverName: serverName, items: orderedItems)
            lock.unlock()
            guard let jsonData = try? JSONEncoder().encode(catalog) else {
                sendSimpleResponse(status: "500 Internal Server Error", body: Data(), on: connection)
                return
            }
            sendSimpleResponse(
                status: "200 OK",
                contentType: "application/json; charset=utf-8",
                body: method == "HEAD" ? Data() : jsonData,
                explicitContentLength: jsonData.count,
                on: connection
            )
            return
        }

        if pathOnly.hasPrefix("/media/") {
            let remainder = String(pathOnly.dropFirst("/media/".count))
            let idPart = remainder.split(separator: "/").first.map(String.init) ?? ""
            serveMedia(id: idPart, method: method, rangeHeader: headers["range"], on: connection)
            return
        }

        sendSimpleResponse(status: "404 Not Found", body: Data(), on: connection)
    }

    private func serveMedia(
        id: String,
        method: String,
        rangeHeader: String?,
        on connection: NWConnection
    ) {
        lock.lock()
        let entry = entriesByID[id]
        lock.unlock()

        guard let entry,
              let attrs = try? FileManager.default.attributesOfItem(atPath: entry.fileURL.path),
              let fileSize = (attrs[.size] as? NSNumber)?.int64Value,
              fileSize > 0 else {
            sendSimpleResponse(status: "404 Not Found", body: Data(), on: connection)
            return
        }

        let mimeType = Self.mimeType(forExtension: entry.fileURL.pathExtension.lowercased())

        let byteRange: ClosedRange<Int64>
        let statusLine: String
        var extraHeaders = "Accept-Ranges: bytes\r\n"

        if let rangeHeader {
            guard let parsed = CompanionHTTPRangeParser.parse(headerValue: rangeHeader, fileSize: fileSize) else {
                let resp = "HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\(fileSize)\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                connection.send(content: resp.data(using: .utf8), completion: .contentProcessed { _ in
                    connection.cancel()
                })
                return
            }
            byteRange = parsed
            statusLine = "HTTP/1.1 206 Partial Content"
            extraHeaders += "Content-Range: bytes \(parsed.lowerBound)-\(parsed.upperBound)/\(fileSize)\r\n"
        } else {
            byteRange = 0...(fileSize - 1)
            statusLine = "HTTP/1.1 200 OK"
        }

        let contentLength = byteRange.upperBound - byteRange.lowerBound + 1
        var headerLines = [
            statusLine,
            "Content-Type: \(mimeType)",
            "Content-Length: \(contentLength)",
            "Accept-Ranges: bytes"
        ]
        if let parsed = CompanionHTTPRangeParser.parse(headerValue: rangeHeader ?? "", fileSize: fileSize), rangeHeader != nil {
            headerLines.append("Content-Range: bytes \(parsed.lowerBound)-\(parsed.upperBound)/\(fileSize)")
        }
        headerLines.append("Connection: close")
        let headerString = headerLines.joined(separator: "\r\n") + "\r\n\r\n"

        guard let headerData = headerString.data(using: .utf8) else {
            connection.cancel()
            return
        }

        if method == "HEAD" {
            connection.send(
                content: headerData,
                contentContext: .finalMessage,
                isComplete: true,
                completion: .contentProcessed { _ in
                    connection.cancel()
                }
            )
            return
        }

        guard let handle = try? FileHandle(forReadingFrom: entry.fileURL) else {
            sendSimpleResponse(status: "500 Internal Server Error", body: Data(), on: connection)
            return
        }
        do {
            try handle.seek(toOffset: UInt64(byteRange.lowerBound))
        } catch {
            try? handle.close()
            sendSimpleResponse(status: "500 Internal Server Error", body: Data(), on: connection)
            return
        }

        connection.send(content: headerData, completion: .contentProcessed { [weak self] error in
            guard let self, error == nil else {
                try? handle.close()
                connection.cancel()
                return
            }
            self.streamNextChunk(handle: handle, remaining: contentLength, on: connection)
        })
    }

    private func streamNextChunk(handle: FileHandle, remaining: Int64, on connection: NWConnection) {
        guard remaining > 0 else {
            try? handle.close()
            connection.send(
                content: nil,
                contentContext: .finalMessage,
                isComplete: true,
                completion: .contentProcessed { _ in
                    connection.cancel()
                }
            )
            return
        }

        let chunkSize = Int(min(131_072, remaining))
        let chunk: Data
        do {
            chunk = try handle.read(upToCount: chunkSize) ?? Data()
        } catch {
            try? handle.close()
            connection.cancel()
            return
        }

        guard !chunk.isEmpty else {
            try? handle.close()
            connection.send(
                content: nil,
                contentContext: .finalMessage,
                isComplete: true,
                completion: .contentProcessed { _ in
                    connection.cancel()
                }
            )
            return
        }

        let nextRemaining = remaining - Int64(chunk.count)
        let isLast = (nextRemaining <= 0)
        connection.send(
            content: chunk,
            contentContext: isLast ? .finalMessage : .defaultMessage,
            isComplete: isLast,
            completion: .contentProcessed { [weak self] error in
                guard let self, error == nil else {
                    try? handle.close()
                    connection.cancel()
                    return
                }
                if isLast {
                    try? handle.close()
                    connection.cancel()
                } else {
                    self.streamNextChunk(handle: handle, remaining: nextRemaining, on: connection)
                }
            }
        )
    }

    private func sendSimpleResponse(
        status: String,
        contentType: String = "text/plain; charset=utf-8",
        body: Data,
        explicitContentLength: Int? = nil,
        on connection: NWConnection
    ) {
        let len = explicitContentLength ?? body.count
        let header = "HTTP/1.1 \(status)\r\nContent-Type: \(contentType)\r\nContent-Length: \(len)\r\nConnection: close\r\n\r\n"
        var payload = header.data(using: .utf8) ?? Data()
        payload.append(body)
        connection.send(
            content: payload,
            contentContext: .finalMessage,
            isComplete: true,
            completion: .contentProcessed { _ in
                connection.cancel()
            }
        )
    }

    // MARK: - Helpers

    private func loadSavedFolders() {
        let paths = UserDefaults.standard.stringArray(forKey: foldersDefaultsKey) ?? []
        sharedFolders = paths
            .map { URL(fileURLWithPath: $0).standardizedFileURL }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    private static func stableID(forPath path: String) -> String {
        let digest = SHA256.hash(data: Data(path.utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    private static func mimeType(forExtension ext: String) -> String {
        switch ext {
        case "mp4", "m4v": return "video/mp4"
        case "mov": return "video/quicktime"
        case "mkv": return "video/x-matroska"
        case "webm": return "video/webm"
        case "ts", "m2ts": return "video/mp2t"
        case "avi": return "video/x-msvideo"
        case "mp3": return "audio/mpeg"
        case "flac": return "audio/flac"
        case "m4a", "aac": return "audio/mp4"
        case "wav": return "audio/wav"
        default: return "application/octet-stream"
        }
    }

    public static func primaryLANIPv4() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }

        var fallback: String?
        var ptr: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let current = ptr {
            let flags = Int32(current.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0
            if isUp, !isLoopback,
               let addr = current.pointee.ifa_addr,
               addr.pointee.sa_family == UInt8(AF_INET) {
                var hostBuf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                let res = getnameinfo(
                    addr,
                    socklen_t(addr.pointee.sa_len),
                    &hostBuf,
                    socklen_t(hostBuf.count),
                    nil,
                    0,
                    NI_NUMERICHOST
                )
                if res == 0 {
                    let ip = hostBuf.withUnsafeBufferPointer { buf -> String in
                        let bytes = buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
                        return String(decoding: bytes, as: UTF8.self)
                    }
                    let ifName = String(cString: current.pointee.ifa_name)
                    if ifName == "en0" || ifName == "en1" {
                        return ip
                    }
                    if fallback == nil {
                        fallback = ip
                    }
                }
            }
            ptr = current.pointee.ifa_next
        }
        return fallback
    }

    private func updateUI(_ block: @escaping @Sendable () -> Void) {
        if Thread.isMainThread {
            block()
        } else {
            DispatchQueue.main.async(execute: block)
        }
    }
}
