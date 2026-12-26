import Foundation
import Network

/// Loopback TCP bridge (`127.0.0.1`) between the Skydive host app and its
/// bundled `SkydiveKeyboard` extension. Delivers arbitrary Unicode text
/// directly via `UITextDocumentProxy.insertText(_:)`, bypassing all active
/// iOS/third-party IMEs without touching `UIPasteboard`.
///
/// All `Network.framework` objects live exclusively on `queue` so this class
/// conforms cleanly to Swift 6 strict concurrency.
public final class SkydiveKeyboardBridge: @unchecked Sendable {
    public static let defaultPort: UInt16 = 47891
    public static let shared = SkydiveKeyboardBridge(port: defaultPort)

    public struct Diagnostics: Sendable, Equatable {
        public let isConnected: Bool
        public let hasEverConnected: Bool
        public let boundPort: UInt16
        public let lastSwitchOutcome: String
    }

    public enum BridgeError: Error, Equatable, Sendable {
        case notConnected
        case timeout
        case rejected(String)
        case encodingFailed
    }

    private struct InboundMessage: Decodable {
        let type: String
        let id: String?
        let fullAccess: Bool?
        let ok: Bool?
        let error: String?
    }

    private struct ConnectionState {
        let connection: NWConnection
        var instanceID: String?
        var fullAccess: Bool = false
        var buffer = Data()
        var lastSeen = ProcessInfo.processInfo.systemUptime
    }

    private static let maxLineBytes = 128 * 1024
    private static let staleConnectionAgeSeconds: Double = 7.5

    private let queue = DispatchQueue(label: "skydive.keyboard.bridge.host")
    private let requestedPort: UInt16

    private var listener: NWListener?
    private var listenerID = UUID()
    private var listenerStartedAt: Double = -.infinity
    private var actualPort: UInt16 = 0
    private var sessionActive = false
    private var testMode = false
    private var connections: [UUID: ConnectionState] = [:]
    private var activeConnectionID: UUID?
    private var everConnected = false
    private var lastSwitchOutcome = "none"
    private var lastCommandTimestamp: Double = 0
    private var pendingAcks: [String: CheckedContinuation<Void, Error>] = [:]
    private var readyWaiters: [UUID: CheckedContinuation<Bool, Never>] = [:]

    public init(port: UInt16 = defaultPort) {
        self.requestedPort = port
    }

    /// Starts the IPv4 loopback listener (`127.0.0.1`) if not already running.
    public func start() {
        queue.async { [weak self] in
            self?.startLocked()
        }
    }

    /// Starts the loopback listener and returns the bound port (useful with `port == 0` in tests).
    public func startAndWaitForPort(timeout: Duration = .seconds(2)) async -> UInt16? {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        start()
        while ContinuousClock.now < deadline {
            let port = queue.sync { actualPort }
            if port != 0 { return port }
            try? await Task.sleep(for: .milliseconds(15))
        }
        return queue.sync { actualPort != 0 ? actualPort : nil }
    }

    public func stop() {
        queue.async { [weak self] in
            self?.stopLocked()
        }
    }

    /// Replaces a potentially stale listener unless a keyboard peer is already active.
    public func rebindIfNeeded() {
        queue.async { [weak self] in
            self?.rebindIfNeededLocked()
        }
    }

    public func setSessionActive(_ active: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            self.sessionActive = active
            if active && self.listener == nil { self.startLocked() }
            if !active && !self.testMode { self.requestNextKeyboardLocked() }
            self.broadcastWelcomeLocked()
        }
    }

    public func setTestMode(_ active: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            self.testMode = active
            if active && self.listener == nil { self.startLocked() }
            self.broadcastWelcomeLocked()
        }
    }

    /// Asks the active keyboard to switch away without waiting for an ACK.
    public func requestNextKeyboard() {
        queue.async { [weak self] in
            self?.requestNextKeyboardLocked()
        }
    }

    public func recordSwitchOutcome(_ outcome: String) {
        queue.async { [weak self] in
            self?.lastSwitchOutcome = outcome
        }
    }

    public func diagnostics() -> Diagnostics {
        queue.sync {
            Diagnostics(
                isConnected: activeConnectionLocked() != nil,
                hasEverConnected: everConnected,
                boundPort: actualPort,
                lastSwitchOutcome: lastSwitchOutcome
            )
        }
    }

    public var isConnected: Bool {
        queue.sync {
            activeConnectionLocked() != nil
        }
    }

    private func activeConnectionLocked() -> (UUID, ConnectionState)? {
        let now = ProcessInfo.processInfo.systemUptime
        while let id = activeConnectionID {
            guard let state = connections[id] else {
                activeConnectionID = connections.first(where: { $0.value.fullAccess })?.key
                continue
            }
            if !state.fullAccess || (now - state.lastSeen) > Self.staleConnectionAgeSeconds {
                state.connection.cancel()
                removeConnectionLocked(id)
                continue
            }
            return (id, state)
        }
        return nil
    }

    public var hasEverConnected: Bool {
        queue.sync { everConnected }
    }

    /// Monotonic `systemUptime` of the most recent text-editing command sent over the bridge.
    public var lastCommandAt: Double {
        queue.sync { lastCommandTimestamp }
    }

    public var boundPort: UInt16 {
        queue.sync { actualPort }
    }

    /// Waits up to `timeout` for `SkydiveKeyboard` to connect and report ready.
    public func waitUntilConnected(timeout: Duration = .milliseconds(450)) async -> Bool {
        if isConnected { return true }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                queue.async { [weak self] in
                    guard let self else {
                        continuation.resume(returning: false)
                        return
                    }
                    if self.activeConnectionLocked() != nil {
                        continuation.resume(returning: true)
                        return
                    }
                    self.readyWaiters[waiterID] = continuation
                    let ns = max(1, Int(timeout.components.seconds) * 1_000_000_000 + Int(timeout.components.attoseconds / 1_000_000_000))
                    self.queue.asyncAfter(deadline: .now() + .nanoseconds(ns)) { [weak self] in
                        guard let self, let pending = self.readyWaiters.removeValue(forKey: waiterID) else { return }
                        pending.resume(returning: false)
                    }
                }
            }
        } onCancel: {
            queue.async { [weak self] in
                guard let self, let pending = self.readyWaiters.removeValue(forKey: waiterID) else { return }
                pending.resume(returning: false)
            }
        }
    }

    /// Sends Unicode text to the active `SkydiveKeyboard` extension and waits for ACK.
    public func insertText(_ text: String, timeout: Duration = .seconds(2)) async throws {
        try await sendCommand(
            ["type": "insert", "text": text],
            timeout: timeout
        )
    }

    /// Sends backward-delete commands to the active `SkydiveKeyboard` extension.
    public func deleteBackward(count: Int = 1, timeout: Duration = .seconds(2)) async throws {
        try await sendCommand(
            ["type": "delete", "count": max(1, min(count, 200))],
            timeout: timeout
        )
    }

    private func sendCommand(_ base: [String: Any], timeout: Duration) async throws {
        let jobID = UUID().uuidString
        var payload = base
        payload["id"] = jobID
        guard var data = try? JSONSerialization.data(withJSONObject: payload) else {
            throw BridgeError.encodingFailed
        }
        data.append(0x0A)
        let wireBytes = data

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                queue.async { [weak self] in
                    guard let self else {
                        continuation.resume(throwing: BridgeError.notConnected)
                        return
                    }
                    guard let (activeID, state) = self.activeConnectionLocked() else {
                        continuation.resume(throwing: BridgeError.notConnected)
                        return
                    }
                    self.lastCommandTimestamp = ProcessInfo.processInfo.systemUptime
                    self.pendingAcks[jobID] = continuation
                    state.connection.send(content: wireBytes, completion: .contentProcessed { [weak self] error in
                        guard error != nil, let bridge = self else { return }
                        bridge.queue.async {
                            bridge.connections[activeID]?.connection.cancel()
                            bridge.removeConnectionLocked(activeID)
                            bridge.failAckLocked(jobID, error: BridgeError.notConnected)
                        }
                    })
                    let ns = max(1, Int(timeout.components.seconds) * 1_000_000_000 + Int(timeout.components.attoseconds / 1_000_000_000))
                    self.queue.asyncAfter(deadline: .now() + .nanoseconds(ns)) { [weak self] in
                        guard let self, self.pendingAcks[jobID] != nil else { return }
                        // Drop unresponsive/suspended keyboard peer so switchToSkydiveKeyboard
                        // does not mistake a zombie socket for an active keyboard.
                        self.connections[activeID]?.connection.cancel()
                        self.removeConnectionLocked(activeID)
                        self.failAckLocked(jobID, error: BridgeError.timeout)
                    }
                }
            }
        } onCancel: {
            queue.async { [weak self] in
                self?.failAckLocked(jobID, error: CancellationError())
            }
        }
    }

    // MARK: - Queue-isolated implementation

    private func startLocked() {
        if listener != nil { return }
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        if requestedPort != 0, let nwPort = NWEndpoint.Port(rawValue: requestedPort) {
            params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: nwPort)
        } else {
            params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        }
        guard let newListener = try? NWListener(using: params) else { return }
        let lid = UUID()
        self.listener = newListener
        self.listenerID = lid
        self.listenerStartedAt = ProcessInfo.processInfo.systemUptime

        newListener.stateUpdateHandler = { [weak self] state in
            guard let self, self.listenerID == lid else { return }
            switch state {
            case .ready:
                self.actualPort = self.listener?.port?.rawValue ?? self.requestedPort
            case .waiting, .failed:
                self.cancelListenerLocked()
                let retryID = self.listenerID
                // Retry binding shortly if the OS briefly reclaimed sockets after backgrounding.
                self.queue.asyncAfter(deadline: .now() + .milliseconds(500)) { [weak self] in
                    guard let self, self.listenerID == retryID else { return }
                    self.startLocked()
                }
            case .cancelled:
                self.cancelListenerLocked()
            default:
                break
            }
        }

        newListener.newConnectionHandler = { [weak self] conn in
            guard let self, self.listenerID == lid else {
                conn.cancel()
                return
            }
            self.acceptConnectionLocked(conn)
        }
        newListener.start(queue: queue)
    }

    private func rebindIfNeededLocked() {
        guard activeConnectionLocked() == nil else { return }
        if listener != nil && (ProcessInfo.processInfo.systemUptime - listenerStartedAt) < 1.0 {
            return
        }
        cancelListenerLocked()
        startLocked()
    }

    private func cancelListenerLocked() {
        listenerID = UUID()
        listener?.cancel()
        listener = nil
        listenerStartedAt = -.infinity
        actualPort = 0
    }

    private func stopLocked() {
        cancelListenerLocked()
        for state in connections.values {
            state.connection.cancel()
        }
        connections.removeAll()
        activeConnectionID = nil
        failAllAcksLocked(BridgeError.notConnected)
        resolveAllWaitersLocked(false)
    }

    private func acceptConnectionLocked(_ conn: NWConnection) {
        // Defense in depth: only accept IPv4/IPv6 loopback peers.
        if case let .hostPort(host, _) = conn.endpoint {
            switch host {
            case .ipv4(let addr) where addr == .loopback: break
            case .ipv6(let addr) where addr == .loopback: break
            default:
                conn.cancel()
                return
            }
        }

        let key = UUID()
        connections[key] = ConnectionState(connection: conn)

        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.readLoopLocked(key)
            case .failed, .cancelled:
                self.removeConnectionLocked(key)
            default:
                break
            }
        }
        conn.start(queue: queue)
    }

    private func readLoopLocked(_ key: UUID) {
        guard let conn = connections[key]?.connection else { return }
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self, var state = self.connections[key] else { return }
            if let data, !data.isEmpty {
                state.buffer.append(data)
                state.lastSeen = ProcessInfo.processInfo.systemUptime
                self.connections[key] = state
                self.drainLinesLocked(key)
            }
            if isComplete || error != nil {
                self.connections[key]?.connection.cancel()
                self.removeConnectionLocked(key)
                return
            }
            if self.connections[key] != nil {
                self.readLoopLocked(key)
            }
        }
    }

    private func drainLinesLocked(_ key: UUID) {
        guard var state = connections[key] else { return }
        while let newlineIndex = state.buffer.firstIndex(of: 0x0A) {
            let lineData = state.buffer.subdata(in: state.buffer.startIndex..<newlineIndex)
            state.buffer.removeSubrange(state.buffer.startIndex...newlineIndex)
            connections[key] = state
            guard !lineData.isEmpty, lineData.count <= Self.maxLineBytes else { continue }
            if let msg = try? JSONDecoder().decode(InboundMessage.self, from: lineData) {
                handleMessageLocked(msg, key: key)
            }
            guard let updated = connections[key] else { return }
            state = updated
        }
        if state.buffer.count > Self.maxLineBytes {
            state.buffer.removeAll(keepingCapacity: false)
            connections[key] = state
        }
    }

    private func handleMessageLocked(_ msg: InboundMessage, key: UUID) {
        guard var state = connections[key] else { return }
        switch msg.type {
        case "hello":
            state.instanceID = msg.id
            state.fullAccess = msg.fullAccess ?? true
            state.lastSeen = ProcessInfo.processInfo.systemUptime
            connections[key] = state
            if state.fullAccess {
                activeConnectionID = key
                everConnected = true
                resolveAllWaitersLocked(true)
            }
            sendWelcomeLocked(on: state.connection)

        case "ping":
            state.lastSeen = ProcessInfo.processInfo.systemUptime
            connections[key] = state
            if state.fullAccess && activeConnectionID == nil {
                activeConnectionID = key
                resolveAllWaitersLocked(true)
            }

        case "ack":
            if let jobID = msg.id, let continuation = pendingAcks.removeValue(forKey: jobID) {
                if msg.ok == true {
                    continuation.resume(returning: ())
                } else {
                    continuation.resume(throwing: BridgeError.rejected(msg.error ?? "failed"))
                }
            }

        case "bye":
            state.connection.cancel()
            removeConnectionLocked(key)

        default:
            break
        }
    }

    private func broadcastWelcomeLocked() {
        for state in connections.values {
            sendWelcomeLocked(on: state.connection)
        }
    }

    private func sendWelcomeLocked(on conn: NWConnection) {
        sendLineLocked(["type": "welcome", "sessionActive": sessionActive, "testMode": testMode], on: conn)
    }

    private func requestNextKeyboardLocked() {
        guard let (_, state) = activeConnectionLocked() else { return }
        sendLineLocked(["type": "nextKeyboard", "id": UUID().uuidString], on: state.connection)
    }

    private func sendLineLocked(_ payload: [String: Any], on conn: NWConnection) {
        guard var data = try? JSONSerialization.data(withJSONObject: payload) else { return }
        data.append(0x0A)
        conn.send(content: data, completion: .contentProcessed { _ in })
    }

    private func removeConnectionLocked(_ key: UUID) {
        connections.removeValue(forKey: key)
        if activeConnectionID == key {
            activeConnectionID = connections.first(where: { $0.value.fullAccess })?.key
            if activeConnectionID == nil {
                failAllAcksLocked(BridgeError.notConnected)
            }
        }
    }

    private func failAckLocked(_ jobID: String, error: Error) {
        guard let continuation = pendingAcks.removeValue(forKey: jobID) else { return }
        continuation.resume(throwing: error)
    }

    private func failAllAcksLocked(_ error: Error) {
        let all = pendingAcks
        pendingAcks.removeAll()
        for continuation in all.values {
            continuation.resume(throwing: error)
        }
    }

    private func resolveAllWaitersLocked(_ connected: Bool) {
        let all = readyWaiters
        readyWaiters.removeAll()
        for continuation in all.values {
            continuation.resume(returning: connected)
        }
    }
}
