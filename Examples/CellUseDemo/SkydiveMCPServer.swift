#if canImport(AVFoundation)
import AVFoundation
#endif
import CellUse
import CellUseRuntime
import CoreGraphics
import Darwin
import DeviceHubClient
import DeviceHubCore
import DeviceHubMedia
import Foundation
import ImageIO
import Network
import Observation
import PhoneProbeCore
import Security
#if canImport(UIKit)
import UIKit
#endif
import UniformTypeIdentifiers

#if canImport(AVFoundation)
/// Silent `.playback` + `.mixWithOthers` audio loop that keeps Skydive alive in
/// the background during WDA-free direct control mode without starting OpenAI
/// WebRTC, without showing the orange mic indicator, and without interrupting
/// other apps' audio, games, or the camera.
@MainActor
private final class DirectAudioKeepAlive {
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private(set) var running = false

    func start() {
        guard !running else { return }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            guard let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1),
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000) else {
                return
            }
            buffer.frameLength = 16_000
            if let ch = buffer.floatChannelData?[0] {
                for i in 0..<Int(buffer.frameLength) { ch[i] = 0 }
            }
            let engine = AVAudioEngine()
            let player = AVAudioPlayerNode()
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: format)
            engine.mainMixerNode.outputVolume = 0
            try engine.start()
            player.scheduleBuffer(buffer, at: nil, options: .loops)
            player.play()
            self.engine = engine
            self.player = player
            self.running = true
        } catch {
            stop(deactivateSession: false)
        }
    }

    func stop(deactivateSession: Bool = true) {
        player?.stop()
        engine?.stop()
        player = nil
        engine = nil
        if running {
            running = false
            if deactivateSession {
                try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
            }
        }
    }
}
#endif

/// Queue-isolated TCP/HTTP transport for the embedded Streamable HTTP MCP server.
/// Keeps all `NWListener` / `NWConnection` state on a dedicated serial queue so
/// Swift 6 strict concurrency has zero shared mutable state races.
private final class MCPHTTPTransport: @unchecked Sendable {
    private struct ConnState {
        let connection: NWConnection
        var buffer = Data()
        var handled = false
    }

    private let queue = DispatchQueue(label: "skydive.mcp.http.transport")
    private let handler: @Sendable (MCPHTTPRequest, Bool) async -> MCPHTTPResponse
    private let onState: @Sendable (Bool, String) -> Void

    private var listener: NWListener?
    private var listenerID = UUID()
    private var isListening = false
    private var desiredConfig: (port: UInt16, allowLAN: Bool)?
    private var retryWork: DispatchWorkItem?
    private var connections: [UUID: ConnState] = [:]

    init(
        handler: @escaping @Sendable (MCPHTTPRequest, Bool) async -> MCPHTTPResponse,
        onState: @escaping @Sendable (Bool, String) -> Void
    ) {
        self.handler = handler
        self.onState = onState
    }

    func start(port: UInt16, allowLAN: Bool) {
        queue.async { [weak self] in
            self?.desiredConfig = (port, allowLAN)
            self?.startLocked(port: port, allowLAN: allowLAN)
        }
    }

    /// Re-binds the TCP listener if iOS reclaimed the socket while suspended in background.
    func ensureStarted(port: UInt16, allowLAN: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            let sameConfig = self.desiredConfig?.port == port && self.desiredConfig?.allowLAN == allowLAN
            if self.listener != nil && self.isListening && sameConfig {
                return
            }
            self.desiredConfig = (port, allowLAN)
            self.startLocked(port: port, allowLAN: allowLAN)
        }
    }

    func stop() {
        queue.async { [weak self] in
            self?.desiredConfig = nil
            self?.stopLocked()
        }
    }

    private func startLocked(port: UInt16, allowLAN: Bool) {
        stopLocked()
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            onState(false, "Invalid MCP port \(port).")
            return
        }
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        if !allowLAN {
            params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: nwPort)
        }
        do {
            // Bind pure TCP directly (never attach an NWListener.Service Bonjour record
            // here: iOS rejects undeclared Bonjour types with PolicyDenied and kills the
            // entire TCP listener when Allow LAN is toggled on).
            let newListener = allowLAN
                ? try NWListener(using: params, on: nwPort)
                : try NWListener(using: params)
            let lid = UUID()
            self.listener = newListener
            self.listenerID = lid

            newListener.stateUpdateHandler = { [weak self] state in
                guard let self, self.listenerID == lid else { return }
                switch state {
                case .ready:
                    self.isListening = true
                    self.retryWork?.cancel()
                    self.retryWork = nil
                    self.onState(true, "")
                case let .waiting(error):
                    self.isListening = false
                    self.onState(false, "Waiting: \(error.localizedDescription)")
                case let .failed(error):
                    self.isListening = false
                    self.listener?.cancel()
                    self.listener = nil
                    self.onState(false, error.localizedDescription)
                    // iOS reclaims listening sockets when suspending the app in background;
                    // schedule an automatic re-bind so waking the app restores port 47892.
                    self.scheduleRetryLocked()
                case .cancelled:
                    self.isListening = false
                    self.listener = nil
                    self.onState(false, "")
                default:
                    break
                }
            }
            newListener.newConnectionHandler = { [weak self] conn in
                guard let self, self.listenerID == lid else {
                    conn.cancel()
                    return
                }
                self.acceptLocked(conn)
            }
            newListener.start(queue: queue)
        } catch {
            self.isListening = false
            onState(false, error.localizedDescription)
            scheduleRetryLocked()
        }
    }

    private func scheduleRetryLocked() {
        guard desiredConfig != nil else { return }
        retryWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, let current = self.desiredConfig else { return }
            guard self.listener == nil || !self.isListening else { return }
            self.startLocked(port: current.port, allowLAN: current.allowLAN)
        }
        retryWork = work
        queue.asyncAfter(deadline: .now() + .seconds(1), execute: work)
    }

    private func stopLocked() {
        retryWork?.cancel()
        retryWork = nil
        isListening = false
        listenerID = UUID()
        listener?.cancel()
        listener = nil
        for state in connections.values {
            state.connection.cancel()
        }
        connections.removeAll()
        onState(false, "")
    }

    private func acceptLocked(_ conn: NWConnection) {
        let key = UUID()
        connections[key] = ConnState(connection: conn)
        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.readLoopLocked(key)
            case .failed, .cancelled:
                self.connections.removeValue(forKey: key)
            default:
                break
            }
        }
        conn.start(queue: queue)
    }

    private func isLoopbackConnectionLocked(_ conn: NWConnection) -> Bool {
        if desiredConfig?.allowLAN == false { return true }
        // Both addresses must come from the accepted socket's effective path.
        guard let path = conn.currentPath,
              let remote = path.remoteEndpoint, let local = path.localEndpoint else { return false }
        return Self.isLoopback(remote) && Self.isLoopback(local)
    }

    private static func isLoopback(_ endpoint: NWEndpoint) -> Bool {
        guard case let .hostPort(host, _) = endpoint else { return false }
        switch host {
        case let .ipv4(address):
            return address.rawValue.first == 127
        case let .ipv6(address):
            if address.isLoopback { return true }
            let bytes = address.rawValue
            return bytes.prefix(10).allSatisfy { $0 == 0 } && bytes[10] == 255 &&
                bytes[11] == 255 && bytes[12] == 127
        case .name:
            return false
        @unknown default:
            return false
        }
    }

    private func readLoopLocked(_ key: UUID) {
        guard let conn = connections[key]?.connection else { return }
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self, var state = self.connections[key], !state.handled else { return }
            if let data, !data.isEmpty {
                state.buffer.append(data)
                self.connections[key] = state
            }
            switch MCPHTTPParser.parse(state.buffer) {
            case .incomplete:
                if isComplete || error != nil {
                    self.sendAndCloseLocked(key, response: MCPHTTPResponse.json(["error": "bad_request"], status: 400, reason: "Bad Request"))
                } else {
                    self.readLoopLocked(key)
                }
            case let .error(status, reason):
                state.handled = true
                self.connections[key] = state
                self.sendAndCloseLocked(key, response: MCPHTTPResponse.json(["error": reason], status: status, reason: reason))
            case let .request(request):
                state.handled = true
                self.connections[key] = state
                let requestHandler = self.handler
                let isLoopbackPeer = self.isLoopbackConnectionLocked(state.connection)
                Task { [weak self] in
                    let response = await requestHandler(request, isLoopbackPeer)
                    guard let transport = self else { return }
                    transport.queue.async {
                        transport.sendAndCloseLocked(key, response: response)
                    }
                }
            }
        }
    }

    private func sendAndCloseLocked(_ key: UUID, response: MCPHTTPResponse) {
        guard let state = connections.removeValue(forKey: key) else { return }
        let bytes = response.serialize()
        state.connection.send(content: bytes, completion: .contentProcessed { _ in
            state.connection.cancel()
        })
    }
}

/// Keychain storage for the per-device 256-bit MCP Bearer token.
private enum MCPTokenStore {
    private static let service = "com.skydive.mcp.token"
    private static let account = "bearer"

    static func loadOrCreate() -> String {
        if let existing = read(), !existing.isEmpty {
            return existing
        }
        let fresh = generate()
        save(fresh)
        return fresh
    }

    static func rotate() -> String {
        let fresh = generate()
        save(fresh)
        return fresh
    }

    private static func read() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let token = String(data: data, encoding: .utf8) else {
            return nil
        }
        return token
    }

    static func save(_ token: String) {
        let deleteQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(deleteQuery as CFDictionary)
        let addQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: Data(token.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        SecItemAdd(addQuery as CFDictionary, nil)
    }

    private static func generate() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

/// Embedded Streamable HTTP MCP Server exposing Skydive prompt execution,
/// session management, reply inbox, and screenshots to external MCP clients.
@MainActor @Observable
final class SkydiveMCPServer {
    private static let enabledKey = "skydive.mcp.enabled"
    private static let allowLANKey = "skydive.mcp.allowLAN"
    private static let portKey = "skydive.mcp.port"

    var enabled: Bool {
        didSet {
            UserDefaults.standard.set(enabled, forKey: Self.enabledKey)
            applySettings()
        }
    }

    var allowLAN: Bool {
        didSet {
            UserDefaults.standard.set(allowLAN, forKey: Self.allowLANKey)
            if enabled { applySettings() }
        }
    }

    var effectiveAuthRequired: Bool { allowLAN }

    var port: UInt16 {
        didSet {
            UserDefaults.standard.set(Int(port), forKey: Self.portKey)
            if enabled { applySettings() }
        }
    }

    private(set) var running = false
    private(set) var lastError = ""
    private(set) var requestCount = 0
    private(set) var token: String
    private(set) var activePromptSummary = ""
    private(set) var detectedLANIP: String?
    private(set) var directControlActive = false
    private(set) var directInputs = 0
    private(set) var localSetupInProgress = false
    private(set) var localSetupCancelled = false

    func beginLocalSetup() -> Bool {
        guard let model, let live, !localSetupInProgress, !startingSession,
              !promptInFlight, !directControlActive, !directActionInFlight, !live.active,
              !model.pairing, !model.connecting, !model.closing, !model.testing,
              model.agentRun == nil, !model.continuedWork.pending, !model.continuedWork.running else { return false }
        localSetupCancelled = false
        localSetupInProgress = true
        return true
    }

    func finishLocalSetup() {
        localSetupInProgress = false
    }

    func usePreparedDirectControl() -> Bool {
        guard localSetupInProgress, enabled, running, model?.readyToStream == true,
              live?.active == false else { return false }
        activateDirectControl()
        return true
    }

    @ObservationIgnored private let sessionID = UUID().uuidString.lowercased()
    @ObservationIgnored private var transport: MCPHTTPTransport?
    @ObservationIgnored private weak var model: ProbeModel?
    @ObservationIgnored private weak var account: GlideAccount?
    @ObservationIgnored private weak var live: GlideLive?
    @ObservationIgnored private var promptInFlight = false
    @ObservationIgnored private var startingSession = false
    @ObservationIgnored private var directActionInFlight = false
    @ObservationIgnored private var directIdleTask: Task<Void, Never>?
    @ObservationIgnored private var directLastActivityAt: Double = 0
    @ObservationIgnored private let directLauncher = PairedLauncher()
    #if canImport(AVFoundation)
    @ObservationIgnored private let directAudioKeepAlive = DirectAudioKeepAlive()
    #endif
    @ObservationIgnored private var foregroundObservers: [NSObjectProtocol] = []

    init() {
        // Default to enabled on 127.0.0.1 loopback only (USB usbmuxd reachable,
        // zero Wi-Fi/LAN exposure unless the user explicitly enables allowLAN).
        if UserDefaults.standard.object(forKey: Self.enabledKey) == nil {
            self.enabled = true
        } else {
            self.enabled = UserDefaults.standard.bool(forKey: Self.enabledKey)
        }
        self.allowLAN = UserDefaults.standard.bool(forKey: Self.allowLANKey)
        let savedPort = UserDefaults.standard.integer(forKey: Self.portKey)
        self.port = (1024...65535).contains(savedPort) ? UInt16(savedPort) : MCPProtocol.defaultPort
        self.token = MCPTokenStore.loadOrCreate()
        self.detectedLANIP = Self.localIPv4Address()
    }

    func attach(model: ProbeModel, account: GlideAccount, live: GlideLive) {
        self.model = model
        self.account = account
        self.live = live
        installForegroundObserversIfNeeded()
        applySettings()
    }

    func refreshNetworkInfo() {
        detectedLANIP = Self.localIPv4Address()
    }

    func ensureListening() {
        refreshNetworkInfo()
        guard enabled else { return }
        if transport == nil {
            applySettings()
        } else {
            transport?.ensureStarted(port: port, allowLAN: allowLAN)
        }
    }

    private func installForegroundObserversIfNeeded() {
        #if canImport(UIKit)
        guard foregroundObservers.isEmpty else { return }
        let names: [Notification.Name] = [
            UIApplication.willEnterForegroundNotification,
            UIApplication.didBecomeActiveNotification,
        ]
        foregroundObservers = names.map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.ensureListening()
                }
            }
        }
        #endif
    }

    func rotateToken() {
        token = MCPTokenStore.rotate()
    }

    @discardableResult
    func setPassword(_ newPassword: String) -> Bool {
        let trimmed = newPassword.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        MCPTokenStore.save(trimmed)
        token = trimmed
        return true
    }

    func applySettings() {
        refreshNetworkInfo()
        guard enabled else {
            transport?.stop()
            transport = nil
            running = false
            lastError = ""
            return
        }
        if transport == nil {
            transport = MCPHTTPTransport(
                handler: { [weak self] request, isLoopbackPeer in
                    guard let self else {
                        return MCPHTTPResponse.json(["error": "server_unavailable"], status: 503, reason: "Service Unavailable")
                    }
                    return await self.handleHTTP(request, isLoopback: isLoopbackPeer)
                },
                onState: { [weak self] isRunning, err in
                    Task { @MainActor [weak self] in
                        self?.running = isRunning
                        self?.lastError = err
                    }
                }
            )
        }
        transport?.start(port: port, allowLAN: allowLAN)
    }

    var endpointURL: String {
        if allowLAN {
            if let ip = detectedLANIP ?? Self.localIPv4Address() {
                return "http://\(ip):\(port)/mcp"
            }
            return "http://<no-wifi-ip>:\(port)/mcp"
        }
        return "http://127.0.0.1:\(port)/mcp"
    }

    var maskedToken: String {
        guard token.count > 10 else { return "••••••••" }
        return "\(token.prefix(6))••••••••\(token.suffix(4))"
    }

    func clientConfigJSON() -> String {
        var entry: [String: Any] = ["url": endpointURL]
        if effectiveAuthRequired {
            entry["headers"] = ["Authorization": "Bearer \(token)"]
        }
        let config: [String: Any] = [
            "mcpServers": [
                "skydive": entry,
            ],
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return text
    }

    static func localIPv4Address() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        var fallback: String?
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let current = ptr {
            defer { ptr = current.pointee.ifa_next }
            guard let addr = current.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            let flags = Int32(current.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0 else { continue }
            let name = String(cString: current.pointee.ifa_name)
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let rc = getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
            guard rc == 0 else { continue }
            let end = host.firstIndex(of: 0) ?? host.endIndex
            let ip = String(decoding: host[..<end].map { UInt8(bitPattern: $0) }, as: UTF8.self)
            if ip.hasPrefix("169.254.") || ip.hasPrefix("10.7.") || ip.hasPrefix("127.") { continue }
            if name.hasPrefix("pdp_ip") { continue }
            if name == "en0" { return ip }
            if fallback == nil { fallback = ip }
        }
        return fallback
    }

    // MARK: - HTTP -> MCP Routing

    private func handleHTTP(_ request: MCPHTTPRequest, isLoopback: Bool) async -> MCPHTTPResponse {
        requestCount += 1
        let expected = token
        let requireAuth = !isLoopback
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.30.0"
        return await MCPRouter.handleHTTP(
            request,
            expectedToken: expected,
            requireAuth: requireAuth,
            sessionID: sessionID,
            serverVersion: version,
            callTool: { [weak self] name, args in
                guard let self else {
                    return .text("Skydive MCP server is shutting down.", isError: true)
                }
                return await self.dispatchTool(name: name, args: args)
            }
        )
    }

    private func dispatchTool(name: String, args: MCPArguments) async -> MCPToolResult {
        if localSetupInProgress {
            switch name {
            case "skydive_status", "skydive_get_replies", "skydive_stop_session", "skydive_direct_disconnect":
                break
            case "skydive_set_switch" where args.bool("enabled") == false:
                break
            default:
                return .text("Finish or cancel Start without Wi-Fi on the iPhone first.", isError: true)
            }
        }
        switch name {
        case "skydive_set_switch":
            return await handleSetSwitch(args: args)
        case "skydive_set_settings":
            return handleSetSettings(args: args)
        case "skydive_status":
            return buildStatusResult()
        case "skydive_start_session":
            return await handleStartSession(args: args)
        case "skydive_stop_session":
            return await handleStopSession()
        case "skydive_pause":
            return handlePause()
        case "skydive_resume":
            return handleResume(args: args)
        case "skydive_get_replies":
            return handleGetReplies(args: args)
        case "skydive_screenshot":
            return await handleScreenshot(args: args)
        case "skydive_system_screenshot":
            return await handleSystemScreenshot()
        case "skydive_send_prompt":
            return await handleSendPrompt(args: args)
        case "skydive_direct_connect":
            return await handleDirectConnect(args: args)
        case "skydive_direct_disconnect":
            return await handleDirectDisconnect()
        case "skydive_tap":
            return await handleTap(args: args)
        case "skydive_swipe":
            return await handleSwipe(args: args)
        case "skydive_type":
            return await handleType(args: args)
        case "skydive_press_key":
            return await handlePressKey(args: args)
        case "skydive_press_button":
            return await handlePressButton(args: args)
        case "skydive_launch_app":
            return await handleLaunchApp(args: args)
        default:
            return .text("Unknown tool: \(name)", isError: true)
        }
    }

    private func handleSetSwitch(args: MCPArguments) async -> MCPToolResult {
        guard let targetEnabled = args.bool("enabled") else {
            return .text("Missing required boolean 'enabled' argument.", isError: true)
        }
        if targetEnabled {
            return await handleStartSession(args: args)
        }
        guard let live else { return .text("Skydive not ready.", isError: true) }
        if live.active {
            live.stop("Stopped via MCP switch.", .stopped)
        }
        await stopDirectControl(releasePhone: true)
        return buildStatusResult()
    }

    private func handleSetSettings(args: MCPArguments) -> MCPToolResult {
        guard let live else { return .text("Skydive not ready.", isError: true) }
        live.noteUserActivity(source: "mcp")
        if let mute = args.bool("mic_muted") {
            live.setMicMuted(mute)
        }
        if let idle = args.double("idle_sleep_seconds") {
            live.idleSleepSeconds = idle
        }
        return buildStatusResult()
    }

    // MARK: - Tool Implementations

    private func buildStatusResult() -> MCPToolResult {
        guard let model, let account, let live else {
            return .text("Skydive controllers not attached yet.", isError: true)
        }
        let keyboard = SkydiveKeyboardBridge.shared.diagnostics()
        let appleKeyboards = CellUseRuntime.appleKeyboardsInfo()
        let memory = SkydiveMemoryStore.shared
        let remoteMCP = SkydiveMCPClientStore.shared
        let accountKey = account.contextScopeKey
        memory.syncAccount(accountKey)
        let conversations = account.signedIn ? memory.visibleConversations(forAccount: accountKey) : []
        let conversation = conversations.first { $0.id == memory.activeConversationID }
        var payload: [String: Any] = [
            "signedIn": account.signedIn,
            "remoteMCPEnabled": remoteMCP.enabled,
            "remoteMCPToolCount": remoteMCP.isReadyForLiveCalls ? remoteMCP.availableTools.count : 0,
            "memoryContinuityEnabled": memory.continuityEnabled,
            "memoryTurnsCount": memory.visibleTurns(forAccount: accountKey).count,
            "activeConversationId": conversation.map { $0.id.uuidString as Any } ?? NSNull(),
            "activeConversationTitle": conversation.map { SkydiveMemoryFormatter.displayTitle(for: $0) } ?? "",
            "conversationCount": conversations.count,
            "hasLongTermMemory": !memory.customInstructions.isEmpty,
            "lastUsageError": account.lastUsageError,
            "lastConnectionError": account.lastConnectionError,
            "lastFailureDetail": live.lastFailureDetail,
            "phoneReady": model.phoneReady,
            "localSetupInProgress": localSetupInProgress,
            "localControlStage": model.localControlStage,
            "inputReady": model.inputReady,
            "backgrounded": model.backgrounded,
            "directControlActive": directControlActive,
            "directInputs": directInputs,
            "sessionActive": live.active,
            "sessionConnected": live.connected,
            "sessionReady": live.sessionReady,
            "streaming": live.streaming,
            "paused": live.paused,
            "micMuted": live.micMuted,
            "inputs": live.inputs,
            "failedInputs": live.failedInputs,
            "keyboardBridgeConnected": keyboard.isConnected,
            "keyboardDiagnostics": [
                "connected": keyboard.isConnected,
                "hasEverConnected": keyboard.hasEverConnected,
                "boundPort": keyboard.boundPort,
                "lastSwitchOutcome": keyboard.lastSwitchOutcome,
                "appleKeyboardsCount": appleKeyboards.count,
                "appleKeyboardsStatus": appleKeyboards.status,
                "appleKeyboardsMatched": appleKeyboards.status == "found",
            ] as [String: Any],
            "mcpEndpoint": endpointURL,
            "mcpAllowLAN": allowLAN,
            "mcpAuthRequired": allowLAN,
            "mcpUSBAuthRequired": false,
            "message": live.message,
            "latestNote": live.note?.text ?? "",
            "latestNoteKind": live.note?.kind.rawValue ?? "",
            "promptInFlight": promptInFlight,
            "idleSleepSeconds": live.idleSleepSeconds,
            "idleRemainingSeconds": live.idleRemainingSeconds.map { Int($0.rounded()) } ?? -1,
            "lastActivitySource": live.lastActivitySource,
        ]
        if let frame = model.latestFrame, let geometry = frame.glideGeometry {
            let displayed = geometry.displayedPixels
            payload["screenOrientation"] = displayed.width > displayed.height ? "landscape" : "portrait"
            payload["screenNativePixels"] = ["width": displayed.width, "height": displayed.height]
            if let shot = ScreenFrameSizing.screenshot(pixelWidth: displayed.width, pixelHeight: displayed.height, explicitMaxWidth: nil) {
                payload["screenDefaultScreenshotPixels"] = ["width": shot.width, "height": shot.height]
            }
        }
        if let status = account.lastHTTPStatus { payload["lastHTTPStatus"] = status }
        return jsonToolResult(payload)
    }

    private func handleStartSession(args: MCPArguments) async -> MCPToolResult {
        guard !promptInFlight else {
            return .text("An MCP prompt is already running. Wait for it to finish before starting a session.", isError: true)
        }
        let muteMic = args.bool("mute_mic") ?? true
        let initialPrompt = args.string("initial_prompt")?.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            _ = try await ensureLiveSession(
                muteMic: muteMic, initialPrompt: initialPrompt?.isEmpty == true ? nil : initialPrompt,
                newConversation: args.bool("new_conversation") ?? false
            )
            live?.noteUserActivity(source: "mcp")
            return buildStatusResult()
        } catch {
            return .text("Failed to start Skydive session: \(error.localizedDescription)", isError: true)
        }
    }

    private func handleStopSession() async -> MCPToolResult {
        guard let live else { return .text("Skydive not ready.", isError: true) }
        if live.active {
            live.stop("Stopped via MCP.", .stopped)
        }
        await stopDirectControl(releasePhone: true)
        return .text("Skydive session and direct control stopped.")
    }

    private func handlePause() -> MCPToolResult {
        guard let live else { return .text("Skydive not ready.", isError: true) }
        guard live.streaming else { return .text("Skydive is not currently streaming.") }
        live.noteUserActivity(source: "mcp")
        live.pause()
        return .text("Skydive session paused.")
    }

    private func handleResume(args: MCPArguments) -> MCPToolResult {
        guard let model, let live else { return .text("Skydive not ready.", isError: true) }
        guard live.connected else { return .text("No active Skydive session to resume.", isError: true) }
        live.noteUserActivity(source: "mcp")
        if let mute = args.bool("mute_mic") {
            live.setMicMuted(mute)
        }
        if live.paused {
            live.resume(model, allowBackground: true)
        }
        return buildStatusResult()
    }

    private func handleGetReplies(args: MCPArguments) -> MCPToolResult {
        let limit = max(1, min(args.int("limit") ?? 10, 30))
        let formatter = ISO8601DateFormatter()
        let items: [[String: Any]] = ReplyInbox.shared.items.prefix(limit).map { item in
            [
                "id": item.id.uuidString,
                "date": formatter.string(from: item.date),
                "kind": item.note.kind.rawValue,
                "text": item.note.text,
            ]
        }
        return jsonToolResult(["count": items.count, "replies": items])
    }

    private func handleScreenshot(args: MCPArguments) async -> MCPToolResult {
        guard let model else { return .text("Skydive not ready.", isError: true) }
        let explicitMaxWidth = args.int("max_width").map { max(360, min($0, 1920)) }
        let quality = max(0.3, min(args.double("quality") ?? 0.75, 0.95))
        let autoConnect = args.bool("auto_connect") ?? false
        if model.latestFrame == nil && autoConnect {
            do {
                _ = try await ensureDirectControl(autoConnect: true)
            } catch {
                return .text("Failed to connect direct control for screenshot: \(error.localizedDescription)", isError: true)
            }
        } else if directControlActive {
            noteDirectActivity()
        }
        guard let frame = model.latestFrame else {
            return .text("No live screen frame available. Call skydive_direct_connect (WDA-free, no OpenAI) or skydive_start_session first, or pass auto_connect=true.", isError: true)
        }
        guard let encoded = encodeJPEG(frame.image, maxWidth: explicitMaxWidth, quality: quality) else {
            return .text("Failed to encode screenshot JPEG.", isError: true)
        }
        let ageMs = Int(max(0, -frame.metadata.receivedAt.timeIntervalSinceNow) * 1000)
        let orientationLabel = frame.image.width > frame.image.height ? "landscape" : "portrait"
        return MCPToolResult(content: [
            .text("Screenshot \(encoded.width)x\(encoded.height) JPEG (native \(frame.image.width)x\(frame.image.height), \(orientationLabel), frame age \(ageMs) ms)."),
            .image(base64: encoded.base64, mimeType: "image/jpeg"),
        ])
    }

    private func handleSystemScreenshot() async -> MCPToolResult {
        guard let model, let live else { return .text("Skydive not ready.", isError: true) }
        if live.active && live.paused {
            return .text("Skydive session is paused. Call skydive_resume before taking a system screenshot.", isError: true)
        }
        let liveReady = live.active && live.streaming && live.sessionReady
        guard (liveReady || directControlActive), model.inputReady, let device = model.session else {
            return .text("No active input-ready Skydive session or direct control connection. Call skydive_direct_connect or skydive_start_session first.", isError: true)
        }
        if live.active {
            live.noteUserActivity(source: "mcp")
        } else {
            noteDirectActivity()
        }
        do {
            try await device.command(.buttonTap(.screenshot))
            if !live.active { directInputs += 1 }
            return .text("iOS system screenshot command queued via IndigoHID (Side + Volume Up). iOS saves the screenshot to Photos asynchronously; check Photos or call skydive_screenshot to verify.")
        } catch {
            return .text("Could not deliver the iOS system screenshot command.", isError: true)
        }
    }

    // MARK: - WDA-Free Direct Control (No OpenAI Session Required)

    private func noteDirectActivity() {
        directLastActivityAt = ProcessInfo.processInfo.systemUptime
        guard directControlActive else { return }
        startDirectIdleWatchdogIfNeeded()
    }

    private func startDirectIdleWatchdogIfNeeded() {
        guard directIdleTask == nil else { return }
        directIdleTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard let self, self.directControlActive else { return }
                if self.live?.active == true { continue }
                let timeout = self.live?.idleSleepSeconds ?? GlideLive.loadIdleSleepSeconds()
                if timeout > 0 {
                    let idle = ProcessInfo.processInfo.systemUptime - self.directLastActivityAt
                    if idle >= timeout && !self.directActionInFlight {
                        await self.stopDirectControl(releasePhone: true)
                        return
                    }
                }
            }
        }
    }

    private func stopDirectControl(releasePhone: Bool) async {
        if releasePhone && localSetupInProgress {
            // Keep the reservation until the cancelled sheet has released its session.
            localSetupCancelled = true
            return
        }
        directIdleTask?.cancel()
        directIdleTask = nil
        directLauncher.cancelLaunch()
        #if canImport(AVFoundation)
        directAudioKeepAlive.stop(deactivateSession: releasePhone && live?.active != true)
        #endif
        directControlActive = false
        if releasePhone && live?.active != true {
            SkydiveKeyboardBridge.shared.setSessionActive(false)
            if let model, !model.closing, model.hasSession || model.connecting || model.discoveryActive {
                await model.stop()
            }
        }
    }

    private func ensureDirectControl(autoConnect: Bool) async throws -> (model: ProbeModel, device: DeviceSession, geometry: GlideScreenGeometry) {
        guard let model, let live else {
            throw GlideError("Skydive controllers not attached yet.")
        }
        if live.active {
            if live.paused {
                throw GlideError("Skydive session is paused. Call skydive_resume first.")
            }
            guard live.streaming, live.sessionReady, model.inputReady,
                  let device = model.session, let geometry = model.latestFrame?.glideGeometry else {
                throw GlideError("Active Skydive session is not input-ready yet. Check skydive_status.")
            }
            live.noteUserActivity(source: "mcp")
            return (model, device, geometry)
        }

        let hasFreshSession = model.session != nil && !model.closing && model.inputReady &&
            model.latestFrame.map { frame in
                frame.glideGeometry != nil && (0...2.0).contains(-frame.metadata.receivedAt.timeIntervalSinceNow)
            } == true

        if !hasFreshSession {
            guard autoConnect else {
                throw GlideError("Direct control is not connected. Call skydive_direct_connect first (or pass auto_connect=true).")
            }
            guard !startingSession else {
                throw GlideError("Skydive is already connecting phone control. Wait a moment and retry.")
            }
            if model.backgrounded && model.session == nil {
                throw GlideError("Open Skydive on the iPhone (or wake it over USB) before connecting direct phone control.")
            }
            startingSession = true
            defer { startingSession = false }
            let initialDeviceSessionID = model.deviceSessionID
            do {
                do { try await model.restorePhone() }
                catch {
                    try Task.checkCancellation()
                    throw GlideError(await model.connectionFailureMessage(error))
                }
                let inputDeadline = ContinuousClock.now.advanced(by: .seconds(4))
                while (!model.inputReady || model.latestFrame?.glideGeometry == nil) && ContinuousClock.now < inputDeadline {
                    try await Task.sleep(for: .milliseconds(100))
                }
                try Task.checkCancellation()
                guard model.inputReady, model.session != nil, model.latestFrame?.glideGeometry != nil else {
                    throw GlideError("iPhone screen or touch control is not ready. Make sure the iPhone is unlocked and LocalDevVPN is connected.")
                }
            } catch {
                let acquired = model.deviceSessionID != nil && model.deviceSessionID != initialDeviceSessionID
                if acquired && !live.active && !model.closing {
                    await model.stop()
                }
                throw error
            }
        }

        guard let device = model.session, let geometry = model.latestFrame?.glideGeometry else {
            throw GlideError("iPhone control session is unavailable.")
        }
        activateDirectControl()
        return (model, device, geometry)
    }

    private func activateDirectControl() {
        directControlActive = true
        #if canImport(AVFoundation)
        directAudioKeepAlive.start()
        #endif
        SkydiveKeyboardBridge.shared.rebindIfNeeded()
        SkydiveKeyboardBridge.shared.setSessionActive(true)
        noteDirectActivity()
    }

    private func deliverDirectEvent(
        _ event: PhoneInputEvent,
        geometry: GlideScreenGeometry,
        to device: DeviceSession
    ) async throws {
        switch event {
        case .tap, .touch:
            try await device.command(geometry.command(for: event))
        default:
            try await CellUseRuntime.deliver(
                event,
                width: geometry.nativePixels.width,
                height: geometry.nativePixels.height,
                to: device,
                maxTotalDuration: .seconds(18)
            )
        }
    }

    private func screenMetadata(for frame: RemoteDisplayFrame?) -> [String: Any] {
        guard let frame, let geometry = frame.glideGeometry else { return [:] }
        let displayed = geometry.displayedPixels
        let shot = ScreenFrameSizing.screenshot(pixelWidth: displayed.width, pixelHeight: displayed.height, explicitMaxWidth: nil)
        var info: [String: Any] = [
            "orientation": displayed.width > displayed.height ? "landscape" : "portrait",
            "native_pixels": ["width": displayed.width, "height": displayed.height],
        ]
        if let shot {
            info["screenshot_pixels"] = ["width": shot.width, "height": shot.height]
        }
        return info
    }

    private func directActionResult(
        _ payload: [String: Any],
        model: ProbeModel,
        includeScreenshot: Bool
    ) -> MCPToolResult {
        var merged = payload
        merged["ok"] = true
        merged["direct_control_active"] = directControlActive
        merged["direct_inputs"] = directInputs
        for (k, v) in screenMetadata(for: model.latestFrame) {
            merged[k] = v
        }
        var content: [MCPContent] = [.text(encodeJSONString(merged))]
        if includeScreenshot, let frame = model.latestFrame,
           let encoded = encodeJPEG(frame.image, maxWidth: nil, quality: 0.75) {
            content.append(.image(base64: encoded.base64, mimeType: "image/jpeg"))
        }
        return MCPToolResult(content: content, isError: false)
    }

    private func runDirectAction(
        _ action: PhoneAction,
        label: String,
        details: [String: Any],
        settleVertical: Bool = false,
        autoConnect: Bool,
        waitAfterMs: Int,
        includeScreenshot: Bool
    ) async -> MCPToolResult {
        guard !directActionInFlight else {
            return .text("Another direct control action is already running. Wait for it to finish.", isError: true)
        }
        if live?.active == true && live?.actionInFlight == true {
            return .text("An OpenAI live action is currently executing. Wait for it to finish before calling a direct action.", isError: true)
        }
        do {
            let (model, device, geometry) = try await ensureDirectControl(autoConnect: autoConnect)
            directActionInFlight = true
            defer { directActionInFlight = false }
            try await PhoneInputDelivery.deliver(
                action,
                settleVertical: settleVertical,
                contextIsValid: { [weak self] in
                    guard let self else { return false }
                    let livePaused = (self.live?.active == true) && (self.live?.paused == true)
                    return model.inputReady && model.session?.id == device.id && !livePaused
                },
                send: { [weak self] event in
                    guard let self else { throw PhoneInputDelivery.Failure.contextChanged }
                    try await self.deliverDirectEvent(event, geometry: geometry, to: device)
                }
            )
            directInputs += 1
            if live?.active == true { live?.noteUserActivity(source: "mcp") } else { noteDirectActivity() }
            let clampedWait = max(0, min(waitAfterMs, 3000))
            if clampedWait > 0 {
                try? await Task.sleep(for: .milliseconds(clampedWait))
            }
            var summary = details
            summary["action"] = label
            return directActionResult(summary, model: model, includeScreenshot: includeScreenshot)
        } catch {
            return .text("Direct \(label) failed: \(error.localizedDescription)", isError: true)
        }
    }

    private func normalizeDirectPoint(
        x: Double,
        y: Double,
        args: MCPArguments,
        geometry: GlideScreenGeometry
    ) -> (x: Double, y: Double)? {
        let rawSpace = (args.string("space") ?? "auto").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let space = MCPDirectCoordinates.Space(rawValue: rawSpace) else { return nil }
        let displayed = geometry.displayedPixels
        let shot = ScreenFrameSizing.screenshot(
            pixelWidth: displayed.width,
            pixelHeight: displayed.height,
            explicitMaxWidth: nil
        ) ?? ScreenFrameSizing.Dimensions(width: displayed.width, height: displayed.height)
        return MCPDirectCoordinates.normalize(
            x: x,
            y: y,
            space: space,
            screenshotWidth: shot.width,
            screenshotHeight: shot.height,
            nativeWidth: displayed.width,
            nativeHeight: displayed.height,
            imageWidth: args.int("image_width"),
            imageHeight: args.int("image_height")
        )
    }

    private func handleDirectConnect(args: MCPArguments) async -> MCPToolResult {
        do {
            let (model, _, _) = try await ensureDirectControl(autoConnect: true)
            let includeScreenshot = args.bool("include_screenshot") ?? false
            return directActionResult(
                [
                    "connected": true,
                    "openai_session_active": live?.active == true,
                    "keyboard_bridge_connected": SkydiveKeyboardBridge.shared.isConnected,
                ],
                model: model,
                includeScreenshot: includeScreenshot
            )
        } catch {
            return .text("Failed to connect direct phone control: \(error.localizedDescription)", isError: true)
        }
    }

    private func handleDirectDisconnect() async -> MCPToolResult {
        if let live, live.active {
            live.stop("Stopped via MCP direct disconnect.", .stopped)
        }
        await stopDirectControl(releasePhone: true)
        return jsonToolResult([
            "ok": true,
            "direct_control_active": false,
            "session_active": live?.active == true,
        ])
    }

    private func handleTap(args: MCPArguments) async -> MCPToolResult {
        guard let rawX = args.double("x"), let rawY = args.double("y") else {
            return .text("Missing required numeric 'x' and 'y' arguments.", isError: true)
        }
        let autoConnect = args.bool("auto_connect") ?? true
        let includeScreenshot = args.bool("include_screenshot") ?? false
        let waitAfterMs = args.int("wait_after_ms") ?? 250
        let count = max(1, min(args.int("count") ?? 1, 5))
        let duration = args.double("duration")

        let geometry: GlideScreenGeometry
        do {
            (_, _, geometry) = try await ensureDirectControl(autoConnect: autoConnect)
        } catch {
            return .text("Direct tap failed: \(error.localizedDescription)", isError: true)
        }
        guard let norm = normalizeDirectPoint(x: rawX, y: rawY, args: args, geometry: geometry) else {
            return .text("Coordinates (\(rawX), \(rawY)) are out of bounds or 'space' is invalid.", isError: true)
        }

        let action: PhoneAction
        let label: String
        var details: [String: Any] = ["x": norm.x, "y": norm.y]
        if let duration, duration > 0 {
            let clampedDuration = max(0.05, min(duration, 5.0))
            action = .longPress(x: norm.x, y: norm.y, duration: clampedDuration)
            label = "long_press"
            details["duration"] = clampedDuration
        } else if count > 1 {
            action = .multiTap(x: norm.x, y: norm.y, count: count)
            label = "multi_tap"
            details["count"] = count
        } else {
            action = .tap(x: norm.x, y: norm.y)
            label = "tap"
        }
        return await runDirectAction(
            action,
            label: label,
            details: details,
            autoConnect: autoConnect,
            waitAfterMs: waitAfterMs,
            includeScreenshot: includeScreenshot
        )
    }

    private func handleSwipe(args: MCPArguments) async -> MCPToolResult {
        let autoConnect = args.bool("auto_connect") ?? true
        let includeScreenshot = args.bool("include_screenshot") ?? false
        let waitAfterMs = args.int("wait_after_ms") ?? 350
        let duration = max(0.05, min(args.double("duration") ?? 0.30, 5.0))

        let geometry: GlideScreenGeometry
        do {
            (_, _, geometry) = try await ensureDirectControl(autoConnect: autoConnect)
        } catch {
            return .text("Direct swipe failed: \(error.localizedDescription)", isError: true)
        }

        let fromX: Double
        let fromY: Double
        let toX: Double
        let toY: Double
        var details: [String: Any] = ["duration": duration]

        if let direction = args.string("direction"), !direction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard let endpoints = MCPDirectCoordinates.directionalSwipe(direction: direction, distance: args.string("distance")) else {
                return .text("Invalid 'direction' or 'distance' for skydive_swipe.", isError: true)
            }
            fromX = endpoints.fromX
            fromY = endpoints.fromY
            toX = endpoints.toX
            toY = endpoints.toY
            details["direction"] = direction.lowercased()
            details["distance"] = (args.string("distance") ?? "medium").lowercased()
        } else if let fx = args.double("from_x"), let fy = args.double("from_y"),
                  let tx = args.double("to_x"), let ty = args.double("to_y") {
            guard let start = normalizeDirectPoint(x: fx, y: fy, args: args, geometry: geometry),
                  let end = normalizeDirectPoint(x: tx, y: ty, args: args, geometry: geometry) else {
                return .text("Swipe coordinates are out of bounds or 'space' is invalid.", isError: true)
            }
            guard start.x != end.x || start.y != end.y else {
                return .text("Swipe start and end coordinates must differ.", isError: true)
            }
            fromX = start.x
            fromY = start.y
            toX = end.x
            toY = end.y
        } else {
            return .text("Provide either 'direction' ('up'/'down'/'left'/'right') or explicit 'from_x', 'from_y', 'to_x', 'to_y'.", isError: true)
        }

        details["from"] = ["x": fromX, "y": fromY]
        details["to"] = ["x": toX, "y": toY]
        let action = PhoneAction.swipe(fromX: fromX, fromY: fromY, toX: toX, toY: toY, duration: duration)
        return await runDirectAction(
            action,
            label: "swipe",
            details: details,
            settleVertical: true,
            autoConnect: autoConnect,
            waitAfterMs: waitAfterMs,
            includeScreenshot: includeScreenshot
        )
    }

    private func handleType(args: MCPArguments) async -> MCPToolResult {
        guard let text = args.string("text"), !text.isEmpty else {
            return .text("Missing required non-empty 'text' argument.", isError: true)
        }
        guard text.utf8.count <= 32768 else {
            return .text("Text exceeds 32768 UTF-8 bytes limit.", isError: true)
        }
        let submit = args.bool("submit") ?? false
        let autoConnect = args.bool("auto_connect") ?? true
        let includeScreenshot = args.bool("include_screenshot") ?? false
        let waitAfterMs = args.int("wait_after_ms") ?? 250

        let typeResult = await runDirectAction(
            .typeText(text),
            label: "type",
            details: ["length": text.count, "submit": submit],
            autoConnect: autoConnect,
            waitAfterMs: submit ? 80 : waitAfterMs,
            includeScreenshot: !submit && includeScreenshot
        )
        if typeResult.isError || !submit {
            return typeResult
        }
        return await runDirectAction(
            .key(.returnKey, modifiers: [], count: 1),
            label: "type_and_submit",
            details: ["length": text.count, "submit": true],
            autoConnect: autoConnect,
            waitAfterMs: waitAfterMs,
            includeScreenshot: includeScreenshot
        )
    }

    private func handlePressKey(args: MCPArguments) async -> MCPToolResult {
        guard let rawKey = args.string("key"), !rawKey.isEmpty else {
            return .text("Missing required 'key' argument.", isError: true)
        }
        let rawMods = args.stringArray("modifiers") ?? []
        var mods: PhoneKeyModifiers = []
        for token in rawMods {
            guard let parsed = GlideCursor.parseModifier(token) else {
                return .text("Unknown modifier '\(token)'. Use cmd, ctrl, option, or shift.", isError: true)
            }
            mods.insert(parsed)
        }
        let count = max(1, min(args.int("count") ?? 1, 50))
        let autoConnect = args.bool("auto_connect") ?? true
        let includeScreenshot = args.bool("include_screenshot") ?? false
        let waitAfterMs = args.int("wait_after_ms") ?? 200

        let action: PhoneAction
        if let special = GlideCursor.specialKey(rawKey) {
            action = .key(special, modifiers: mods, count: count)
        } else if rawKey.utf8.count == 1, (32...126).contains(rawKey.utf8.first ?? 0) {
            if !mods.isEmpty {
                action = .shortcut(rawKey, modifiers: mods)
            } else {
                let repeated = count > 1 ? String(repeating: rawKey, count: count) : rawKey
                action = .typeText(repeated)
            }
        } else {
            return .text("Unsupported key '\(rawKey)'. Use enter/backspace/tab/escape/space/up/down/left/right or a single printable ASCII character.", isError: true)
        }

        return await runDirectAction(
            action,
            label: "press_key",
            details: ["key": rawKey, "modifiers": rawMods, "count": count],
            autoConnect: autoConnect,
            waitAfterMs: waitAfterMs,
            includeScreenshot: includeScreenshot
        )
    }

    private func handlePressButton(args: MCPArguments) async -> MCPToolResult {
        guard let rawButton = args.string("button")?.trimmingCharacters(in: .whitespacesAndNewlines), !rawButton.isEmpty else {
            return .text("Missing required 'button' argument.", isError: true)
        }
        let autoConnect = args.bool("auto_connect") ?? true
        let includeScreenshot = args.bool("include_screenshot") ?? false
        let waitAfterMs = args.int("wait_after_ms") ?? 350

        let action: PhoneAction
        if let hw = GlideCursor.hardwareButton(rawButton) {
            action = .button(hw)
        } else if let gesture = GlideCursor.systemGesture(rawButton) {
            action = gesture
        } else {
            return .text("Unknown button '\(rawButton)'. Supported: home, volume_up, volume_down, mute, siri, screenshot, spotlight, app_switcher, control_center, notification_center, back.", isError: true)
        }

        return await runDirectAction(
            action,
            label: "press_button",
            details: ["button": rawButton.lowercased()],
            autoConnect: autoConnect,
            waitAfterMs: waitAfterMs,
            includeScreenshot: includeScreenshot
        )
    }

    private func handleLaunchApp(args: MCPArguments) async -> MCPToolResult {
        guard let rawTarget = args.string("target")?.trimmingCharacters(in: .whitespacesAndNewlines), !rawTarget.isEmpty else {
            return .text("Missing required 'target' argument.", isError: true)
        }
        guard let launch = QuickLaunch.parseDirectTarget(rawTarget) else {
            return .text("Could not parse launch target '\(rawTarget)'. Supply a bundle ID (e.g. com.tencent.xin), alias (e.g. wechat, settings, genshin), 'shortcut:<name>', or 'url:<scheme>://...'.", isError: true)
        }
        guard !directActionInFlight else {
            return .text("Another direct control action is already running. Wait for it to finish.", isError: true)
        }
        if live?.active == true && live?.actionInFlight == true {
            return .text("An OpenAI live action is currently executing. Wait for it to finish before launching an app.", isError: true)
        }
        let autoConnect = args.bool("auto_connect") ?? true
        let includeScreenshot = args.bool("include_screenshot") ?? false
        let waitAfterMs = max(0, min(args.int("wait_after_ms") ?? 600, 3000))

        do {
            let (model, device, _) = try await ensureDirectControl(autoConnect: autoConnect)
            directActionInFlight = true
            defer { directActionInFlight = false }
            let (opened, path) = try await directLauncher.openApp(launch) {
                model.session?.id == device.id
            }
            guard opened else {
                return .text("Could not launch '\(rawTarget)' (path: \(path.rawValue)). Check the bundle ID or ensure the iPhone is unlocked.", isError: true)
            }
            directInputs += 1
            if live?.active == true { live?.noteUserActivity(source: "mcp") } else { noteDirectActivity() }
            if waitAfterMs > 0 {
                try? await Task.sleep(for: .milliseconds(waitAfterMs))
            }
            return directActionResult(
                [
                    "action": "launch_app",
                    "target": rawTarget,
                    "path": path.rawValue,
                ],
                model: model,
                includeScreenshot: includeScreenshot
            )
        } catch {
            return .text("Direct launch_app failed: \(error.localizedDescription)", isError: true)
        }
    }

    private func handleSendPrompt(args: MCPArguments) async -> MCPToolResult {
        guard let prompt = args.string("prompt")?.trimmingCharacters(in: .whitespacesAndNewlines), !prompt.isEmpty else {
            return .text("Missing required non-empty 'prompt' argument.", isError: true)
        }
        guard !promptInFlight else {
            return .text("Another MCP prompt is already running. Wait for it to finish or call skydive_status.", isError: true)
        }
        guard !startingSession else {
            return .text("Skydive is already starting a live session. Wait for it to finish connecting.", isError: true)
        }
        guard let model, let live else {
            return .text("Skydive controllers not attached yet.", isError: true)
        }

        let waitForReply = args.bool("wait_for_reply") ?? true
        let requestedWait = args.double("wait_seconds") ?? args.double("timeout_seconds") ?? 30
        let waitSeconds = waitForReply ? max(0, min(requestedWait, 150)) : 0
        let autoStart = args.bool("auto_start") ?? true
        let newConversation = args.bool("new_conversation") ?? false
        let muteMic = args.bool("mute_mic") ?? true
        let includeScreenshot = args.bool("include_screenshot") ?? false

        promptInFlight = true
        activePromptSummary = String(prompt.prefix(60))
        defer {
            promptInFlight = false
            activePromptSummary = ""
        }

        let startUptime = ProcessInfo.processInfo.systemUptime
        let startNoteSeq = live.currentNoteSequence
        let startInputs = live.active && !newConversation ? live.inputs : 0
        var sentViaInitialOffer = false
        var acceptedEventID = ""
        let submittedIn: UUID

        do {
            if !live.active || newConversation {
                guard autoStart || newConversation else {
                    return .text("No active Skydive session and auto_start is false. Call skydive_start_session first.", isError: true)
                }
                // Start session with the prompt included directly in session.input.
                submittedIn = try await ensureLiveSession(muteMic: muteMic, initialPrompt: prompt, newConversation: newConversation)
                live.noteUserActivity(source: "mcp")
                sentViaInitialOffer = true
            } else {
                submittedIn = live.generation
                live.noteUserActivity(source: "mcp")
                if live.paused {
                    live.setMicMuted(muteMic)
                    live.resume(model, allowBackground: true)
                }
                acceptedEventID = try await live.sendTextPrompt(prompt, ackTimeout: .seconds(8))
                if live.generation == submittedIn { live.noteUserActivity(source: "mcp") }
            }
        } catch {
            return .text("Failed to submit prompt to Skydive: \(error.localizedDescription)", isError: true)
        }

        let isReply: (GlideLive.CapturedNote) -> Bool = { note in
            note.kind == "reply" || (note.kind == "help" && !note.isTransientNavigation)
        }
        var observed = live.promptResults(for: submittedIn, after: startNoteSeq)
        if waitSeconds > 0 {
            let deadline = ProcessInfo.processInfo.systemUptime + waitSeconds
            var firstReplyAt: Double?
            while ProcessInfo.processInfo.systemUptime < deadline {
                if Task.isCancelled || !live.active || live.generation != submittedIn { break }
                observed = live.promptResults(for: submittedIn, after: startNoteSeq) ?? observed
                let now = ProcessInfo.processInfo.systemUptime
                if firstReplyAt == nil, observed?.notes.contains(where: isReply) == true {
                    firstReplyAt = now
                }
                let idleFor = now - max(live.lastActivityAt, startUptime)
                let actionsDone = (observed?.inputs ?? startInputs) - startInputs
                // Settle quickly once a substantive reply arrived and no more actions occur.
                if let firstReplyAt, (now - firstReplyAt) >= 2.0, idleFor >= 2.0, !live.actionInFlight {
                    break
                }
                // If actions ran and the device has been quiet for 12s (with no action/switch running), return cleanly.
                if actionsDone > 0 && idleFor >= 12.0 && !live.actionInFlight {
                    break
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }

        let elapsedMs = Int((ProcessInfo.processInfo.systemUptime - startUptime) * 1000)
        let sameSession = live.generation == submittedIn
        // stop() captured the final notes before invalidating the submitted generation.
        let results = live.promptResults(for: submittedIn, after: startNoteSeq) ?? observed
        let actionsExecuted = max(0, (results?.inputs ?? startInputs) - startInputs)
        let collected = results?.notes ?? []
        let isTransientHelp: (GlideLive.CapturedNote) -> Bool = { note in
            note.kind == "help" && note.isTransientNavigation
        }
        let replies = collected.filter(isReply).map { "[\($0.kind)] \($0.text)" }
        let progress = collected
            .filter { $0.kind == "progress" || $0.kind == "done" || isTransientHelp($0) }
            .map { $0.text }

        let summary: [String: Any] = [
            "accepted": true,
            "delivery": sentViaInitialOffer ? "session.input" : "input.text.append",
            "event_id": acceptedEventID,
            "elapsed_ms": elapsedMs,
            "actions_executed": actionsExecuted,
            "session_active": sameSession && live.active,
            "session_connected": sameSession && live.connected,
            "replies": replies,
            "progress": Array(progress.suffix(5)),
            "status_message": sameSession ? live.message : "Skydive session ended or changed.",
        ]
        var content: [MCPContent] = [.text(encodeJSONString(summary))]
        if sameSession, includeScreenshot, let frame = model.latestFrame,
           let encoded = encodeJPEG(frame.image, maxWidth: nil, quality: 0.72) {
            content.append(.image(base64: encoded.base64, mimeType: "image/jpeg"))
        }
        return MCPToolResult(content: content, isError: false)
    }

    private func ensureLiveSession(muteMic: Bool, initialPrompt: String?, newConversation: Bool) async throws -> UUID {
        guard let model, let account, let live else {
            throw GlideError("Skydive is not ready.")
        }
        account.restoreIfNeeded()
        guard let accountIdentity = account.sessionIdentity else {
            throw GlideError("Sign in to ChatGPT inside Skydive first.")
        }
        guard !startingSession else { throw GlideError("Skydive is already starting a live session.") }
        startingSession = true
        defer { startingSession = false }
        if !live.active || newConversation {
            let handoffGeneration = live.generation
            let initialDeviceSessionID = model.deviceSessionID
            let hadSessionBefore = initialDeviceSessionID != nil
            let reusable = hadSessionBefore && !model.closing && model.latestFrame.map { frame in
                frame.glideGeometry != nil &&
                    (live.active || (0...1.5).contains(-frame.metadata.receivedAt.timeIntervalSinceNow))
            } == true
            if !reusable && model.backgrounded {
                throw GlideError("Open Skydive on the iPhone to restore phone control before starting a session.")
            }
            let accountKey = accountIdentity.contextScopeKey
            let memory = SkydiveMemoryStore.shared
            memory.syncAccount(accountKey)
            let initialConversationID = memory.activeConversationID

            let tap = ProcessInfo.processInfo.systemUptime
            let meter = Task { await account.usage() }
            do {
                if !reusable {
                    do { try await model.restorePhone() }
                    catch {
                        try Task.checkCancellation()
                        throw GlideError(await model.connectionFailureMessage(error))
                    }
                }
                let inputDeadline = ContinuousClock.now.advanced(by: .seconds(4))
                while !model.inputReady && ContinuousClock.now < inputDeadline {
                    try await Task.sleep(for: .milliseconds(100))
                }
                try Task.checkCancellation()
                guard account.sessionIdentity == accountIdentity else {
                    throw GlideError("The signed-in account changed while connecting. Start the session again.")
                }
                guard live.generation == handoffGeneration, newConversation || !live.active else {
                    throw GlideError("Another Skydive session started or ended while connecting. Check skydive_status before resubmitting.")
                }
                guard model.canArmControlDemo(allowBackground: true), model.latestFrame?.glideGeometry != nil else {
                    throw GlideError("iPhone screen or touch control is not ready. Make sure the iPhone is unlocked and its local VPN is connected.")
                }
                guard memory.activeConversationID == initialConversationID else {
                    throw GlideError("The active session window changed while connecting. Check Skydive and try again.")
                }
                if newConversation && !memory.canCreateConversation(forAccount: accountKey) {
                    throw GlideError("Could not create a new session window. Check Memory & context in Skydive.")
                }
                let conversationID = newConversation ? nil : memory.prepareConversation(accountKey: accountKey, forceNew: false)
                if live.active { live.stop(keepPhoneControl: true) }
                if directControlActive {
                    await stopDirectControl(releasePhone: false)
                }
                guard live.start(model, account, meter: meter, tappedAt: tap, conversationID: conversationID,
                                 pendingNewConversation: newConversation,
                                 muteMic: muteMic, initialPrompt: initialPrompt, allowBackground: true) else {
                    throw GlideError("Skydive could not start the live session.")
                }
            } catch {
                meter.cancel()
                let acquiredDeviceSession = model.deviceSessionID != nil && model.deviceSessionID != initialDeviceSessionID
                if acquiredDeviceSession && !live.active && !model.closing { await model.stop() }
                throw error
            }
        }
        let generation = live.generation
        let ready = await live.waitUntilSessionReady(timeout: .seconds(18))
        guard ready, live.generation == generation, account.sessionIdentity == accountIdentity else {
            let reason = live.message.isEmpty ? "Skydive did not finish connecting (session.created timeout)." : live.message
            throw GlideError(reason)
        }
        return generation
    }

    // MARK: - Helpers

    private func jsonToolResult(_ object: [String: Any]) -> MCPToolResult {
        .text(encodeJSONString(object))
    }

    private func encodeJSONString(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return text
    }

    private func encodeJPEG(_ image: CGImage, maxWidth: Int?, quality: Double) -> (base64: String, width: Int, height: Int)? {
        let srcW = image.width
        let srcH = image.height
        guard let target = ScreenFrameSizing.screenshot(pixelWidth: srcW, pixelHeight: srcH, explicitMaxWidth: maxWidth) else {
            return nil
        }
        let targetImage: CGImage
        let outW = target.width
        let outH = target.height
        if outW != srcW || outH != srcH {
            guard let ctx = CGContext(
                data: nil,
                width: outW,
                height: outH,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return nil }
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: outW, height: outH))
            guard let scaled = ctx.makeImage() else { return nil }
            targetImage = scaled
        } else {
            targetImage = image
        }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        let options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        CGImageDestinationAddImage(dest, targetImage, options as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return ((data as Data).base64EncodedString(), outW, outH)
    }
}
