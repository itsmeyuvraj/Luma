import CryptoKit
import Foundation
import Network
import Observation
import QuartzCore

public enum WatchPartyRole: String, Sendable {
    case idle
    case hosting
    case joined
}

public struct WatchPartyPeer: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public var rttMs: Double
    public var driftMs: Double

    public init(id: String, name: String, rttMs: Double = 0, driftMs: Double = 0) {
        self.id = id
        self.name = name
        self.rttMs = rttMs
        self.driftMs = driftMs
    }
}

public struct DiscoveredWatchRoom: Identifiable, Hashable, Sendable {
    public let id: String
    public let roomName: String
    public let endpointDescription: String

    public init(id: String, roomName: String, endpointDescription: String) {
        self.id = id
        self.roomName = roomName
        self.endpointDescription = endpointDescription
    }
}

public struct MediaFingerprint: Equatable, Hashable, Sendable, Codable {
    public let sha256Hex: String
    public let fileSize: Int64

    public init(sha256Hex: String, fileSize: Int64) {
        self.sha256Hex = sha256Hex
        self.fileSize = fileSize
    }

    /// Computes a deterministic SHA-256 fingerprint from file size + head/middle/tail 64 KB chunks (< 2 ms even on 50 GB MKVs).
    public static func compute(for fileURL: URL) -> MediaFingerprint? {
        guard fileURL.isFileURL,
              let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
              let sizeNum = attrs[.size] as? NSNumber,
              let handle = try? FileHandle(forReadingFrom: fileURL) else {
            return nil
        }
        defer { try? handle.close() }

        let size = sizeNum.int64Value
        let chunkSize = 65_536
        var hasher = SHA256()
        var sizeBE = size.bigEndian
        withUnsafeBytes(of: &sizeBE) { hasher.update(bufferPointer: $0) }

        let offsets: [UInt64]
        if size <= Int64(chunkSize * 3) {
            offsets = [0]
        } else {
            let mid = UInt64(max(0, size / 2 - Int64(chunkSize / 2)))
            let tail = UInt64(max(0, size - Int64(chunkSize)))
            offsets = [0, mid, tail]
        }

        for off in offsets {
            do {
                try handle.seek(toOffset: off)
                let readLen = size <= Int64(chunkSize * 3) ? Int(size) : chunkSize
                if let data = try handle.read(upToCount: max(0, readLen)), !data.isEmpty {
                    hasher.update(data: data)
                }
            } catch {
                continue
            }
        }

        let hex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return MediaFingerprint(sha256Hex: hex, fileSize: size)
    }
}

public enum WatchPartyDriftAction: Equatable, Sendable {
    case restoreBaseRate(Double)
    case nudgeRate(Double)
    case hardSeek(TimeInterval)
}

/// Computes RTT-compensated target PTS and imperceptible `0.98x..1.02x` micro-rate drift lock.
public enum WatchPartyDriftController {
    public static func compensatedHostPTS(
        hostPTS: TimeInterval,
        hostIsPlaying: Bool,
        hostRate: Double,
        rttSeconds: TimeInterval
    ) -> TimeInterval {
        let halfRTT = max(0, min(2.0, rttSeconds)) * 0.5
        return max(0, hostPTS + (hostIsPlaying ? halfRTT * hostRate : 0))
    }

    public static func evaluate(
        localPTS: TimeInterval,
        targetHostPTS: TimeInterval,
        hostRate: Double,
        currentlyNudged: Bool
    ) -> (action: WatchPartyDriftAction, driftMs: Double) {
        let drift = localPTS - targetHostPTS
        let absDrift = abs(drift)
        let driftMs = drift * 1000.0

        if absDrift > 0.500 {
            return (.hardSeek(targetHostPTS), driftMs)
        }
        let triggerThreshold = currentlyNudged ? 0.025 : 0.040
        if absDrift >= triggerThreshold {
            // Positive drift = local is ahead -> slow slightly (0.98x); negative drift = behind -> catch up (1.02x).
            let factor = drift > 0 ? 0.98 : 1.02
            return (.nudgeRate(max(0.25, min(3.0, hostRate * factor))), driftMs)
        }
        return (.restoreBaseRate(hostRate), driftMs)
    }
}

public enum WatchPartyMessage: Codable, Equatable, Sendable {
    case hello(peerID: String, peerName: String, pin: String?, fingerprint: MediaFingerprint)
    case welcome(accepted: Bool, hostID: String, hostName: String, reason: String?, currentPTS: Double, isPlaying: Bool, rate: Double)
    case ping(seq: UInt64, sentHostTime: Double)
    case pong(seq: UInt64, echoedHostTime: Double, hostPTS: Double, isPlaying: Bool, rate: Double)
    case state(isPlaying: Bool, mediaPTS: Double, rate: Double, seq: UInt64)
    case seek(targetPTS: Double, isPlaying: Bool, rate: Double)
}

public enum WatchPartyFraming {
    public static func encode(_ msg: WatchPartyMessage) -> Data? {
        guard let json = try? JSONEncoder().encode(msg) else { return nil }
        var lenBE = UInt32(json.count).bigEndian
        var out = Data(bytes: &lenBE, count: 4)
        out.append(json)
        return out
    }

    public static func extractMessages(from buffer: inout Data) -> [WatchPartyMessage] {
        var result: [WatchPartyMessage] = []
        while buffer.count >= 4 {
            let len: UInt32 = buffer.withUnsafeBytes { raw in
                let ptr = raw.bindMemory(to: UInt32.self)
                return UInt32(bigEndian: ptr[0])
            }
            guard len <= 1_048_576 else {
                buffer.removeAll()
                break
            }
            let totalLen = 4 + Int(len)
            guard buffer.count >= totalLen else { break }
            let payload = buffer.subdata(in: 4..<totalLen)
            buffer.removeSubrange(0..<totalLen)
            if let decoded = try? JSONDecoder().decode(WatchPartyMessage.self, from: payload) {
                result.append(decoded)
            }
        }
        return result
    }
}

public protocol WatchPartyPeerConnection: AnyObject, Sendable {
    var id: String { get }
    var onMessage: (@Sendable (WatchPartyMessage) -> Void)? { get set }
    var onDisconnect: (@Sendable () -> Void)? { get set }
    func send(_ message: WatchPartyMessage)
    func close()
}

public protocol WatchPartyTransport: AnyObject, Sendable {
    var onIncomingConnection: (@Sendable (WatchPartyPeerConnection) -> Void)? { get set }
    var onRoomsDiscovered: (@Sendable ([DiscoveredWatchRoom]) -> Void)? { get set }
    func startAdvertising(roomName: String) throws
    func startBrowsing()
    func connect(toRoomID roomID: String) -> WatchPartyPeerConnection?
    func stopAll()
}

// MARK: - Production Apple Network.framework Bonjour Transport

private final class NWWatchConnectionBox: WatchPartyPeerConnection, @unchecked Sendable {
    let id: String
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let lock = NSLock()
    private var rxBuffer = Data()
    private var isClosed = false
    var onMessage: (@Sendable (WatchPartyMessage) -> Void)?
    var onDisconnect: (@Sendable () -> Void)?

    init(id: String = UUID().uuidString, connection: NWConnection, queue: DispatchQueue) {
        self.id = id
        self.connection = connection
        self.queue = queue
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                self?.receiveNext()
            case .failed, .cancelled:
                self?.handleClosed()
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    func send(_ message: WatchPartyMessage) {
        guard let framed = WatchPartyFraming.encode(message) else { return }
        lock.lock()
        let closed = isClosed
        lock.unlock()
        guard !closed else { return }
        connection.send(content: framed, completion: .contentProcessed { _ in })
    }

    func close() {
        lock.lock()
        guard !isClosed else { lock.unlock(); return }
        isClosed = true
        lock.unlock()
        connection.cancel()
    }

    private func handleClosed() {
        lock.lock()
        let already = isClosed
        isClosed = true
        lock.unlock()
        if !already {
            onDisconnect?()
        }
    }

    private func receiveNext() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                var extracted: [WatchPartyMessage] = []
                self.lock.lock()
                self.rxBuffer.append(data)
                extracted = WatchPartyFraming.extractMessages(from: &self.rxBuffer)
                self.lock.unlock()
                for msg in extracted {
                    self.onMessage?(msg)
                }
            }
            if isComplete || error != nil {
                self.handleClosed()
            } else {
                self.receiveNext()
            }
        }
    }
}

public final class BonjourWatchPartyTransport: WatchPartyTransport, @unchecked Sendable {
    public static let serviceType = "_luma-sync._tcp"

    private let queue = DispatchQueue(label: "com.luma.watchparty.net", qos: .userInitiated)
    private let lock = NSLock()
    private var listener: NWListener?
    private var browser: NWBrowser?
    private var discoveredEndpoints: [String: (name: String, endpoint: NWEndpoint)] = [:]

    public var onIncomingConnection: (@Sendable (WatchPartyPeerConnection) -> Void)?
    public var onRoomsDiscovered: (@Sendable ([DiscoveredWatchRoom]) -> Void)?

    public init() {}

    deinit {
        stopAll()
    }

    public func startAdvertising(roomName: String) throws {
        stopAll()
        let params = NWParameters.tcp
        params.includePeerToPeer = true
        let newListener = try NWListener(using: params)
        newListener.service = NWListener.Service(name: roomName, type: Self.serviceType)
        newListener.newConnectionHandler = { [weak self] nwConn in
            guard let self else { return }
            let box = NWWatchConnectionBox(connection: nwConn, queue: self.queue)
            self.onIncomingConnection?(box)
        }
        newListener.start(queue: queue)
        lock.lock()
        self.listener = newListener
        lock.unlock()
    }

    public func startBrowsing() {
        lock.lock()
        browser?.cancel()
        browser = nil
        discoveredEndpoints.removeAll()
        lock.unlock()

        let params = NWParameters.tcp
        params.includePeerToPeer = true
        let newBrowser = NWBrowser(for: .bonjour(type: Self.serviceType, domain: "local."), using: params)
        newBrowser.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self else { return }
            var map: [String: (String, NWEndpoint)] = [:]
            var rooms: [DiscoveredWatchRoom] = []
            for r in results {
                if case .service(let name, _, let domain, _) = r.endpoint {
                    let key = "\(name).\(domain)"
                    map[key] = (name, r.endpoint)
                    rooms.append(DiscoveredWatchRoom(id: key, roomName: name, endpointDescription: domain))
                }
            }
            self.lock.lock()
            self.discoveredEndpoints = map
            self.lock.unlock()
            self.onRoomsDiscovered?(rooms.sorted { $0.roomName.localizedCaseInsensitiveCompare($1.roomName) == .orderedAscending })
        }
        newBrowser.start(queue: queue)
        lock.lock()
        self.browser = newBrowser
        lock.unlock()
    }

    public func connect(toRoomID roomID: String) -> WatchPartyPeerConnection? {
        lock.lock()
        let target = discoveredEndpoints[roomID]
        lock.unlock()
        guard let target else { return nil }
        let params = NWParameters.tcp
        params.includePeerToPeer = true
        let nwConn = NWConnection(to: target.endpoint, using: params)
        return NWWatchConnectionBox(connection: nwConn, queue: queue)
    }

    public func stopAll() {
        lock.lock()
        let l = listener
        let b = browser
        listener = nil
        browser = nil
        discoveredEndpoints.removeAll()
        lock.unlock()
        l?.cancel()
        b?.cancel()
    }
}

/// Deterministic in-memory transport pair allowing unit tests to verify Watch Together protocol,
/// PIN validation, partial SHA-256 fingerprint rejection, RTT estimation, and rate drift convergence.
public final class InMemoryWatchPartyHub: @unchecked Sendable {
    public final class EndpointTransport: WatchPartyTransport, @unchecked Sendable {
        public let name: String
        private weak var hub: InMemoryWatchPartyHub?
        public var onIncomingConnection: (@Sendable (WatchPartyPeerConnection) -> Void)?
        public var onRoomsDiscovered: (@Sendable ([DiscoveredWatchRoom]) -> Void)?

        init(name: String, hub: InMemoryWatchPartyHub) {
            self.name = name
            self.hub = hub
        }

        public func startAdvertising(roomName: String) throws {
            hub?.registerHost(roomName: roomName, transport: self)
        }

        public func startBrowsing() {
            hub?.notifyBrowser(self)
        }

        public func connect(toRoomID roomID: String) -> WatchPartyPeerConnection? {
            hub?.connect(client: self, roomID: roomID)
        }

        public func stopAll() {
            hub?.unregister(self)
        }
    }

    private final class LinkedConnection: WatchPartyPeerConnection, @unchecked Sendable {
        let id = UUID().uuidString
        weak var remote: LinkedConnection?
        var simulatedOneWayDelaySeconds: TimeInterval = 0
        var onMessage: (@Sendable (WatchPartyMessage) -> Void)?
        var onDisconnect: (@Sendable () -> Void)?

        func send(_ message: WatchPartyMessage) {
            guard let target = remote else { return }
            let delay = max(0, simulatedOneWayDelaySeconds)
            if delay <= 0.0001 {
                target.onMessage?(message)
            } else {
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + delay) {
                    target.onMessage?(message)
                }
            }
        }

        func close() {
            let r = remote
            remote = nil
            r?.remote = nil
            r?.onDisconnect?()
        }
    }

    private let lock = NSLock()
    private var hosts: [String: EndpointTransport] = [:]
    private var browsers: [EndpointTransport] = []
    public var simulatedOneWayDelaySeconds: TimeInterval = 0

    public init() {}

    public func makeTransport(name: String) -> EndpointTransport {
        EndpointTransport(name: name, hub: self)
    }

    private func registerHost(roomName: String, transport: EndpointTransport) {
        lock.lock()
        hosts[roomName] = transport
        let activeBrowsers = browsers
        let rooms = hosts.keys.sorted().map { DiscoveredWatchRoom(id: $0, roomName: $0, endpointDescription: "memory") }
        lock.unlock()
        for b in activeBrowsers {
            b.onRoomsDiscovered?(rooms)
        }
    }

    private func notifyBrowser(_ browser: EndpointTransport) {
        lock.lock()
        browsers.append(browser)
        let rooms = hosts.keys.sorted().map { DiscoveredWatchRoom(id: $0, roomName: $0, endpointDescription: "memory") }
        lock.unlock()
        browser.onRoomsDiscovered?(rooms)
    }

    private func connect(client: EndpointTransport, roomID: String) -> WatchPartyPeerConnection? {
        lock.lock()
        guard let host = hosts[roomID] else { lock.unlock(); return nil }
        let delay = simulatedOneWayDelaySeconds
        lock.unlock()

        let a = LinkedConnection()
        let b = LinkedConnection()
        a.remote = b
        b.remote = a
        a.simulatedOneWayDelaySeconds = delay
        b.simulatedOneWayDelaySeconds = delay
        host.onIncomingConnection?(b)
        return a
    }

    private func unregister(_ transport: EndpointTransport) {
        lock.lock()
        hosts = hosts.filter { $0.value !== transport }
        browsers.removeAll { $0 === transport }
        lock.unlock()
    }
}

/// Manages Watch Together P2P host/client sync state without creating background sockets until activated.
@Observable
public final class WatchPartyService: @unchecked Sendable {
    public private(set) var role: WatchPartyRole = .idle
    public private(set) var roomName: String = ""
    public private(set) var activePIN: String?
    public private(set) var discoveredRooms: [DiscoveredWatchRoom] = []
    public private(set) var connectedPeers: [WatchPartyPeer] = []
    public private(set) var statusMessage: String = ""
    public private(set) var lastRTTMs: Double = 0
    public private(set) var lastDriftMs: Double = 0

    @ObservationIgnored public var localMediaFingerprintProvider: (@Sendable () -> MediaFingerprint?)?
    @ObservationIgnored public var localPlaybackStateProvider: (@Sendable () -> (pts: Double, isPlaying: Bool, rate: Double))?
    @ObservationIgnored public var onApplyRemoteSeek: (@Sendable (_ targetPTS: Double, _ shouldPlay: Bool, _ baseRate: Double) -> Void)?
    @ObservationIgnored public var onApplyRemotePlayPause: (@Sendable (_ isPlaying: Bool, _ pts: Double, _ rate: Double) -> Void)?
    @ObservationIgnored public var onApplyDriftRate: (@Sendable (_ rate: Double) -> Void)?

    private let transport: WatchPartyTransport
    private let localPeerID = UUID().uuidString
    private let localPeerName: String
    private let lock = NSLock()
    private var hostConnections: [String: WatchPartyPeerConnection] = [:]
    private var clientConnection: WatchPartyPeerConnection?
    private var heartbeatTimer: Timer?
    private var pingSeq: UInt64 = 0
    private var stateSeq: UInt64 = 0
    private var pendingPings: [UInt64: Double] = [:]
    private var activePINLocked: String?
    private var roleLocked: WatchPartyRole = .idle
    private var isApplyingRemoteCommand = false
    private var currentlyNudged = false

    public init(
        peerName: String = Host.current().localizedName ?? "Mac",
        transport: WatchPartyTransport = BonjourWatchPartyTransport()
    ) {
        self.localPeerName = peerName
        self.transport = transport

        transport.onRoomsDiscovered = { [weak self] rooms in
            DispatchQueue.main.async {
                self?.discoveredRooms = rooms
            }
        }
        transport.onIncomingConnection = { [weak self] conn in
            self?.handleIncomingPeerConnection(conn)
        }
    }

    deinit {
        tearDownTransportsSync()
    }

    private func tearDownTransportsSync() {
        lock.lock()
        let hostConns = Array(hostConnections.values)
        hostConnections.removeAll()
        let clientConn = clientConnection
        clientConnection = nil
        pendingPings.removeAll()
        currentlyNudged = false
        roleLocked = .idle
        activePINLocked = nil
        let timer = heartbeatTimer
        heartbeatTimer = nil
        lock.unlock()

        if let timer {
            if Thread.isMainThread {
                timer.invalidate()
            } else {
                let box = UncheckedTimerBox(timer)
                DispatchQueue.main.async {
                    box.timer.invalidate()
                }
            }
        }
        for c in hostConns { c.close() }
        clientConn?.close()
        transport.stopAll()
    }

    private struct UncheckedTimerBox: @unchecked Sendable {
        let timer: Timer
        init(_ timer: Timer) { self.timer = timer }
    }

    public func hostRoom(roomName: String? = nil, pin: String? = nil) {
        leaveRoom()
        let title = (roomName?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? "\(localPeerName)'s Luma Room"
        let trimmedPin = pin?.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedPin = (trimmedPin?.isEmpty == false) ? trimmedPin : nil

        do {
            try transport.startAdvertising(roomName: title)
            lock.lock()
            roleLocked = .hosting
            activePINLocked = normalizedPin
            lock.unlock()
            DispatchQueue.main.async {
                self.role = .hosting
                self.roomName = title
                self.activePIN = normalizedPin
                self.statusMessage = "Room ready: \"\(title)\""
                self.startHeartbeatTimer()
            }
        } catch {
            DispatchQueue.main.async {
                self.statusMessage = "Couldn't start room: \(error.localizedDescription)"
            }
        }
    }

    public func startDiscovery() {
        lock.lock()
        let isIdle = (roleLocked == .idle)
        lock.unlock()
        transport.startBrowsing()
        DispatchQueue.main.async {
            if isIdle && self.statusMessage.isEmpty {
                self.statusMessage = "Looking for nearby Watch Together rooms…"
            }
        }
    }

    public func stopDiscoveryIfIdle() {
        lock.lock()
        let isIdle = (roleLocked == .idle)
        lock.unlock()
        guard isIdle else { return }
        transport.stopAll()
        DispatchQueue.main.async {
            if self.role == .idle && self.statusMessage == "Looking for nearby Watch Together rooms…" {
                self.statusMessage = ""
            }
        }
    }

    public func joinRoom(_ room: DiscoveredWatchRoom, pin: String? = nil) {
        leaveRoom()
        guard let fingerprint = localMediaFingerprintProvider?() else {
            DispatchQueue.main.async {
                self.statusMessage = "Open the same video file before joining a room."
            }
            return
        }
        guard let conn = transport.connect(toRoomID: room.id) else {
            DispatchQueue.main.async {
                self.statusMessage = "Unable to connect to \(room.roomName)."
            }
            return
        }

        lock.lock()
        clientConnection = conn
        roleLocked = .joined
        activePINLocked = pin
        lock.unlock()

        conn.onMessage = { [weak self] msg in
            self?.handleClientMessage(msg)
        }
        conn.onDisconnect = { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let wasJoined = (self.roleLocked == .joined)
            self.lock.unlock()
            guard wasJoined else { return }
            self.leaveRoom(statusMessage: "Disconnected from host.")
        }

        DispatchQueue.main.async {
            self.role = .joined
            self.roomName = room.roomName
            self.activePIN = pin
            self.statusMessage = "Connecting to \(room.roomName)…"
            self.startHeartbeatTimer()
        }

        conn.send(.hello(
            peerID: localPeerID,
            peerName: localPeerName,
            pin: pin,
            fingerprint: fingerprint
        ))
    }

    public func leaveRoom(statusMessage: String = "") {
        tearDownTransportsSync()

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.role = .idle
            self.roomName = ""
            self.activePIN = nil
            self.connectedPeers = []
            self.lastRTTMs = 0
            self.lastDriftMs = 0
            self.statusMessage = statusMessage
        }
    }

    /// Broadcasts local user playback actions when acting as room host.
    public func broadcastHostPlayPause(isPlaying: Bool, currentPTS: Double, rate: Double) {
        lock.lock()
        let isHosting = (roleLocked == .hosting)
        let conns = Array(hostConnections.values)
        let suppress = isApplyingRemoteCommand
        stateSeq &+= 1
        let seq = stateSeq
        lock.unlock()
        guard isHosting, !suppress, !conns.isEmpty else { return }
        let pkt = WatchPartyMessage.state(isPlaying: isPlaying, mediaPTS: currentPTS, rate: rate, seq: seq)
        for c in conns { c.send(pkt) }
    }

    public func broadcastHostSeek(targetPTS: Double, isPlaying: Bool, rate: Double) {
        lock.lock()
        let isHosting = (roleLocked == .hosting)
        let conns = Array(hostConnections.values)
        let suppress = isApplyingRemoteCommand
        lock.unlock()
        guard isHosting, !suppress, !conns.isEmpty else { return }
        let pkt = WatchPartyMessage.seek(targetPTS: targetPTS, isPlaying: isPlaying, rate: rate)
        for c in conns { c.send(pkt) }
    }

    // MARK: - Message Handling

    private func handleIncomingPeerConnection(_ conn: WatchPartyPeerConnection) {
        let connKey = conn.id
        conn.onDisconnect = { [weak self] in
            self?.lock.lock()
            self?.hostConnections.removeValue(forKey: connKey)
            self?.lock.unlock()
            DispatchQueue.main.async {
                self?.connectedPeers.removeAll { $0.id == connKey }
            }
        }
        conn.onMessage = { [weak self] msg in
            self?.handleHostMessage(msg, from: conn, connKey: connKey)
        }
    }

    private func localPlaybackSnapshot() -> (pts: Double, isPlaying: Bool, rate: Double) {
        localPlaybackStateProvider?() ?? (pts: 0, isPlaying: false, rate: 1.0)
    }

    private func handleHostMessage(_ msg: WatchPartyMessage, from conn: WatchPartyPeerConnection, connKey: String) {
        switch msg {
        case .hello(_, let peerName, let clientPin, let clientFP):
            lock.lock()
            let requiredPin = activePINLocked
            lock.unlock()
            if let requiredPin, requiredPin != (clientPin ?? "") {
                let st = localPlaybackSnapshot()
                conn.send(.welcome(accepted: false, hostID: localPeerID, hostName: localPeerName, reason: "Wrong room passcode.", currentPTS: st.pts, isPlaying: st.isPlaying, rate: st.rate))
                conn.close()
                return
            }
            if let localFP = localMediaFingerprintProvider?(),
               localFP != clientFP {
                let st = localPlaybackSnapshot()
                conn.send(.welcome(accepted: false, hostID: localPeerID, hostName: localPeerName, reason: "Please open the same video file as the host.", currentPTS: st.pts, isPlaying: st.isPlaying, rate: st.rate))
                conn.close()
                return
            }

            lock.lock()
            hostConnections[connKey] = conn
            lock.unlock()
            let st = localPlaybackSnapshot()
            conn.send(.welcome(accepted: true, hostID: localPeerID, hostName: localPeerName, reason: nil, currentPTS: st.pts, isPlaying: st.isPlaying, rate: st.rate))
            DispatchQueue.main.async {
                if !self.connectedPeers.contains(where: { $0.id == connKey }) {
                    self.connectedPeers.append(WatchPartyPeer(id: connKey, name: peerName))
                }
            }

        case .ping(let seq, let sentHostTime):
            let st = localPlaybackSnapshot()
            conn.send(.pong(seq: seq, echoedHostTime: sentHostTime, hostPTS: st.pts, isPlaying: st.isPlaying, rate: st.rate))

        default:
            break
        }
    }

    private func handleClientMessage(_ msg: WatchPartyMessage) {
        switch msg {
        case .welcome(let accepted, let hostID, let hostName, let reason, let hostPTS, let isPlaying, let rate):
            guard accepted else {
                leaveRoom(statusMessage: reason ?? "Couldn't join the room.")
                return
            }
            DispatchQueue.main.async {
                self.connectedPeers = [WatchPartyPeer(id: hostID, name: "\(hostName) (Host)")]
                self.statusMessage = "Watching with \(hostName)"
            }
            performRemoteAction {
                self.onApplyRemoteSeek?(hostPTS, isPlaying, rate)
            }

        case .state(let isPlaying, let mediaPTS, let rate, _):
            performRemoteAction {
                self.onApplyRemotePlayPause?(isPlaying, mediaPTS, rate)
            }

        case .seek(let targetPTS, let isPlaying, let rate):
            performRemoteAction {
                self.onApplyRemoteSeek?(targetPTS, isPlaying, rate)
            }

        case .pong(let seq, let echoedHostTime, let hostPTS, let hostIsPlaying, let hostRate):
            let now = CACurrentMediaTime()
            lock.lock()
            let started = pendingPings.removeValue(forKey: seq) ?? echoedHostTime
            let wasNudged = currentlyNudged
            lock.unlock()
            let rtt = max(0, min(4.0, now - started))
            let targetPTS = WatchPartyDriftController.compensatedHostPTS(
                hostPTS: hostPTS,
                hostIsPlaying: hostIsPlaying,
                hostRate: hostRate,
                rttSeconds: rtt
            )
            let localState = localPlaybackSnapshot()
            let evaluation = WatchPartyDriftController.evaluate(
                localPTS: localState.pts,
                targetHostPTS: targetPTS,
                hostRate: hostRate,
                currentlyNudged: wasNudged
            )

            switch evaluation.action {
            case .hardSeek(let seekTarget):
                lock.lock(); currentlyNudged = false; lock.unlock()
                performRemoteAction { self.onApplyRemoteSeek?(seekTarget, hostIsPlaying, hostRate) }
            case .nudgeRate(let newRate):
                lock.lock(); currentlyNudged = true; lock.unlock()
                performRemoteAction { self.onApplyDriftRate?(newRate) }
            case .restoreBaseRate(let baseRate):
                if wasNudged {
                    lock.lock(); currentlyNudged = false; lock.unlock()
                    performRemoteAction { self.onApplyDriftRate?(baseRate) }
                }
            }

            let rttMs = rtt * 1000.0
            DispatchQueue.main.async {
                self.lastRTTMs = rttMs
                self.lastDriftMs = evaluation.driftMs
                if !self.connectedPeers.isEmpty {
                    self.connectedPeers[0].rttMs = rttMs
                    self.connectedPeers[0].driftMs = evaluation.driftMs
                }
            }

        default:
            break
        }
    }

    private func performRemoteAction(_ block: @escaping () -> Void) {
        lock.lock()
        isApplyingRemoteCommand = true
        lock.unlock()
        defer {
            lock.lock()
            isApplyingRemoteCommand = false
            lock.unlock()
        }
        block()
    }

    private func startHeartbeatTimer() {
        heartbeatTimer?.invalidate()
        let timer = Timer(timeInterval: 0.75, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.sendHeartbeatTick()
        }
        RunLoop.main.add(timer, forMode: .common)
        heartbeatTimer = timer
    }

    private func sendHeartbeatTick() {
        lock.lock()
        let roleSnapshot = roleLocked
        let clientConn = clientConnection
        let hostConns = Array(hostConnections.values)
        lock.unlock()

        if roleSnapshot == .joined, let clientConn {
            lock.lock()
            pingSeq &+= 1
            let seq = pingSeq
            let now = CACurrentMediaTime()
            pendingPings[seq] = now
            lock.unlock()
            clientConn.send(.ping(seq: seq, sentHostTime: now))
        } else if roleSnapshot == .hosting, !hostConns.isEmpty {
            let st = localPlaybackSnapshot()
            lock.lock()
            stateSeq &+= 1
            let seq = stateSeq
            lock.unlock()
            let msg = WatchPartyMessage.state(isPlaying: st.isPlaying, mediaPTS: st.pts, rate: st.rate, seq: seq)
            for c in hostConns { c.send(msg) }
        }
    }
}
