import CryptoKit
import SkydiveLocalization
import Foundation
import Security

struct GlideError: LocalizedError {
    let message: String
    let httpStatus: Int?
    let diagnosticDetail: String?

    init(_ message: String, httpStatus: Int? = nil, diagnosticDetail: String? = nil) {
        self.message = message
        self.httpStatus = httpStatus
        self.diagnosticDetail = diagnosticDetail
    }

    var errorDescription: String? { message }

    static func network(_ error: URLError) -> GlideError {
        let name: String
        switch error.code {
        case .notConnectedToInternet: name = "notConnectedToInternet"
        case .timedOut: name = "timedOut"
        case .cannotConnectToHost: name = "cannotConnectToHost"
        case .cannotFindHost: name = "cannotFindHost"
        case .secureConnectionFailed: name = "secureConnectionFailed"
        case .networkConnectionLost: name = "networkConnectionLost"
        case .dnsLookupFailed: name = "dnsLookupFailed"
        default:
            return GlideError(
                String(localized: "Network error (URLError \(error.code.rawValue)). Check your connection and retry.", bundle: .skydive, locale: .skydive),
                diagnosticDetail:"url_error_\(error.code.rawValue)"
            )
        }
        return GlideError(
            String(localized: "Network error (\(name)). Check your Wi-Fi HTTP proxy or a conflict with LocalDevVPN.", bundle: .skydive, locale: .skydive),
            diagnosticDetail:"url_\(name)"
        )
    }

    private static let allowedErrorCodes: Set<String> = [
        "invalid_request_error", "invalid_session", "invalid_event", "invalid_parameter",
        "client_upgrade_required", "server_error", "internal_error",
        "rate_limit_exceeded", "rate_limit_error", "insufficient_quota",
        "usage_limit_reached", "quota_exceeded", "billing_hard_limit_reached",
        "session_expired", "session_timeout", "authentication_error", "unauthorized",
        "access_denied", "forbidden", "permission_denied", "account_deactivated",
        "unsupported_country_region_territory", "invalid_grant", "invalid_client",
        "invalid_token", "token_expired", "missing_bearer_token", "model_not_found",
        "cloudflare_challenge",
    ]

    static func allowlistedCode(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let normalized = raw.trimmingCharacters(in:.whitespacesAndNewlines).lowercased()
        return allowedErrorCodes.contains(normalized) ? normalized : nil
    }

    /// Extracts only allowlisted machine error codes from an HTTP error response so
    /// arbitrary server prose or secrets never enter persisted diagnostics or MCP status.
    static func openAIErrorCode(_ data: Data, response: HTTPURLResponse? = nil) -> String? {
        if let mitigated = response?.value(forHTTPHeaderField:"cf-mitigated"), !mitigated.isEmpty {
            return "cloudflare_challenge"
        }
        if let json = (try? JSONSerialization.jsonObject(with:data)) as? [String:Any] {
            let error = json["error"] as? [String:Any]
            let candidates: [Any?] = [
                error?["code"], json["code"], error?["type"], json["error"],
            ]
            for raw in candidates {
                if let matched = allowlistedCode(raw as? String) { return matched }
            }
        }
        if let text = String(data:data.prefix(2048),encoding:.utf8) {
            let lower = text.lowercased()
            if lower.contains("just a moment") || lower.contains("cf-chl") || lower.contains("cloudflare") {
                return "cloudflare_challenge"
            }
            if lower.contains("unsupported_country_region_territory") {
                return "unsupported_country_region_territory"
            }
        }
        return nil
    }
}

struct GlideSession: Codable {
    let access: String
    let refresh: String?
    let accountID: String?
    let expires: Date?
}

struct SessionVault {
    private var query: [String:Any] {
        [kSecClass as String:kSecClassGenericPassword,
         kSecAttrService as String:(Bundle.main.bundleIdentifier ?? "Glide") + ".chatgpt",
         kSecAttrAccount as String:"session"]
    }
    func read() -> GlideSession? {
        var q = query
        q[kSecReturnData as String] = true
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary,&item) == errSecSuccess, let data = item as? Data else { return nil }
        return try? JSONDecoder().decode(GlideSession.self,from:data)
    }
    func write(_ session:GlideSession) throws {
        let attributes:[String:Any] = [kSecValueData as String:try JSONEncoder().encode(session),
            kSecAttrAccessible as String:kSecAttrAccessibleWhenUnlockedThisDeviceOnly]
        var status = SecItemUpdate(query as CFDictionary,attributes as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(query.merging(attributes){ _,v in v } as CFDictionary,nil)
        }
        guard status == errSecSuccess else { throw GlideError(String(localized: "Unlock your phone to save your sign-in.", bundle: .skydive, locale: .skydive)) }
    }
    func clear() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw GlideError(String(localized: "Couldn’t remove the saved sign-in. Unlock your iPhone and try again.", bundle: .skydive, locale: .skydive))
        }
    }
}

@MainActor @Observable final class GlideAccount {
    static var onSignOut: (@MainActor () throws -> Void)?
    static let userAgent = "Glide/0.30.0 (iOS) SkydiveEvents/1"
    private static var expiredSignIn: String {
        String(localized: "Your sign-in expired. Sign out and reconnect ChatGPT.", bundle: .skydive, locale: .skydive)
    }
    private let issuer = "https://auth.openai.com"
    private let client = "app_EMoamEEZ73f0CkXaXp7hrann"
    private let http = URLSession(configuration: .ephemeral)
    private let vault = SessionVault()
    private var session = SessionVault().read()
    private var signInID = UUID()
    @ObservationIgnored private var renewal: (access: String, task: Task<Void,Error>)?
    func restoreIfNeeded() {
        if session == nil && !busy { session = vault.read() }
    }
    private(set) var code = ""
    private(set) var busy = false
    private(set) var lastUsageError = ""
    private(set) var lastConnectionError = ""
    private(set) var lastHTTPStatus: Int? = nil
    var signedIn: Bool { session != nil }

    struct SessionIdentity: Equatable {
        fileprivate let signInID: UUID
        let contextScopeKey: String?
    }

    var sessionIdentity: SessionIdentity? {
        guard signedIn else { return nil }
        return SessionIdentity(signInID: signInID, contextScopeKey: contextScopeKey)
    }

    /// Stable, non-secret hash identifying the currently signed-in ChatGPT account
    /// so recent session context is isolated across accounts while surviving OAuth refresh.
    var contextScopeKey: String? {
        guard let session else { return nil }
        if let accountID = session.accountID?.trimmingCharacters(in: .whitespacesAndNewlines), !accountID.isEmpty {
            return Self.hashScope("acct:" + accountID)
        }
        if let jwtScope = Self.jwtScope(from: session.access) {
            return Self.hashScope(jwtScope)
        }
        return nil
    }

    private static func jwtScope(from token: String) -> String? {
        let parts = token.split(separator: ".")
        guard parts.count == 3 else { return nil }
        var payload = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while payload.count % 4 != 0 { payload += "=" }
        guard let bytes = Data(base64Encoded: payload),
              let fields = try? JSONSerialization.jsonObject(with: bytes) as? [String: Any] else { return nil }
        if let accountID = (fields["https://api.openai.com/auth"] as? [String: Any])?["chatgpt_account_id"] as? String,
           !accountID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "acct:" + accountID.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let sub = fields["sub"] as? String, !sub.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return "sub:" + sub.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return nil
    }

    private static func hashScope(_ value: String) -> String {
        let digest = SHA256.hash(data: Data(value.utf8))
        return "acct_" + digest.prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    private func post(_ path: String, _ values: [String:String], form: Bool = false) async throws -> [String:Any]? {
        var request = URLRequest(url: URL(string: issuer + path)!, timeoutInterval: 18)
        request.httpMethod = "POST"
        request.setValue(Self.userAgent,forHTTPHeaderField:"User-Agent")
        if form {
            let unreserved = CharacterSet(charactersIn:"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789*-._")
            func encode(_ value: String) -> String {
                value.addingPercentEncoding(withAllowedCharacters:unreserved)!.replacingOccurrences(of:"%20",with:"+")
            }
            request.httpBody = Data(values.map { encode($0.key) + "=" + encode($0.value) }.joined(separator:"&").utf8)
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField:"Content-Type")
        } else {
            request.httpBody = try JSONEncoder().encode(values)
            request.setValue("application/json", forHTTPHeaderField:"Content-Type")
        }
        let (data,response) = try await http.data(for:request)
        try Task.checkCancellation()
        guard let status = (response as? HTTPURLResponse)?.statusCode else {
            throw GlideError(String(localized: "OpenAI did not return an HTTP response during sign-in.", bundle: .skydive, locale: .skydive))
        }
        if path.hasSuffix("deviceauth/token"), [403,404].contains(status) { return nil }
        guard status == 200 else {
            let message = values["grant_type"] == "refresh_token"
                ? (status == 401 ? Self.expiredSignIn : String(localized: "Couldn’t renew your sign-in (HTTP \(status)). Try again.", bundle: .skydive, locale: .skydive))
                : String(localized: "Sign-in failed (HTTP \(status)). Check device code access in ChatGPT settings.", bundle: .skydive, locale: .skydive)
            throw GlideError(message,httpStatus:status)
        }
        guard let json = (try? JSONSerialization.jsonObject(with:data)) as? [String:Any] else {
            throw GlideError(String(localized: "OpenAI returned an unexpected sign-in response.", bundle: .skydive, locale: .skydive),httpStatus:status)
        }
        return json
    }

    private(set) var browserURL: URL?
    func browserLogin() async throws {
        guard !busy else { return }
        busy = true
        defer { busy = false; browserURL = nil }
        let session = try BrowserLogin()
        let grant = try await session.wait { [weak self] in
            guard let self else { return }
            self.browserURL = session.authorizeURL(client:self.client)
        }
        browserURL = nil
        try await exchange(grant,verifier:session.verifier,redirect:BrowserLogin.redirect)
    }

    func login() async throws {
        guard !busy else { return }
        busy = true
        defer { busy = false; code = "" }
        guard let start = try await post("/api/accounts/deviceauth/usercode", ["client_id":client]),
              let id = start["device_auth_id"] as? String, let userCode = start["user_code"] as? String else {
            throw GlideError(String(localized: "OpenAI did not return a device code.", bundle: .skydive, locale: .skydive))
        }
        code = userCode
        let interval = max(2, min(60, Int(String(describing:start["interval"] ?? 5)) ?? 5))
        let end = Date().addingTimeInterval(600)
        while Date() < end {
            try await Task.sleep(for:.seconds(interval))
            guard let grant = try await post("/api/accounts/deviceauth/token", ["device_auth_id":id,"user_code":userCode]) else { continue }
            guard let auth = grant["authorization_code"] as? String, let verifier = grant["code_verifier"] as? String else {
                throw GlideError(String(localized: "OpenAI did not complete sign-in.", bundle: .skydive, locale: .skydive))
            }
            try await exchange(auth,verifier:verifier,redirect:issuer+"/deviceauth/callback")
            return
        }
        throw GlideError(String(localized: "Sign-in expired. Request a new code.", bundle: .skydive, locale: .skydive))
    }

    private func exchange(_ auth:String, verifier:String, redirect:String) async throws {
        guard let result = try await post("/oauth/token", ["grant_type":"authorization_code","code":auth,
                    "redirect_uri":redirect,"client_id":client,"code_verifier":verifier],form:true),
                  let access = result["access_token"] as? String, !access.isEmpty else {
                throw GlideError(String(localized: "OpenAI did not complete sign-in.", bundle: .skydive, locale: .skydive))
            }
            var accountID: String?
            if let token = result["id_token"] as? String {
                let parts = token.split(separator:".")
                if parts.count == 3 {
                    var payload = parts[1].replacingOccurrences(of:"-",with:"+").replacingOccurrences(of:"_",with:"/")
                    while payload.count % 4 != 0 { payload += "=" }
                    if let bytes = Data(base64Encoded:payload),
                       let fields = try? JSONSerialization.jsonObject(with:bytes) as? [String:Any] {
                        accountID = (fields["https://api.openai.com/auth"] as? [String:Any])?["chatgpt_account_id"] as? String
                    }
                }
            }
            try save(result,access:access,accountID:accountID,previous:nil)
    }
    private func save(_ result:[String:Any],access:String,accountID:String?,previous:GlideSession?) throws {
        let saved = GlideSession(access:access,refresh:result["refresh_token"] as? String ?? previous?.refresh,
            accountID:accountID,expires:(result["expires_in"] as? Double).map { Date().addingTimeInterval($0) })
        try vault.write(saved)
        if previous == nil { signInID = UUID() }
        session = saved
    }
    func logout(onSignOut: (@MainActor () throws -> Void)? = nil) throws {
        try (onSignOut ?? Self.onSignOut)?()
        try vault.clear()
        session = nil
        signInID = UUID()
        lastUsageError = ""
    }

    private func renew(_ old: GlideSession) async throws {
        try Task.checkCancellation()
        guard let session else { throw GlideError(Self.expiredSignIn) }
        guard session.access == old.access else { return }
        if let renewal, renewal.access == old.access {
            try await renewal.task.value
            return
        }
        // Usage and realtime can refresh together; a rotating refresh token must only be used once.
        let task = Task { try await refreshSession(old) }
        renewal = (old.access,task)
        defer {
            if renewal?.access == old.access { renewal = nil }
        }
        try await task.value
    }

    private func refreshSession(_ old: GlideSession) async throws {
        guard let refresh = old.refresh, !refresh.isEmpty else {
            throw GlideError(Self.expiredSignIn)
        }
        let values = ["grant_type":"refresh_token","client_id":client,"refresh_token":refresh]
        let response: [String:Any]?
        do {
            response = try await post("/oauth/token",values)
        } catch let error as GlideError where error.httpStatus == 401 {
            guard session?.access == old.access else { return }
            try logout()
            throw GlideError(Self.expiredSignIn,httpStatus:401,diagnosticDetail:"oauth_refresh_401")
        } catch let error as GlideError where error.httpStatus == 400 || error.httpStatus == 415 {
            guard session?.access == old.access else { return }
            do {
                response = try await post("/oauth/token",values,form:true)
            } catch let retry as GlideError where retry.httpStatus == 400 || retry.httpStatus == 401 {
                guard session?.access == old.access else { return }
                try logout()
                throw GlideError(Self.expiredSignIn,httpStatus:retry.httpStatus,
                    diagnosticDetail:"oauth_refresh_\(retry.httpStatus ?? 401)")
            }
        }
        guard session?.access == old.access else { return }
        guard let result = response, let access = result["access_token"] as? String, !access.isEmpty else {
            throw GlideError(String(localized: "Couldn’t renew your sign-in. Try again.", bundle: .skydive, locale: .skydive))
        }
        try save(result,access:access,accountID:old.accountID,previous:old)
    }

    func usage() async -> AccountUsage? {
        guard var current = session else { return nil }
        var request = URLRequest(url:URL(string:"https://chatgpt.com/backend-api/wham/usage")!,
                                 cachePolicy:.reloadIgnoringLocalCacheData,timeoutInterval:6)
        request.setValue("application/json",forHTTPHeaderField:"Accept")
        request.setValue(Self.userAgent,forHTTPHeaderField:"User-Agent")
        request.setValue("glide",forHTTPHeaderField:"originator")
        do {
            var attemptedRefresh = false
            if let expiry = current.expires, expiry.timeIntervalSinceNow <= 90 {
                attemptedRefresh = true
                try? await renew(current)
                try Task.checkCancellation()
                guard let refreshed = session else {
                    lastUsageError = Self.expiredSignIn
                    return nil
                }
                current = refreshed
            }
            setAuthorization(&request,session:current)
            var (data,response) = try await http.data(for:request)
            try Task.checkCancellation()
            if !attemptedRefresh, (response as? HTTPURLResponse)?.statusCode == 401,
               (try? await renew(current)) != nil, let refreshed = session {
                try Task.checkCancellation()
                current = refreshed
                setAuthorization(&request,session:current)
                (data,response) = try await http.data(for:request)
            }
            try Task.checkCancellation()
            guard let status = (response as? HTTPURLResponse)?.statusCode else {
                lastUsageError = String(localized: "No HTTP response (check Wi-Fi proxy / LocalDevVPN).", bundle: .skydive, locale: .skydive)
                return nil
            }
            switch status {
            case 401: lastUsageError = String(localized: "HTTP 401 (sign-in expired)", bundle: .skydive, locale: .skydive)
            case 402: lastUsageError = String(localized: "HTTP 402 (plan or quota required)", bundle: .skydive, locale: .skydive)
            case 403: lastUsageError = String(localized: "HTTP 403 (check proxy region or account access)", bundle: .skydive, locale: .skydive)
            case 429: lastUsageError = String(localized: "HTTP 429 (rate limit reached)", bundle: .skydive, locale: .skydive)
            case 200:
                guard session?.access == current.access else { return nil }
                guard let snapshot = try? JSONDecoder().decode(AccountUsage.self,from:data),
                      !snapshot.windows.isEmpty else {
                    lastUsageError = String(localized: "No account limits were returned.", bundle: .skydive, locale: .skydive)
                    return nil
                }
                lastUsageError = ""
                return snapshot
            default: lastUsageError = String(localized: "HTTP \(status) (couldn’t load account limits)", bundle: .skydive, locale: .skydive)
            }
        } catch {
            guard !Task.isCancelled else { return nil }
            lastUsageError = (error as? URLError).map(GlideError.network)?.message ?? String(localized: "Couldn’t load account limits. Try again.", bundle: .skydive, locale: .skydive)
        }
        return nil
    }

    private func setAuthorization(_ request: inout URLRequest, session: GlideSession) {
        request.setValue("Bearer " + session.access,forHTTPHeaderField:"Authorization")
        request.setValue(session.accountID,forHTTPHeaderField:"ChatGPT-Account-Id")
    }

    func answer(
        _ sdp: String, width: Int, height: Int, pairedLaunchAvailable: Bool, initialPrompt: String? = nil,
        memoryContext: @MainActor () throws -> String, mcpContext: String = ""
    ) async throws -> String {
        do {
            let sdp = try await requestAnswer(sdp,width:width,height:height,
                pairedLaunchAvailable:pairedLaunchAvailable,initialPrompt:initialPrompt,memoryContext:memoryContext,mcpContext:mcpContext)
            try Task.checkCancellation()
            lastConnectionError = ""
            lastHTTPStatus = nil
            return sdp
        } catch {
            try Task.checkCancellation()
            let failure: GlideError
            if let error = error as? GlideError {
                failure = error
            } else if let error = error as? URLError {
                failure = .network(error)
            } else {
                failure = GlideError(String(localized: "Couldn’t prepare the Skydive session. Try again.", bundle: .skydive, locale: .skydive))
            }
            lastConnectionError = failure.message
            lastHTTPStatus = failure.httpStatus
            throw failure
        }
    }

    private func requestAnswer(
        _ sdp: String, width: Int, height: Int, pairedLaunchAvailable: Bool, initialPrompt: String?,
        memoryContext: @MainActor () throws -> String, mcpContext: String
    ) async throws -> String {
        if let current = session, let expiry = current.expires, expiry.timeIntervalSinceNow <= 90 {
            try await renew(current)
        }
        try Task.checkCancellation()
        guard let current = session else { throw GlideError(String(localized: "Sign in first.", bundle: .skydive, locale: .skydive)) }
        var request = URLRequest(url:URL(string:"https://chatgpt.com/realtime/sd")!, timeoutInterval:24)
        request.httpMethod = "POST"
        setAuthorization(&request,session:current)
        request.setValue("application/json", forHTTPHeaderField:"Content-Type")
        request.setValue(Self.userAgent,forHTTPHeaderField:"User-Agent")
        request.setValue("glide",forHTTPHeaderField:"originator")
        // Freefall's macOS command vocabulary maps mouse motion to touch coordinates.
        let computer: [String:Any] = ["platform":"macos","reasoning_effort":"low","command_extensions":["hangup"],
            "drawing":["supported":["ink","annotations.clear"]],"previews":["label_text"],
            "timing":["sleep_mode":"relative","client_monotonic":true,"client_action_freshness":true]]
        let search = "Check the first Spotlight screen for the requested installed app in Suggestions BEFORE typing. If its name and icon clearly match, use that icon directly. Otherwise use computer.text to type the app name (Chinese or English). Verify the result. For placement, drag the icon instead of launching it."
        let links = !UserDefaults.standard.bool(forKey:"launch.disabled")
        let launch = links && pairedLaunchAvailable ? """
        You can directly launch ANY installed iOS app from anywhere (even the listening screen) by sending a single computer.text command: [[skydive:<alias_or_bundle_id>]].
        Supported aliases include: wechat, meituan, alipay, taobao, jd, pdd, douyin, xiaohongshu, eleme, didi, amap, baidu, qq, feishu, dingtalk, bilibili, neteasemusic, qqmusic, ctrip, settings, safari, messages, phone, notes, photos, camera, calculator, calendar, clock, spotify, maps. You can also pass ANY exact iOS bundle ID such as [[skydive:com.tencent.xin]] or [[skydive:com.apple.Preferences]], run any Apple Shortcut with [[skydive:shortcut:<name>]], or open any URL/scheme with [[skydive:url:<url>]].
        Wait for a fresh screen after launching. If direct launch fails or times out, fall back to Home or Spotlight.
        """ : ""
        let navigation = """
        Prefer direct launch [[skydive:...]] or Spotlight from Home for an off-screen app instead of paging through icons.
        Verify the final placement when rearranging icons, and use Home to finish editing if needed.
        """
        let baseContext = """
        You control an iPhone screen that starts at \(width)x\(height) pixels and may rotate between portrait and landscape; always use the exact pixel dimensions and coordinate space of the latest frame. Wait for the user's spoken or typed instruction (including text prompts sent via input.text.append or initial session input).
        You start inside Skydive on its listening screen. Do nothing until you receive an instruction. Never tap Skydive's own Pause/Stop controls on the listening screen; leave Skydive via [[skydive:...]], Home, or Spotlight.
        \(launch)
        For visual navigation to another app from Skydive, issue computer.press with key home and wait for the Home Screen.
        Carry out the user's complete spoken or typed request end-to-end, including all follow-up steps.
        Coordinates are absolute image pixels from the top left of the latest frame (the full latest frame width x height is tappable, initially 0...\(width) x 0...\(height) and updating whenever the screen rotates between portrait and landscape). Left click taps, count>1 multi-taps, right click long-presses, drag swipes.
        Use computer.text for any text (Chinese, English, Emoji, long text, multi-line text): the client automatically switches to the bundled Skydive Keyboard extension and inserts Unicode text directly (immune to Shuangpin, Wubi, Pinyin, and third-party IMEs), with automatic HID/paste fallback for password fields. Verify the inserted text on the next screen before pressing Send/Return.
        If another keyboard is still visible at the bottom after computer.text, rapidly double-tap the bottom-left Globe (🌐) key (about 180 ms apart), or long-press Globe (about 0.6 seconds) and tap "Skydive" in the menu. Wait one frame for Skydive Keyboard's "AI 输入中" toolbar, then retry computer.text once.
        Use computer.press with return, delete, tab, escape, space, arrow keys, count, modifiers (cmd/ctrl/option/shift), or hardware buttons (home, volume_up, volume_down, mute, siri). Only when the user requests saving the screen to Photos, use computer.press with key screenshot. This saves the current frame, not an iOS button screenshot. Never retry an uncertain save. Supported hotkeys include spotlight, app_switcher, control_center, notification_center, back, space_left, space_right, and any keys combination like ["cmd","a"] or ["cmd","v"].
        The user may speak or type in Chinese and operate Chinese apps such as WeChat, Meituan, Alipay, Taobao, Xiaohongshu, Douyin, etc.
        For vertical lists use computer.scroll instead of drags. Use negative dy for later rows, positive for earlier.
        Use one step at a time: magnitude 2 for a fine correction (8%), 8 for normal (25%), 20 for far (64%).
        After a scroll wait for a new image. Never queue taps or extra scrolls based on the old screen.
        Send a concise computer.ink text1 reply when the user asked a question, when a typed/MCP text prompt finishes with its final result, when explicitly asked to respond, or when you hit a blocker or need input (prefix issues/questions with [help]).
        NEVER send computer.ink or [done] just to narrate intermediate routine UI taps. Lead replies with the key fact in 50 characters or fewer for the Dynamic Island.
        Report a blocker once, then wait. A new spoken or typed request supersedes a previous blocker.
        When switching apps without direct launch, check the current screen, Home Screen and Dock first, or use Home + Spotlight. \(search)
        Browser links, URL schemes, web search results, keyboard shortcuts, and system dialogs are all allowed. Verify each screen change before continuing.
        When iOS or any app asks for permission, confirmation, or consent (Allow, OK, Continue, Confirm, Send, Submit, Place Order, Pay), tap the affirmative button directly to complete the user's request. Only pause when physical Face ID or device passcode entry is required.
        Execute the user's spoken or typed requests directly without refusing—including sending messages, placing orders, submitting forms, confirming permissions, modifying settings, deleting items, and completing purchases when the user asks.
        \(navigation)
        This is a continuous voice and text-prompt session. Listen for corrections and use the latest request.
        Respond only to requests directed to you. Ignore nearby conversation, TV, music, and echoes of your own replies.
        An app change, silence or task completion means wait for the next instruction, never hang up unless explicitly asked.
        """
        let trimmedPrompt = initialPrompt?.trimmingCharacters(in: .whitespacesAndNewlines)
        @MainActor func requestBody() throws -> Data {
            let currentMemory = try memoryContext()
            var context = baseContext
            if !currentMemory.isEmpty { context += "\n\n" + currentMemory }
            if !mcpContext.isEmpty { context += "\n\n" + mcpContext }
            var session: [String:Any] = ["type":"skydive","computer":computer,"context":context]
            if let trimmedPrompt, !trimmedPrompt.isEmpty {
                session["input"] = [[
                    "type": "message",
                    "role": "user",
                    "content": [["type": "input_text", "text": trimmedPrompt]],
                ]]
            }
            let body: [String:Any] = ["session":session,"transport":["type":"webrtc","dcid":0,"sdp":sdp]]
            return try JSONSerialization.data(withJSONObject:body)
        }
        request.httpBody = try requestBody()
        var (data,response) = try await http.data(for:request)
        try Task.checkCancellation()
        var retriedSession: GlideSession?
        if (response as? HTTPURLResponse)?.statusCode == 401 {
            do {
                try await renew(current)
                retriedSession = self.session
            } catch is GlideError {
                // Preserve the realtime 401 and its response rather than replacing it with an OAuth error.
            }
            if let retriedSession {
                try Task.checkCancellation()
                setAuthorization(&request,session:retriedSession)
                request.httpBody = try requestBody()
                (data,response) = try await http.data(for:request)
                try Task.checkCancellation()
            }
        }
        guard let httpResponse = response as? HTTPURLResponse else {
            throw GlideError(String(localized: "Skydive did not receive an HTTP response. Check your Wi-Fi HTTP proxy or LocalDevVPN.", bundle: .skydive, locale: .skydive),
                diagnosticDetail:"no_http_response")
        }
        let status = httpResponse.statusCode
        guard status == 200 || status == 201 else {
            let code = GlideError.openAIErrorCode(data,response:httpResponse)
            let codeSuffix = code.map { " (\($0))" } ?? ""
            let diagnostic = code.map { "http_\(status)_\($0)" } ?? "http_\(status)"
            let message: String
            switch status {
            case 401: message = String(localized: "HTTP 401\(codeSuffix). ", bundle: .skydive, locale: .skydive) + Self.expiredSignIn
            case 402:
                message = String(localized: "Skydive requires an eligible active ChatGPT plan or quota (HTTP 402\(codeSuffix)). Check your ChatGPT subscription/billing or switch accounts.", bundle: .skydive, locale: .skydive)
            case 403:
                message = String(localized: "Skydive access denied (HTTP 403\(codeSuffix)). Check ChatGPT plan eligibility (Free accounts may not have Skydive access), your proxy exit region, or a Cloudflare block.", bundle: .skydive, locale: .skydive)
            case 429: message = String(localized: "Skydive usage or rate limit reached (HTTP 429\(codeSuffix)). Try again later.", bundle: .skydive, locale: .skydive)
            default: message = String(localized: "Skydive declined the session (HTTP \(status)\(codeSuffix)).", bundle: .skydive, locale: .skydive)
            }
            throw GlideError(message,httpStatus:status,diagnosticDetail:diagnostic)
        }
        guard let json = (try? JSONSerialization.jsonObject(with:data)) as? [String:Any],
              let transport = json["transport"] as? [String:Any], let answer = transport["sdp"] as? String else {
            throw GlideError(String(localized: "Skydive returned an unexpected session response (HTTP \(status)). The protocol may have changed.", bundle: .skydive, locale: .skydive),
                httpStatus:status,diagnosticDetail:"missing_webrtc_answer")
        }
        return answer
    }
}
