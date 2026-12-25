import Foundation
import Security

struct GlideError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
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
        guard status == errSecSuccess else { throw GlideError("Unlock your phone to save your sign-in.") }
    }
    func clear() throws {
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw GlideError("Couldn’t remove the saved sign-in. Unlock your iPhone and try again.")
        }
    }
}

@MainActor @Observable final class GlideAccount {
    private let issuer = "https://auth.openai.com"
    private let client = "app_EMoamEEZ73f0CkXaXp7hrann"
    private let http = URLSession(configuration: .ephemeral)
    private let vault = SessionVault()
    private var session = SessionVault().read()
    func restoreIfNeeded() {
        if session == nil && !busy { session = vault.read() }
    }
    private(set) var code = ""
    private(set) var busy = false
    var signedIn: Bool { session != nil }

    private func post(_ path: String, _ values: [String:String], form: Bool = false) async throws -> [String:Any]? {
        var request = URLRequest(url: URL(string: issuer + path)!, timeoutInterval: 18)
        request.httpMethod = "POST"
        if form {
            var parts = URLComponents()
            parts.queryItems = values.map { URLQueryItem(name:$0.key,value:$0.value) }
            request.httpBody = parts.percentEncodedQuery?.replacingOccurrences(of:"+",with:"%2B").data(using:.utf8)
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField:"Content-Type")
        } else {
            request.httpBody = try JSONEncoder().encode(values)
            request.setValue("application/json", forHTTPHeaderField:"Content-Type")
        }
        let (data,response) = try await http.data(for:request)
        try Task.checkCancellation()
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if path.hasSuffix("deviceauth/token"), [403,404].contains(status) { return nil }
        if values["grant_type"] == "refresh_token", [400,401].contains(status) {
            try logout()
            throw GlideError("Your sign-in expired. Connect ChatGPT again.")
        }
        guard status == 200, let json = try JSONSerialization.jsonObject(with:data) as? [String:Any] else {
            throw GlideError("Sign-in failed (HTTP \(status)). Check device code access in ChatGPT settings.")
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
            throw GlideError("OpenAI did not return a device code.")
        }
        code = userCode
        let interval = max(2, min(60, Int(String(describing:start["interval"] ?? 5)) ?? 5))
        let end = Date().addingTimeInterval(600)
        while Date() < end {
            try await Task.sleep(for:.seconds(interval))
            guard let grant = try await post("/api/accounts/deviceauth/token", ["device_auth_id":id,"user_code":userCode]) else { continue }
            guard let auth = grant["authorization_code"] as? String, let verifier = grant["code_verifier"] as? String else {
                throw GlideError("OpenAI did not complete sign-in.")
            }
            try await exchange(auth,verifier:verifier,redirect:issuer+"/deviceauth/callback")
            return
        }
        throw GlideError("Sign-in expired. Request a new code.")
    }

    private func exchange(_ auth:String, verifier:String, redirect:String) async throws {
        guard let result = try await post("/oauth/token", ["grant_type":"authorization_code","code":auth,
                    "redirect_uri":redirect,"client_id":client,"code_verifier":verifier],form:true),
                  let access = result["access_token"] as? String, !access.isEmpty else {
                throw GlideError("OpenAI did not complete sign-in.")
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
        session = saved
    }
    func logout() throws {
        try vault.clear()
        session = nil
    }
    private func renew(_ old: GlideSession) async throws {
        guard let refresh = old.refresh, !refresh.isEmpty else {
            try logout()
            throw GlideError("Your sign-in expired. Connect ChatGPT again.")
        }
        guard let result = try await post("/oauth/token",["grant_type":"refresh_token","client_id":client,"refresh_token":refresh]),
              let access = result["access_token"] as? String, !access.isEmpty,
              self.session?.access == old.access else { throw GlideError("Couldn’t renew your sign-in. Try again.") }
        try save(result,access:access,accountID:old.accountID,previous:old)
    }
    func usage() async -> AccountUsage? {
        guard let current = session else { return nil }
        var request = URLRequest(url:URL(string:"https://chatgpt.com/backend-api/wham/usage")!,
                                 cachePolicy:.reloadIgnoringLocalCacheData,timeoutInterval:6)
        request.setValue("Bearer " + current.access,forHTTPHeaderField:"Authorization")
        request.setValue(current.accountID,forHTTPHeaderField:"ChatGPT-Account-Id")
        request.setValue("application/json",forHTTPHeaderField:"Accept")
        guard let (data,response) = try? await http.data(for:request),
              (response as? HTTPURLResponse)?.statusCode == 200, !Task.isCancelled,
              session?.access == current.access,
              let snapshot = try? JSONDecoder().decode(AccountUsage.self,from:data),
              !snapshot.windows.isEmpty else { return nil }
        return snapshot
    }

    func answer(_ sdp: String, width: Int, height: Int, pairedLaunchAvailable: Bool, initialPrompt: String? = nil) async throws -> String {
        if let current = session, let expiry = current.expires, expiry.timeIntervalSinceNow < 90 {
            try await renew(current)
        }
        guard let current = session else { throw GlideError("Sign in first.") }
        var request = URLRequest(url:URL(string:"https://chatgpt.com/realtime/sd")!, timeoutInterval:24)
        request.httpMethod = "POST"
        request.setValue("Bearer " + current.access, forHTTPHeaderField:"Authorization")
        request.setValue(current.accountID, forHTTPHeaderField:"ChatGPT-Account-Id")
        request.setValue("application/json", forHTTPHeaderField:"Content-Type")
        request.setValue("Glide/0.30.0 (iOS) SkydiveEvents/1",forHTTPHeaderField:"User-Agent")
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
        var session: [String:Any] = ["type":"skydive","computer":computer,"context":"""
        You control an iPhone screen that starts at \(width)x\(height) pixels and may rotate to landscape; always use the coordinate space of the latest frame. Wait for the user's spoken or typed instruction (including text prompts sent via input.text.append or initial session input).
        You start inside Skydive on its listening screen. Do nothing until you receive an instruction. Never tap Skydive's own Pause/Stop controls on the listening screen; leave Skydive via [[skydive:...]], Home, or Spotlight.
        \(launch)
        For visual navigation to another app from Skydive, issue computer.press with key home and wait for the Home Screen.
        Carry out the user's complete spoken or typed request end-to-end, including all follow-up steps.
        Coordinates are absolute image pixels from the top left (full screen 0...\(width) x 0...\(height) is tappable). Left click taps, count>1 multi-taps, right click long-presses, drag swipes.
        Use computer.text for any text (Chinese, English, Emoji, long text, multi-line text): the client automatically switches to the bundled Skydive Keyboard extension and inserts Unicode text directly (immune to Shuangpin, Wubi, Pinyin, and third-party IMEs), with automatic HID/paste fallback for password fields. Verify the inserted text on the next screen before pressing Send/Return.
        If computer.text leaves a text field unchanged (or another IME is still visible instead of Skydive Keyboard), NEVER give up immediately: long-press (right-click) the bottom-left Globe (🌐) key on the on-screen keyboard, tap "Skydive" in the switcher menu, wait one frame for the "Skydive 键盘 · 已连接" bar, and retry computer.text once.
        Use computer.press with return, delete, tab, escape, space, arrow keys, count, modifiers (cmd/ctrl/option/shift), or hardware buttons (home, volume_up, volume_down, mute, siri). Supported hotkeys include spotlight, app_switcher, control_center, notification_center, back, space_left, space_right, and any keys combination like ["cmd","a"] or ["cmd","v"].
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
        """]
        if let trimmed = initialPrompt?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
            session["input"] = [[
                "type": "message",
                "role": "user",
                "content": [["type": "input_text", "text": trimmed]],
            ]]
        }
        let body: [String:Any] = ["session":session,"transport":["type":"webrtc","dcid":0,"sdp":sdp]]
        request.httpBody = try JSONSerialization.data(withJSONObject:body)
        var (data,response) = try await http.data(for:request)
        try Task.checkCancellation()
        if (response as? HTTPURLResponse)?.statusCode == 401 {
            try await renew(current)
            guard let renewed = self.session else { throw GlideError("Sign in again.") }
            request.setValue("Bearer " + renewed.access,forHTTPHeaderField:"Authorization")
            (data,response) = try await http.data(for:request)
            try Task.checkCancellation()
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 || status == 201,
              let json = try JSONSerialization.jsonObject(with:data) as? [String:Any],
              let transport = json["transport"] as? [String:Any], let answer = transport["sdp"] as? String else {
            throw GlideError("Skydive declined the session (HTTP \(status)). Check access and usage limits. The unofficial protocol may have changed.")
        }
        return answer
    }
}
