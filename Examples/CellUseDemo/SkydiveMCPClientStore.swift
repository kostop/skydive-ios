import Foundation
import Observation
import PhoneProbeCore
import Security
import SkydiveLocalization

private enum RemoteMCPKeychain {
    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "\(Bundle.main.bundleIdentifier ?? "Skydive").remote-mcp",
         kSecAttrAccount as String: "api-key"]
    }

    static func read() -> String? {
        var lookup = query
        lookup[kSecReturnData as String] = true
        var item: CFTypeRef?
        guard SecItemCopyMatching(lookup as CFDictionary, &item) == errSecSuccess,
              let bytes = item as? Data else { return nil }
        return String(data: bytes, encoding: .utf8)
    }

    static func save(_ key: String) -> Bool {
        let attributes: [String: Any] = [
            kSecValueData as String: Data(key.utf8),
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(attributes) { _, value in value } as CFDictionary, nil)
        }
        return status == errSecSuccess
    }

    static func clear() -> Bool {
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }
}

private enum RemoteMCPClientError: LocalizedError {
    case disabled, missingKey, invalidEndpoint, invalidResponse, unsupportedVersion, responseTooLarge, network, timeout
    case http(Int)

    var errorDescription: String? {
        switch self {
        case .disabled: String(localized: "Enable EveryInfra / MCP tools first.", bundle: .skydive, locale: .skydive)
        case .missingKey: String(localized: "Save an MCP API key first.", bundle: .skydive, locale: .skydive)
        case .invalidEndpoint: String(localized: "Use HTTPS for remote endpoints and HTTP only on loopback. Keep credentials out of the URL.", bundle: .skydive, locale: .skydive)
        case .invalidResponse: String(localized: "The MCP server didn’t return an HTTP response.", bundle: .skydive, locale: .skydive)
        case .unsupportedVersion: String(localized: "This MCP server requires a different protocol version.", bundle: .skydive, locale: .skydive)
        case .responseTooLarge: String(localized: "The MCP server response is too large. Try requesting less data.", bundle: .skydive, locale: .skydive)
        case .network: String(localized: "Couldn’t reach the MCP server. Check the endpoint and your connection.", bundle: .skydive, locale: .skydive)
        case .timeout: String(localized: "The MCP server didn’t respond in time.", bundle: .skydive, locale: .skydive)
        case .http(401), .http(403): String(localized: "The MCP server denied access. Check the saved API key and its permissions.", bundle: .skydive, locale: .skydive)
        case let .http(status): String(localized: "The MCP server returned HTTP \(status).", bundle: .skydive, locale: .skydive)
        }
    }
}

private final class RemoteMCPNoRedirect: NSObject, URLSessionTaskDelegate {
    // Never forward the key or session header to a redirect target.
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? { nil }
}

private enum RemoteMCPHTTP {
    struct Response: Sendable {
        let payload: Data
        let sessionID: String?
    }

    private static let maxResponseBytes = 8 * 1024 * 1024
    private static let requestTimeout: TimeInterval = 35
    private static let pingTimeout: TimeInterval = 3
    private static let session = makeSession(timeout: requestTimeout)
    private static let pingSession = makeSession(timeout: pingTimeout)

    private static func makeSession(timeout: TimeInterval) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForResource = timeout
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        return URLSession(configuration: configuration, delegate: RemoteMCPNoRedirect(), delegateQueue: nil)
    }

    private static func request(_ payload: Data, url: URL, key: String, protocolVersion: String?, sessionID: String?, timeout: TimeInterval) -> URLRequest {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.httpBody = payload
        if !key.isEmpty { request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        request.setValue(protocolVersion, forHTTPHeaderField: "MCP-Protocol-Version")
        request.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id")
        return request
    }

    static func post(
        _ payload: Data, expectedID: Int?, url: URL, key: String, protocolVersion: String?, sessionID: String?,
        isCurrent: @escaping @Sendable () async -> Bool
    ) async throws -> Response {
        do {
            try Task.checkCancellation()
            let request = Self.request(payload, url: url, key: key, protocolVersion: protocolVersion, sessionID: sessionID, timeout: requestTimeout)
            let (bytes, response) = try await session.bytes(for: request)
            let transfer = bytes.task
            defer { transfer.cancel() }
            try Task.checkCancellation()
            guard let http = response as? HTTPURLResponse else { throw RemoteMCPClientError.invalidResponse }
            let status = http.statusCode
            let success = (200..<300).contains(status)
            if sessionID != nil, status == 404 { throw RemoteMCPProtocolError.sessionExpired }
            if !success, sessionID == nil { throw RemoteMCPClientError.http(status) }
            let returnedSessionID = http.value(forHTTPHeaderField: "Mcp-Session-Id")
            if success, expectedID == nil { return Response(payload: Data(), sessionID: returnedSessionID) }
            let eventStream = RemoteMCPJSONRPC.isEventStream(http.value(forHTTPHeaderField: "Content-Type"))
            let data = try await withTaskCancellationHandler {
                try await withThrowingTaskGroup(of: Void.self) { pings in
                    // Ping POSTs run alongside the stream and are canceled with the tracked request.
                    try await readPayload(bytes, eventStream: eventStream, expectedID: expectedID) { reply in
                        guard success else { return }
                        _ = pings.addTaskUnlessCancelled {
                            guard !Task.isCancelled, await isCurrent(), !Task.isCancelled else { return }
                            let ping = Self.request(reply, url: url, key: key, protocolVersion: protocolVersion ?? RemoteMCPJSONRPC.protocolVersion,
                                sessionID: returnedSessionID ?? sessionID, timeout: pingTimeout)
                            if let (body, _) = try? await pingSession.bytes(for: ping) { body.task.cancel() }
                        }
                    }
                }
            } onCancel: {
                transfer.cancel()
            }
            guard success else {
                // Some servers signal expiry via a JSON-RPC error rather than HTTP 404.
                do { _ = try RemoteMCPJSONRPC.decodeInitialize(data: data, contentType: nil) }
                catch RemoteMCPProtocolError.sessionExpired { throw RemoteMCPProtocolError.sessionExpired }
                catch { /* Use the HTTP status for other errors. */ }
                throw RemoteMCPClientError.http(status)
            }
            return Response(payload: data, sessionID: returnedSessionID)
        } catch let error as URLError {
            try Task.checkCancellation()
            throw error.code == .timedOut ? RemoteMCPClientError.timeout : RemoteMCPClientError.network
        }
    }

    private static func readPayload(
        _ bytes: URLSession.AsyncBytes, eventStream: Bool, expectedID: Int?, replyToPing: (Data) -> Void
    ) async throws -> Data {
        var pingBudget = 4
        func handle(_ messages: RemoteMCPJSONRPC.IncomingMessages?) -> Data? {
            guard let messages else { return nil }
            for reply in messages.pingReplies.prefix(pingBudget) {
                replyToPing(reply)
                pingBudget -= 1
            }
            return messages.response
        }
        var data = Data()
        if !eventStream {
            for try await byte in bytes {
                guard data.count < maxResponseBytes else { throw RemoteMCPClientError.responseTooLarge }
                data.append(byte)
            }
            return handle(RemoteMCPJSONRPC.inspectJSONPayload(data, expectedID: expectedID)) ?? Data()
        }

        var decoder = RemoteMCPJSONRPC.SSEDecoder(expectedID: expectedID)
        var received = 0
        var afterCR = false
        for try await byte in bytes {
            received += 1
            guard received <= maxResponseBytes else { throw RemoteMCPClientError.responseTooLarge }
            if byte == 10 || byte == 13 {
                if byte == 10 && afterCR { afterCR = false; continue }
                afterCR = byte == 13
                if let payload = handle(decoder.append(line: String(decoding: data, as: UTF8.self))) { return payload }
                data.removeAll(keepingCapacity: true)
            } else {
                afterCR = false
                data.append(byte)
            }
        }
        if !data.isEmpty, let payload = handle(decoder.append(line: String(decoding: data, as: UTF8.self))) { return payload }
        return handle(decoder.append(line: "")) ?? Data()
    }
}

@MainActor @Observable final class SkydiveMCPClientStore {
    struct RecentCall: Identifiable {
        let id = UUID()
        let date = Date()
        let toolName: String
        let isError: Bool
        let preview: String
    }

    private struct RequestContext: Sendable {
        let revision: UInt64
        let url: URL
        let key: String
    }

    private struct Connection {
        let id: UUID
        let sessionID: String?
        let version: String
        let serverName: String?
    }

    private struct Handshake {
        let id: UUID
        let task: Task<Void, Never>
        var waiters: [UUID: CheckedContinuation<Connection, Error>]
    }

    static let shared = SkydiveMCPClientStore()
    private static let enabledKey = "skydive.remoteMCP.enabled"
    private static let endpointKey = "skydive.remoteMCP.endpoint"
    private static let serverNameKey = "skydive.remoteMCP.serverName"
    private static let toolsKey = "skydive.remoteMCP.tools"
    private static let blockedKey = "skydive.remoteMCP.credentialBlocked"

    var enabled: Bool {
        didSet {
            guard enabled != oldValue else { return }
            UserDefaults.standard.set(enabled, forKey: Self.enabledKey)
            invalidateConnection()
        }
    }
    private(set) var endpointURLString: String
    private(set) var serverName: String
    private(set) var cachedTools: [RemoteMCPToolInfo]
    private(set) var apiKeyHint: String?
    private(set) var apiKeyRemovalPending: Bool
    private(set) var statusMessage = ""
    private(set) var lastError = ""
    private(set) var refreshingTools = false
    private(set) var recentCalls: [RecentCall] = []
    @ObservationIgnored private var revision: UInt64 = 0
    @ObservationIgnored private var nextID = 0
    @ObservationIgnored private var connection: Connection?
    @ObservationIgnored private var handshake: Handshake?
    @ObservationIgnored private var activeRequests: [UUID: Task<RemoteMCPHTTP.Response, Error>] = [:]

    var hasAPIKey: Bool { apiKeyHint != nil }
    var isReadyForLiveCalls: Bool { enabled && hasAPIKey && endpointURL != nil }
    var isEveryInfraEndpoint: Bool { endpointURL?.host?.lowercased() == "api.everyinfra.com" }
    var availableTools: [RemoteMCPToolInfo] {
        cachedTools.isEmpty && isEveryInfraEndpoint ? Self.everyInfraTools : cachedTools
    }
    private var endpointURL: URL? { RemoteMCPConfigValidator.validatedURL(from: endpointURLString) }

    private init() {
        let defaults = UserDefaults.standard
        let blocked = defaults.bool(forKey: Self.blockedKey)
        let key = blocked ? nil : RemoteMCPKeychain.read()
        let raw = defaults.string(forKey: Self.endpointKey) ?? RemoteMCPConfigValidator.defaultEveryInfraURL
        let url = Self.validatedEndpoint(raw, key: key)
        apiKeyRemovalPending = blocked
        apiKeyHint = key.map(RemoteMCPFormatter.maskedKeyHint)
        enabled = url != nil && !blocked && defaults.bool(forKey: Self.enabledKey)
        endpointURLString = url?.absoluteString ?? RemoteMCPConfigValidator.defaultEveryInfraURL
        let defaultName = url == nil || url?.host?.lowercased() == "api.everyinfra.com" ? "EveryInfra" : "Remote MCP"
        serverName = url.flatMap { _ in defaults.string(forKey: Self.serverNameKey) } ?? defaultName
        cachedTools = url == nil ? [] : defaults.data(forKey: Self.toolsKey)
            .flatMap { try? JSONDecoder().decode([RemoteMCPToolInfo].self, from: $0) } ?? []
        if url == nil {
            defaults.removeObject(forKey: Self.endpointKey)
            defaults.removeObject(forKey: Self.serverNameKey)
            defaults.removeObject(forKey: Self.toolsKey)
            defaults.set(false, forKey: Self.enabledKey)
            lastError = String(localized: "The saved URL was unsafe and was reset. Verify the endpoint before using MCP.", bundle: .skydive, locale: .skydive)
        }
    }

    func validatedEndpoint(_ raw: String) -> URL? {
        Self.validatedEndpoint(raw, key: RemoteMCPKeychain.read())
    }

    @discardableResult
    func setEndpointURL(_ raw: String) -> Bool {
        guard let url = validatedEndpoint(raw) else {
            lastError = RemoteMCPClientError.invalidEndpoint.localizedDescription
            return false
        }
        lastError = ""
        guard endpointURLString != url.absoluteString else { return true }
        invalidateConnection()
        endpointURLString = url.absoluteString
        UserDefaults.standard.set(endpointURLString, forKey: Self.endpointKey)
        clearCatalog()
        clearRecentCalls()
        statusMessage = String(localized: "MCP endpoint updated.", bundle: .skydive, locale: .skydive)
        return true
    }

    @discardableResult
    func saveAPIKey(_ raw: String) -> Bool {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, key.utf8.allSatisfy({
            switch $0 {
            case 43, 45...57, 61, 65...90, 95, 97...122, 126: true
            default: false
            }
        }) else {
            lastError = String(localized: "Enter a valid MCP API key without spaces.", bundle: .skydive, locale: .skydive)
            return false
        }
        guard Self.validatedEndpoint(endpointURLString, key: key) != nil else {
            if enabled { enabled = false } else { invalidateConnection() }
            endpointURLString = RemoteMCPConfigValidator.defaultEveryInfraURL
            UserDefaults.standard.removeObject(forKey: Self.endpointKey)
            clearCatalog()
            lastError = String(localized: "The saved URL was unsafe and was reset. Verify the endpoint before saving your key.", bundle: .skydive, locale: .skydive)
            return false
        }
        guard RemoteMCPKeychain.save(key) else {
            lastError = String(localized: "Couldn’t save the API key in Keychain. Unlock your iPhone and try again.", bundle: .skydive, locale: .skydive)
            return false
        }
        if enabled { invalidateConnection() } else { enabled = true }
        clearCatalog()
        clearRecentCalls()
        setCredentialBlocked(false)
        apiKeyHint = RemoteMCPFormatter.maskedKeyHint(key)
        statusMessage = String(localized: "API key saved in Keychain.", bundle: .skydive, locale: .skydive)
        return true
    }

    @discardableResult
    func clearAPIKey() -> Bool {
        invalidateConnection()
        clearCatalog()
        clearRecentCalls()
        apiKeyHint = nil
        setCredentialBlocked(true)
        guard RemoteMCPKeychain.clear() else {
            if enabled { enabled = false }
            lastError = String(localized: "Couldn’t remove the API key from Keychain. Unlock your iPhone and try again.", bundle: .skydive, locale: .skydive)
            return false
        }
        setCredentialBlocked(false)
        statusMessage = String(localized: "API key removed.", bundle: .skydive, locale: .skydive)
        return true
    }

    func handleSignOut() throws {
        guard clearAPIKey() else { throw GlideError(lastError) }
        enabled = false
    }

    private func setCredentialBlocked(_ blocked: Bool) {
        apiKeyRemovalPending = blocked
        UserDefaults.standard.set(blocked, forKey: Self.blockedKey)
    }

    private static func validatedEndpoint(_ raw: String, key: String?) -> URL? {
        guard let url = RemoteMCPConfigValidator.validatedURL(from: raw) else { return nil }
        guard let key, !key.isEmpty else { return url }
        if key.count >= 10 {
            let decoded = url.absoluteString.removingPercentEncoding ?? url.absoluteString
            if decoded.contains(key) { return nil }
        } else if let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
                  components.path.split(separator: "/").contains(where: { $0 == key }) ||
                  components.queryItems?.contains(where: { $0.value == key || $0.name == key }) == true {
            return nil
        }
        return url
    }

    func clearRecentCalls() { recentCalls.removeAll() }

    func promptInstructionsSection() -> String {
        guard isReadyForLiveCalls, let key = RemoteMCPKeychain.read() else { return "" }
        let label = RemoteMCPFormatter.sanitizedText(serverName, redacting: key)
        return RemoteMCPFormatter.buildInstructionsSection(serverName: label, tools: availableTools)
    }

    func visibleToolName(_ name: String) -> String {
        RemoteMCPFormatter.sanitizedText(name, redacting: RemoteMCPKeychain.read())
    }

    func formatSessionResult(toolName: String, result: RemoteMCPCallResult) -> String? {
        guard isReadyForLiveCalls, let key = RemoteMCPKeychain.read() else { return nil }
        return RemoteMCPFormatter.formatToolResultForSession(toolName: toolName, result: result, redacting: key)
    }

    func refreshTools() async {
        guard !refreshingTools else { return }
        let expectedRevision = revision
        refreshingTools = true
        statusMessage = String(localized: "Connecting to MCP server…", bundle: .skydive, locale: .skydive)
        lastError = ""
        defer { if revision == expectedRevision { refreshingTools = false } }
        do {
            let context = try requestContext()
            connection = nil
            let (tools, server): ([RemoteMCPToolInfo], String?) = try await withConnection(context) { connection in
                var tools: [RemoteMCPToolInfo] = []
                var names = Set<String>()
                var cursors = Set<String>()
                var cursor: String?
                for _ in 0..<8 {
                    let id = self.requestID()
                    let response = try await self.post(RemoteMCPJSONRPC.toolsListRequest(id: id, cursor: cursor),
                        id: id, context: context, connection: connection)
                    let page = try RemoteMCPJSONRPC.toolsListPage(data: response.payload, contentType: nil)
                    for tool in page.tools where names.insert(tool.name).inserted {
                        tools.append(tool)
                        if tools.count == 64 { break }
                    }
                    guard tools.count < 64, let next = page.nextCursor, !next.isEmpty, cursors.insert(next).inserted else { break }
                    cursor = next
                }
                return (tools, connection.serverName)
            }
            try checkCurrent(context)
            func includesCredential(_ param: String) -> Bool {
                RemoteMCPFormatter.sanitizedText(param).contains(context.key)
            }
            let safeTools = tools.compactMap { tool -> RemoteMCPToolInfo? in
                guard !includesCredential(tool.name) else { return nil }
                return RemoteMCPToolInfo(name: tool.name, description: RemoteMCPFormatter.sanitizedText(tool.description, redacting: context.key),
                    requiredParams: tool.requiredParams.filter { !includesCredential($0) },
                    optionalParams: tool.optionalParams.filter { !includesCredential($0) })
            }
            persistTools(safeTools, server: server ?? defaultServerName)
            statusMessage = String(localized: "Connected. \(safeTools.count) tools refreshed.", bundle: .skydive, locale: .skydive)
        } catch {
            guard revision == expectedRevision, !Task.isCancelled else { return }
            statusMessage = ""
            lastError = Self.safeMessage(for: error)
        }
    }

    func callTool(name: String, argumentsJSON: Data) async throws -> RemoteMCPCallResult {
        let context = try requestContext()
        do {
            let result = try await withConnection(context) { connection in
                let id = self.requestID()
                let body = try RemoteMCPJSONRPC.toolsCallRequest(id: id, name: name, argumentsJSON: argumentsJSON)
                let response = try await self.post(body, id: id, context: context, connection: connection)
                return try RemoteMCPJSONRPC.decodeToolCall(data: response.payload, contentType: nil)
            }
            try checkCurrent(context)
            let safeResult = RemoteMCPCallResult(text: RemoteMCPFormatter.sanitizedText(result.text, redacting: context.key), isError: result.isError)
            recordCall(name, result: safeResult, key: context.key)
            return safeResult
        } catch {
            try checkCurrent(context)
            let message = RemoteMCPFormatter.sanitizedText(Self.safeMessage(for: error), redacting: context.key)
            recordCall(name, result: RemoteMCPCallResult(text: message, isError: true), key: context.key)
            throw error
        }
    }

    static func safeMessage(for error: Error) -> String {
        if let error = error as? RemoteMCPClientError { return error.localizedDescription }
        if let error = error as? RemoteMCPProtocolError {
            switch error {
            case .invalidArguments: return String(localized: "MCP tool arguments must be a JSON object of at most 8192 bytes.", bundle: .skydive, locale: .skydive)
            case .invalidResponse: return String(localized: "The MCP server returned an unexpected response.", bundle: .skydive, locale: .skydive)
            case .sessionExpired: return String(localized: "The MCP server session expired.", bundle: .skydive, locale: .skydive)
            case let .rpc(code): return code.map { String(localized: "The MCP server returned a JSON-RPC error (\($0)).", bundle: .skydive, locale: .skydive) } ?? String(localized: "The MCP server returned a JSON-RPC error.", bundle: .skydive, locale: .skydive)
            }
        }
        return String(localized: "Couldn’t complete the MCP request.", bundle: .skydive, locale: .skydive)
    }

    private func requestContext() throws -> RequestContext {
        try Task.checkCancellation()
        guard enabled else { throw RemoteMCPClientError.disabled }
        guard let url = endpointURL else { throw RemoteMCPClientError.invalidEndpoint }
        guard !apiKeyRemovalPending, let key = RemoteMCPKeychain.read(), !key.isEmpty else { throw RemoteMCPClientError.missingKey }
        return RequestContext(revision: revision, url: url, key: key)
    }

    private func checkCurrent(_ context: RequestContext) throws {
        try Task.checkCancellation()
        guard revision == context.revision else { throw CancellationError() }
    }

    private var defaultServerName: String { isEveryInfraEndpoint ? "EveryInfra" : "Remote MCP" }

    private func persistTools(_ tools: [RemoteMCPToolInfo], server: String) {
        cachedTools = tools
        serverName = server
        UserDefaults.standard.set(try? JSONEncoder().encode(tools), forKey: Self.toolsKey)
        UserDefaults.standard.set(server, forKey: Self.serverNameKey)
    }

    private func clearCatalog() {
        cachedTools = []
        serverName = defaultServerName
        UserDefaults.standard.removeObject(forKey: Self.toolsKey)
        UserDefaults.standard.removeObject(forKey: Self.serverNameKey)
    }

    private func invalidateConnection() {
        revision &+= 1
        for request in activeRequests.values { request.cancel() }
        activeRequests.removeAll()
        if let handshake {
            self.handshake = nil
            handshake.task.cancel()
            for waiter in handshake.waiters.values { waiter.resume(throwing: CancellationError()) }
        }
        connection = nil
        refreshingTools = false
        lastError = ""
        statusMessage = ""
    }

    private func requestID() -> Int {
        nextID += 1
        return nextID
    }

    private func post(_ data: Data, id: Int?, context: RequestContext, connection: Connection? = nil) async throws -> RemoteMCPHTTP.Response {
        try checkCurrent(context)
        let ticket = UUID()
        let task = Task { @MainActor in
            try checkCurrent(context)
            return try await RemoteMCPHTTP.post(data, expectedID: id, url: context.url, key: context.key,
                protocolVersion: connection?.version, sessionID: connection?.sessionID) {
                await self.isCurrent(revision: context.revision)
            }
        }
        activeRequests[ticket] = task
        defer { activeRequests.removeValue(forKey: ticket) }
        let response = try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
        try checkCurrent(context)
        return response
    }

    private func isCurrent(revision: UInt64) -> Bool { revision == self.revision }

    private func connect(_ context: RequestContext) async throws -> Connection {
        try checkCurrent(context)
        if let connection { return connection }
        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (waiter: CheckedContinuation<Connection, Error>) in
                if Task.isCancelled {
                    waiter.resume(throwing: CancellationError())
                    return
                }
                if handshake != nil {
                    handshake?.waiters[waiterID] = waiter
                } else {
                    let ticket = UUID()
                    let task = Task { @MainActor in
                        do {
                            let opened = try await openConnection(context, ticket: ticket)
                            try checkCurrent(context)
                            guard handshake?.id == ticket else { return }
                            connection = opened
                            finishHandshake(ticket, result: .success(opened))
                        } catch {
                            finishHandshake(ticket, result: .failure(error))
                        }
                    }
                    handshake = Handshake(id: ticket, task: task, waiters: [waiterID: waiter])
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancelHandshakeWaiter(waiterID) }
        }
    }

    private func cancelHandshakeWaiter(_ id: UUID) {
        guard let waiter = handshake?.waiters.removeValue(forKey: id) else { return }
        if let handshake, handshake.waiters.isEmpty {
            self.handshake = nil
            handshake.task.cancel()
        }
        waiter.resume(throwing: CancellationError())
    }

    private func finishHandshake(_ ticket: UUID, result: Result<Connection, Error>) {
        guard let handshake, handshake.id == ticket else { return }
        self.handshake = nil
        for waiter in handshake.waiters.values { waiter.resume(with: result) }
    }

    private func openConnection(_ context: RequestContext, ticket: UUID) async throws -> Connection {
        let id = requestID()
        let response = try await post(RemoteMCPJSONRPC.initializeRequest(id: id), id: id, context: context)
        let info: (serverName: String?, protocolVersion: String)
        do {
            info = try RemoteMCPJSONRPC.initializeResponse(data: response.payload, contentType: nil)
        } catch RemoteMCPProtocolError.sessionExpired {
            // No session ID was sent, so there is nothing to renew.
            throw RemoteMCPProtocolError.rpc(code: nil)
        }
        guard [RemoteMCPJSONRPC.protocolVersion, "2025-06-18", "2025-11-25"].contains(info.protocolVersion) else {
            throw RemoteMCPClientError.unsupportedVersion
        }
        let server = info.serverName.map { String(RemoteMCPFormatter.sanitizedText($0, redacting: context.key).prefix(80)) }
        let opened = Connection(id: ticket, sessionID: response.sessionID, version: info.protocolVersion, serverName: server)
        do {
            _ = try await post(RemoteMCPJSONRPC.initializedNotification(), id: nil, context: context, connection: opened)
        } catch RemoteMCPClientError.http(404) {
            // A stateless endpoint may not implement the notification.
        } catch RemoteMCPClientError.http(405) {
            // The endpoint does not accept notifications.
        }
        return opened
    }

    private func withConnection<T>(_ context: RequestContext, retrySession: Bool = true,
                                   operation: @MainActor (Connection) async throws -> T) async throws -> T {
        var used: Connection?
        do {
            let opened = try await connect(context)
            used = opened
            return try await operation(opened)
        } catch RemoteMCPProtocolError.sessionExpired {
            try checkCurrent(context)
            if let used {
                guard used.sessionID != nil else { throw RemoteMCPProtocolError.sessionExpired }
                if connection?.id == used.id { connection = nil }
            }
            guard retrySession else { throw RemoteMCPProtocolError.sessionExpired }
            return try await withConnection(context, retrySession: false, operation: operation)
        }
    }

    private func recordCall(_ name: String, result: RemoteMCPCallResult, key: String) {
        let preview = result.text.isEmpty ? String(localized: "No text returned.", bundle: .skydive, locale: .skydive) : String(result.text.prefix(240))
        recentCalls.insert(RecentCall(toolName: RemoteMCPFormatter.sanitizedText(name, redacting: key), isError: result.isError, preview: preview), at: 0)
        if recentCalls.count > 20 { recentCalls.removeLast() }
    }

    private static let everyInfraTools: [RemoteMCPToolInfo] = [
        .init(name: "everyinfra_list_capabilities", description: "Find data platforms, parameters, and prices. Free.", optionalParams: ["platform"]),
        .init(name: "everyinfra_search", description: "Search or retrieve sources. For web search, use tool: web and params.q.", requiredParams: ["tool"], optionalParams: ["params"]),
        .init(name: "everyinfra_call_api", description: "Call a structured data capability. Charges per call.", requiredParams: ["platform", "action"], optionalParams: ["params", "mode"]),
        .init(name: "everyinfra_get_job", description: "Read the status or result of an async job. Free.", requiredParams: ["job_id"]),
        .init(name: "everyinfra_chat", description: "Summarize or classify data using an OpenAI-compatible chat request.", requiredParams: ["messages"], optionalParams: ["model"]),
        .init(name: "everyinfra_get_account", description: "Read the current account balance, usage, and rate limits. Free."),
    ]
}
