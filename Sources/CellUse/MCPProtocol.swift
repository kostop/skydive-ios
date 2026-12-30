import Foundation

/// Pure-Foundation Streamable HTTP + JSON-RPC 2.0 MCP server protocol layer
/// (MCP `2025-03-26`). Kept UIKit/Network-free so Linux and macOS `swift test`
/// exercise framing, Bearer auth, and tool dispatch directly.
public enum MCPProtocol {
    public static let protocolVersion = "2025-03-26"
    public static let defaultPort: UInt16 = 47892
    public static let maxRequestBytes = 1024 * 1024
    public static let maxHeaderBytes = 16 * 1024
}

public struct MCPHTTPRequest: Sendable, Equatable {
    public let method: String
    public let path: String
    public let headers: [String: String]
    public let body: Data

    public init(method: String, path: String, headers: [String: String], body: Data) {
        self.method = method
        self.path = path
        self.headers = headers
        self.body = body
    }

    public func header(_ lowercasedName: String) -> String? {
        headers[lowercasedName.lowercased()]
    }
}

public enum MCPHTTPParseResult: Sendable, Equatable {
    case incomplete
    case request(MCPHTTPRequest)
    case error(status: Int, reason: String)
}

public enum MCPHTTPParser {
    private static let headerTerminator = Data([0x0D, 0x0A, 0x0D, 0x0A])

    /// Parses one HTTP/1.1 request from a buffered TCP byte stream.
    public static func parse(_ buffer: Data) -> MCPHTTPParseResult {
        guard let range = buffer.range(of: headerTerminator) else {
            if buffer.count > MCPProtocol.maxHeaderBytes {
                return .error(status: 431, reason: "Request Header Fields Too Large")
            }
            return .incomplete
        }
        let headerData = buffer.subdata(in: buffer.startIndex..<range.lowerBound)
        guard headerData.count <= MCPProtocol.maxHeaderBytes else {
            return .error(status: 431, reason: "Request Header Fields Too Large")
        }
        guard let headerText = String(data: headerData, encoding: .utf8) else {
            return .error(status: 400, reason: "Invalid UTF-8 headers")
        }
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            return .error(status: 400, reason: "Missing request line")
        }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2 else {
            return .error(status: 400, reason: "Malformed request line")
        }
        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])
        let path = rawTarget.split(separator: "?", maxSplits: 1).first.map(String.init) ?? rawTarget

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard !line.isEmpty else { continue }
            guard let colon = line.firstIndex(of: ":") else {
                return .error(status: 400, reason: "Malformed header line")
            }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if !key.isEmpty {
                headers[key] = value
            }
        }

        if let te = headers["transfer-encoding"], te.lowercased().contains("chunked") {
            return .error(status: 501, reason: "Chunked transfer encoding not supported")
        }

        let contentLength: Int
        if let rawLen = headers["content-length"] {
            guard let parsed = Int(rawLen), parsed >= 0 else {
                return .error(status: 400, reason: "Invalid Content-Length")
            }
            guard parsed <= MCPProtocol.maxRequestBytes else {
                return .error(status: 413, reason: "Payload Too Large")
            }
            contentLength = parsed
        } else {
            contentLength = 0
        }

        let bodyStart = range.upperBound
        let availableBody = buffer.count - buffer.distance(from: buffer.startIndex, to: bodyStart)
        guard availableBody >= contentLength else {
            return .incomplete
        }
        let bodyEnd = buffer.index(bodyStart, offsetBy: contentLength)
        let body = buffer.subdata(in: bodyStart..<bodyEnd)
        return .request(MCPHTTPRequest(method: method, path: path, headers: headers, body: body))
    }
}

public struct MCPHTTPResponse: Sendable, Equatable {
    public let status: Int
    public let reason: String
    public let headers: [String: String]
    public let body: Data

    public init(status: Int, reason: String, headers: [String: String] = [:], body: Data = Data()) {
        self.status = status
        self.reason = reason
        self.headers = headers
        self.body = body
    }

    public static func json(_ object: Any, status: Int = 200, reason: String = "OK", extraHeaders: [String: String] = [:]) -> MCPHTTPResponse {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
        var headers = extraHeaders
        headers["Content-Type"] = "application/json; charset=utf-8"
        return MCPHTTPResponse(status: status, reason: reason, headers: headers, body: data)
    }

    public static func empty(status: Int = 202, reason: String = "Accepted", extraHeaders: [String: String] = [:]) -> MCPHTTPResponse {
        MCPHTTPResponse(status: status, reason: reason, headers: extraHeaders, body: Data())
    }

    public func serialize() -> Data {
        var headerLines = ["HTTP/1.1 \(status) \(reason)"]
        var merged = headers
        merged["Content-Length"] = "\(body.count)"
        merged["Connection"] = "close"
        merged["Cache-Control"] = "no-store"
        for key in merged.keys.sorted() {
            if let value = merged[key] {
                headerLines.append("\(key): \(value)")
            }
        }
        var out = Data((headerLines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        out.append(body)
        return out
    }
}

public enum MCPAuth {
    private static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        guard !b.isEmpty, a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<b.count {
            diff |= a[i] ^ b[i]
        }
        return diff == 0
    }

    /// Constant-time comparison of `Authorization: Bearer <token>`.
    public static func matches(authorizationHeader: String?, expectedToken: String) -> Bool {
        guard !expectedToken.isEmpty, let header = authorizationHeader else { return false }
        let parts = header.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
        guard parts.count == 2, parts[0].caseInsensitiveCompare("Bearer") == .orderedSame else {
            return false
        }
        return constantTimeEquals(String(parts[1]).trimmingCharacters(in: .whitespaces), expectedToken)
    }

    /// Authenticates an HTTP request via Bearer token, `X-Skydive-Password`, or HTTP Basic password.
    /// When `requireAuth` is false (loopback-only USB mode with password disabled), requests are allowed directly.
    public static func matches(request: MCPHTTPRequest, expectedSecret: String, requireAuth: Bool) -> Bool {
        if !requireAuth { return true }
        guard !expectedSecret.isEmpty else { return false }
        if matches(authorizationHeader: request.header("authorization"), expectedToken: expectedSecret) {
            return true
        }
        if let pwHeader = request.header("x-skydive-password"),
           constantTimeEquals(pwHeader.trimmingCharacters(in: .whitespaces), expectedSecret) {
            return true
        }
        if let auth = request.header("authorization") {
            let parts = auth.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
            if parts.count == 2,
               parts[0].caseInsensitiveCompare("Basic") == .orderedSame,
               let decoded = Data(base64Encoded: String(parts[1]).trimmingCharacters(in: .whitespaces)),
               let raw = String(data: decoded, encoding: .utf8) {
                let candidate = raw.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).last.map(String.init) ?? raw
                if constantTimeEquals(candidate, expectedSecret) {
                    return true
                }
            }
        }
        return false
    }
}

public enum MCPContent: Sendable, Equatable {
    case text(String)
    case image(base64: String, mimeType: String)

    public func jsonObject() -> [String: Any] {
        switch self {
        case let .text(text):
            return ["type": "text", "text": text]
        case let .image(base64, mimeType):
            return ["type": "image", "data": base64, "mimeType": mimeType]
        }
    }
}

/// Sendable wrapper around JSON-encoded tool arguments so Swift 6 strict
/// concurrency never passes non-Sendable `[String: Any]` across async boundaries.
public struct MCPArguments: Sendable, Equatable {
    public let rawJSON: Data

    public init(rawJSON: Data = Data("{}".utf8)) {
        self.rawJSON = rawJSON
    }

    private func dictionary() -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: rawJSON) as? [String: Any]) ?? [:]
    }

    public func string(_ key: String) -> String? {
        dictionary()[key] as? String
    }

    public func bool(_ key: String) -> Bool? {
        if let value = dictionary()[key] as? Bool { return value }
        if let num = dictionary()[key] as? NSNumber { return num.boolValue }
        return nil
    }

    public func double(_ key: String) -> Double? {
        if let value = dictionary()[key] as? Double { return value }
        if let value = dictionary()[key] as? Int { return Double(value) }
        if let num = dictionary()[key] as? NSNumber { return num.doubleValue }
        return nil
    }

    public func int(_ key: String) -> Int? {
        if let value = dictionary()[key] as? Int { return value }
        if let value = dictionary()[key] as? Double { return Int(value) }
        if let num = dictionary()[key] as? NSNumber { return num.intValue }
        return nil
    }

    public func stringArray(_ key: String) -> [String]? {
        if let list = dictionary()[key] as? [String] { return list }
        if let raw = dictionary()[key] as? [Any] {
            let strings = raw.compactMap { $0 as? String }
            return strings.count == raw.count ? strings : nil
        }
        return nil
    }
}

/// Orientation-aware coordinate & directional-swipe normalization for WDA-free
/// direct HID control tools. Pure Foundation so Linux & macOS unit tests cover
/// every space (`auto`, `normalized`, `screenshot`, `native`) and boundary.
public enum MCPDirectCoordinates {
    public enum Space: String, Sendable, Equatable {
        case auto
        case normalized
        case screenshot
        case native
    }

    private static let maxNormalized = 0.9999

    private static func clampNormalized(_ value: Double) -> Double {
        min(max(value, 0), maxNormalized)
    }

    public static func normalize(
        x: Double,
        y: Double,
        space: Space = .auto,
        screenshotWidth: Int,
        screenshotHeight: Int,
        nativeWidth: Int,
        nativeHeight: Int,
        imageWidth: Int? = nil,
        imageHeight: Int? = nil
    ) -> (x: Double, y: Double)? {
        guard x.isFinite, y.isFinite, x >= 0, y >= 0,
              screenshotWidth > 0, screenshotHeight > 0,
              nativeWidth > 0, nativeHeight > 0 else {
            return nil
        }
        if space != .normalized, let imgW = imageWidth, let imgH = imageHeight {
            guard imgW > 0, imgH > 0, x <= Double(imgW), y <= Double(imgH) else { return nil }
            return (clampNormalized(x / Double(imgW)), clampNormalized(y / Double(imgH)))
        }
        switch space {
        case .normalized:
            guard x <= 1.0, y <= 1.0 else { return nil }
            return (clampNormalized(x), clampNormalized(y))
        case .native:
            guard x <= Double(nativeWidth), y <= Double(nativeHeight) else { return nil }
            return (clampNormalized(x / Double(nativeWidth)), clampNormalized(y / Double(nativeHeight)))
        case .screenshot:
            guard x <= Double(screenshotWidth), y <= Double(screenshotHeight) else { return nil }
            return (clampNormalized(x / Double(screenshotWidth)), clampNormalized(y / Double(screenshotHeight)))
        case .auto:
            if x <= 1.0 && y <= 1.0 {
                return (clampNormalized(x), clampNormalized(y))
            }
            if x <= Double(screenshotWidth) && y <= Double(screenshotHeight) {
                return (clampNormalized(x / Double(screenshotWidth)), clampNormalized(y / Double(screenshotHeight)))
            }
            if x <= Double(nativeWidth) && y <= Double(nativeHeight) {
                return (clampNormalized(x / Double(nativeWidth)), clampNormalized(y / Double(nativeHeight)))
            }
            return nil
        }
    }

    /// Maps a finger swipe direction (`up`, `down`, `left`, `right`) and optional
    /// distance (`small`, `medium`, `large`) into normalized `[0, 1)` endpoints.
    public static func directionalSwipe(
        direction: String,
        distance: String? = nil
    ) -> (fromX: Double, fromY: Double, toX: Double, toY: Double)? {
        let span: Double
        switch (distance ?? "medium").trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "small", "short", "fine": span = 0.18
        case "medium", "normal", "": span = 0.45
        case "large", "long", "big": span = 0.68
        default: return nil
        }
        let half = span / 2.0
        switch direction.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "up":
            return (0.5, 0.5 + half, 0.5, 0.5 - half)
        case "down":
            return (0.5, 0.5 - half, 0.5, 0.5 + half)
        case "left":
            return (0.5 + half, 0.5, 0.5 - half, 0.5)
        case "right":
            return (0.5 - half, 0.5, 0.5 + half, 0.5)
        default:
            return nil
        }
    }
}

public struct MCPToolResult: Sendable, Equatable {
    public let content: [MCPContent]
    public let isError: Bool

    public init(content: [MCPContent], isError: Bool = false) {
        self.content = content
        self.isError = isError
    }

    public static func text(_ value: String, isError: Bool = false) -> MCPToolResult {
        MCPToolResult(content: [.text(value)], isError: isError)
    }

    public func jsonObject() -> [String: Any] {
        [
            "content": content.map { $0.jsonObject() },
            "isError": isError,
        ]
    }
}

/// Pure JSON-RPC 2.0 MCP router with the complete Skydive tool catalog.
public enum MCPRouter {
    public static let serverInstructions = """
    You are connected to Skydive running directly on an iPhone (iOS 27).
    Skydive supports two modes:
    1. Autonomous OpenAI mode: call skydive_send_prompt(prompt=...) to send high-level Chinese or English tasks to Skydive's live vision/control agent, and skydive_start_session() / skydive_stop_session() / skydive_pause() / skydive_resume() / skydive_get_replies() to manage it.
    2. WDA-free direct HID control mode (NO OpenAI session or ChatGPT login required): call skydive_direct_connect(), skydive_screenshot(auto_connect=true), skydive_tap(), skydive_swipe(), skydive_type(), skydive_press_key(), skydive_press_button(), skydive_launch_app(), skydive_system_screenshot(), and skydive_direct_disconnect(). All touch coordinates automatically adapt to portrait and landscape orientation, and skydive_type() types Chinese/Unicode via the bundled SkydiveKeyboard extension.
    """

    public static func toolDefinitions() -> [[String: Any]] {
        [
            [
                "name": "skydive_send_prompt",
                "description": "Send a natural-language task or follow-up prompt (Chinese or English) directly to Skydive on the iPhone via OpenAI's WebRTC text channel (input.text.append / session.input). Automatically starts the session if needed, waits for execution/replies to settle, and returns the collected replies and optional screenshot.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "prompt": [
                            "type": "string",
                            "description": "The instruction to send to Skydive (e.g. 'Open Settings and tell me the Wi-Fi name' or '打开微信给文件传输助手发你好').",
                        ],
                        "wait_seconds": [
                            "type": "number",
                            "description": "Max seconds to wait for Skydive to execute actions and reply (0 = return immediately after input.accepted). Default 30, max 150.",
                            "default": 30,
                        ],
                        "wait_for_reply": [
                            "type": "boolean",
                            "description": "Set false to return immediately after Skydive accepts the prompt without waiting for completion. Default true.",
                            "default": true,
                        ],
                        "timeout_seconds": [
                            "type": "number",
                            "description": "Alias for wait_seconds (0..150).",
                        ],
                        "auto_start": [
                            "type": "boolean",
                            "description": "Automatically connect the phone and start a Skydive live session if none is active. Default true.",
                            "default": true,
                        ],
                        "new_conversation": [
                            "type": "boolean",
                            "description": "Stop the current live session if needed and start a fresh session window before sending this prompt, even if auto_start is false. Default false.",
                            "default": false,
                        ],
                        "mute_mic": [
                            "type": "boolean",
                            "description": "Keep the iPhone microphone muted when auto-starting a text-driven session so room noise does not interfere. Default true.",
                            "default": true,
                        ],
                        "include_screenshot": [
                            "type": "boolean",
                            "description": "Include the latest JPEG screenshot (portrait or landscape) in the tool result for visual verification. Default false.",
                            "default": false,
                        ],
                    ],
                    "required": ["prompt"],
                ],
            ],
            [
                "name": "skydive_set_switch",
                "description": "Directly turn Skydive's live phone-control switch ON or OFF over MCP without touching WDA. When using the USB bridge, turning ON also wakes/launches the Skydive app if asleep; turning OFF stops the live session and releases phone control (optionally closing the app when close_app=true).",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "enabled": [
                            "type": "boolean",
                            "description": "true to turn Skydive live phone control ON; false to turn it OFF and sleep.",
                        ],
                        "mute_mic": [
                            "type": "boolean",
                            "description": "When enabled=true, keep microphone muted for text/MCP prompts. Default true.",
                            "default": true,
                        ],
                        "initial_prompt": [
                            "type": "string",
                            "description": "Optional initial instruction to execute immediately when turning ON.",
                        ],
                        "close_app": [
                            "type": "boolean",
                            "description": "When enabled=false in USB bridge mode, also terminate the Skydive app process after stopping the session. Default false.",
                            "default": false,
                        ],
                    ],
                    "required": ["enabled"],
                ],
            ],
            [
                "name": "skydive_set_settings",
                "description": "Directly toggle Skydive runtime switches over MCP (microphone mute state and unified idle auto-sleep timeout).",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "mic_muted": [
                            "type": "boolean",
                            "description": "Mute (true) or unmute (false) Skydive's microphone during an active session.",
                        ],
                        "idle_sleep_seconds": [
                            "type": "number",
                            "description": "Auto-sleep timeout in seconds when no voice, MCP, or keyboard input occurs (0 disables auto-sleep; otherwise clamped to 60..3600, default 300).",
                        ],
                    ],
                ],
            ],
            [
                "name": "skydive_status",
                "description": "Inspect Skydive's live session status, phone control readiness, SkydiveKeyboard loopback connection, microphone mute state, action counters, and latest reply/status note.",
                "inputSchema": [
                    "type": "object",
                    "properties": [:] as [String: Any],
                ],
            ],
            [
                "name": "skydive_start_session",
                "description": "Connect phone control and start a Skydive live WebRTC session (with optional initial prompt and muted microphone for text/MCP control).",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "mute_mic": [
                            "type": "boolean",
                            "description": "Keep microphone muted while keeping the background audio session alive for MCP text prompts. Default true.",
                            "default": true,
                        ],
                        "initial_prompt": [
                            "type": "string",
                            "description": "Optional initial text instruction included in the session offer.",
                        ],
                        "new_conversation": [
                            "type": "boolean",
                            "description": "Stop the current live session if needed and start in a fresh session window. Default false.",
                            "default": false,
                        ],
                    ],
                ],
            ],
            [
                "name": "skydive_stop_session",
                "description": "Stop the active Skydive live session and release phone control.",
                "inputSchema": [
                    "type": "object",
                    "properties": [:] as [String: Any],
                ],
            ],
            [
                "name": "skydive_pause",
                "description": "Pause screen sharing and voice/action execution without ending the Skydive session.",
                "inputSchema": [
                    "type": "object",
                    "properties": [:] as [String: Any],
                ],
            ],
            [
                "name": "skydive_resume",
                "description": "Resume a paused Skydive session.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "mute_mic": [
                            "type": "boolean",
                            "description": "Optional override to keep the microphone muted or unmuted when resuming.",
                        ],
                    ],
                ],
            ],
            [
                "name": "skydive_get_replies",
                "description": "Read recent replies stored in Skydive's local reply inbox.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "limit": [
                            "type": "integer",
                            "description": "Maximum number of recent replies to return (1..30). Default 10.",
                            "default": 10,
                        ],
                    ],
                ],
            ],
            [
                "name": "skydive_system_screenshot",
                "description": "Save a fresh frame from an active live or direct control session to Photos as a PNG. Requires add-only Photos permission. Returns after Photos confirms the write; does not trigger the iOS screenshot preview.",
                "inputSchema": [
                    "type": "object",
                    "properties": [String: Any](),
                    "additionalProperties": false,
                ],
            ],
            [
                "name": "skydive_screenshot",
                "description": "Capture and return the latest iPhone screen frame as a JPEG image (portrait or landscape, matching current orientation). Works in both OpenAI live mode and WDA-free direct control mode.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "max_width": [
                            "type": "integer",
                            "description": "Optional maximum output width in pixels (360..1920). When omitted, scales the shorter edge to at most 720 px (e.g., 720x1565 portrait, 1565x720 landscape).",
                        ],
                        "quality": [
                            "type": "number",
                            "description": "JPEG compression quality (0.3..0.95). Default 0.75.",
                            "default": 0.75,
                        ],
                        "auto_connect": [
                            "type": "boolean",
                            "description": "When true and no screen stream is active yet, automatically connect WDA-free direct phone control (without OpenAI) before capturing. Default false.",
                            "default": false,
                        ],
                    ],
                ],
            ],
            [
                "name": "skydive_direct_connect",
                "description": "Connect WDA-free direct screen + IndigoHID phone control WITHOUT starting an OpenAI session or requiring ChatGPT sign-in. Starts a silent background keepalive and SkydiveKeyboard bridge so direct actions work across apps.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "include_screenshot": [
                            "type": "boolean",
                            "description": "Include an initial JPEG screenshot once connected. Default false.",
                            "default": false,
                        ],
                    ],
                ],
            ],
            [
                "name": "skydive_direct_disconnect",
                "description": "Disconnect WDA-free direct control mode, stop its silent background keepalive, and release phone control (also stops an active OpenAI session if running).",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "close_app": [
                            "type": "boolean",
                            "description": "In USB bridge mode, also terminate the Skydive app process after disconnecting. Default false.",
                            "default": false,
                        ],
                    ],
                ],
            ],
            [
                "name": "skydive_tap",
                "description": "Directly tap, multi-tap, or long-press at (x, y) via IndigoHID without OpenAI. Automatically adapts to portrait and landscape orientation.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "x": [
                            "type": "number",
                            "description": "Horizontal coordinate: normalized [0..1], or pixel X in screenshot/native space.",
                        ],
                        "y": [
                            "type": "number",
                            "description": "Vertical coordinate: normalized [0..1], or pixel Y in screenshot/native space.",
                        ],
                        "count": [
                            "type": "integer",
                            "description": "Tap count (1..5, default 1). Ignored when duration is set for long press.",
                            "default": 1,
                        ],
                        "duration": [
                            "type": "number",
                            "description": "Optional hold duration in seconds (0.05..5.0) to perform a long press instead of a tap.",
                        ],
                        "space": [
                            "type": "string",
                            "enum": ["auto", "normalized", "screenshot", "native"],
                            "description": "Coordinate space: 'auto' (<=1 normalized, else default screenshot pixels, else native pixels), 'normalized', 'screenshot', or 'native'. Default 'auto'.",
                            "default": "auto",
                        ],
                        "image_width": [
                            "type": "integer",
                            "description": "Optional reference screenshot width in pixels when passing custom-scaled pixel coordinates.",
                        ],
                        "image_height": [
                            "type": "integer",
                            "description": "Optional reference screenshot height in pixels when passing custom-scaled pixel coordinates.",
                        ],
                        "auto_connect": [
                            "type": "boolean",
                            "description": "Automatically connect WDA-free direct control if not connected yet. Default true.",
                            "default": true,
                        ],
                        "include_screenshot": [
                            "type": "boolean",
                            "description": "Include a post-action JPEG screenshot after wait_after_ms. Default false.",
                            "default": false,
                        ],
                        "wait_after_ms": [
                            "type": "integer",
                            "description": "Milliseconds to wait after the tap before returning or screenshotting (0..3000). Default 250.",
                            "default": 250,
                        ],
                    ],
                    "required": ["x", "y"],
                ],
            ],
            [
                "name": "skydive_swipe",
                "description": "Directly swipe or scroll via IndigoHID without OpenAI. Supply either explicit (from_x, from_y, to_x, to_y) coordinates or a finger swipe direction ('up', 'down', 'left', 'right').",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "from_x": ["type": "number", "description": "Start X coordinate (normalized [0..1] or pixels)."],
                        "from_y": ["type": "number", "description": "Start Y coordinate (normalized [0..1] or pixels)."],
                        "to_x": ["type": "number", "description": "End X coordinate (normalized [0..1] or pixels)."],
                        "to_y": ["type": "number", "description": "End Y coordinate (normalized [0..1] or pixels)."],
                        "direction": [
                            "type": "string",
                            "enum": ["up", "down", "left", "right"],
                            "description": "Finger swipe direction ('up' swipes finger upward to scroll content down; 'down' swipes finger downward to scroll content up; 'left' / 'right' swipe horizontally).",
                        ],
                        "distance": [
                            "type": "string",
                            "enum": ["small", "medium", "large"],
                            "description": "Swipe span when using direction ('small', 'medium', 'large'). Default 'medium'.",
                            "default": "medium",
                        ],
                        "duration": [
                            "type": "number",
                            "description": "Swipe duration in seconds (0.05..5.0). Default 0.30.",
                            "default": 0.30,
                        ],
                        "space": [
                            "type": "string",
                            "enum": ["auto", "normalized", "screenshot", "native"],
                            "description": "Coordinate space for explicit coordinates. Default 'auto'.",
                            "default": "auto",
                        ],
                        "image_width": ["type": "integer", "description": "Optional reference screenshot width in pixels."],
                        "image_height": ["type": "integer", "description": "Optional reference screenshot height in pixels."],
                        "auto_connect": ["type": "boolean", "description": "Automatically connect direct control if needed. Default true.", "default": true],
                        "include_screenshot": ["type": "boolean", "description": "Include a post-swipe JPEG screenshot. Default false.", "default": false],
                        "wait_after_ms": ["type": "integer", "description": "Milliseconds to wait after swipe (0..3000). Default 350.", "default": 350],
                    ],
                ],
            ],
            [
                "name": "skydive_type",
                "description": "Directly type any Unicode / Chinese / English text into the focused iOS text field without OpenAI, using the bundled SkydiveKeyboard extension (with automatic keyboard switching and HID/clipboard fallback).",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "text": [
                            "type": "string",
                            "description": "Non-empty Unicode text to insert (up to 32768 UTF-8 bytes).",
                        ],
                        "submit": [
                            "type": "boolean",
                            "description": "Press Return/Enter after inserting the text. Default false.",
                            "default": false,
                        ],
                        "auto_connect": ["type": "boolean", "description": "Automatically connect direct control if needed. Default true.", "default": true],
                        "include_screenshot": ["type": "boolean", "description": "Include a post-type JPEG screenshot. Default false.", "default": false],
                        "wait_after_ms": ["type": "integer", "description": "Milliseconds to wait after typing (0..3000). Default 250.", "default": 250],
                    ],
                    "required": ["text"],
                ],
            ],
            [
                "name": "skydive_press_key",
                "description": "Directly press a HID keyboard key or modifier shortcut without OpenAI (e.g. 'enter', 'backspace', 'tab', 'escape', 'space', 'up', 'down', 'left', 'right', or a single ASCII character with modifiers such as ['cmd'] + 'a'/'c'/'v').",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "key": [
                            "type": "string",
                            "description": "Key name ('enter', 'return', 'backspace', 'delete', 'escape', 'space', 'tab', 'up', 'down', 'left', 'right') or single printable ASCII character.",
                        ],
                        "modifiers": [
                            "type": "array",
                            "items": ["type": "string"],
                            "description": "Optional modifier keys: 'cmd', 'ctrl', 'option', 'shift'.",
                        ],
                        "count": [
                            "type": "integer",
                            "description": "Repeat count (1..50). Default 1.",
                            "default": 1,
                        ],
                        "auto_connect": ["type": "boolean", "description": "Automatically connect direct control if needed. Default true.", "default": true],
                        "include_screenshot": ["type": "boolean", "description": "Include a post-key JPEG screenshot. Default false.", "default": false],
                        "wait_after_ms": ["type": "integer", "description": "Milliseconds to wait after key press (0..3000). Default 200.", "default": 200],
                    ],
                    "required": ["key"],
                ],
            ],
            [
                "name": "skydive_press_button",
                "description": "Press an iOS hardware button, request a system screenshot or perform a navigation gesture without OpenAI.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "button": [
                            "type": "string",
                            "enum": ["home", "volume_up", "volume_down", "mute", "siri", "screenshot", "spotlight", "app_switcher", "control_center", "notification_center", "back"],
                            "description": "Hardware button ('home', 'volume_up', 'volume_down', 'mute', 'siri'), 'screenshot' (save the current frame to Photos) or system gesture ('spotlight', 'app_switcher', 'control_center', 'notification_center', 'back').",
                        ],
                        "auto_connect": ["type": "boolean", "description": "Automatically connect direct control if needed. Default true.", "default": true],
                        "include_screenshot": ["type": "boolean", "description": "Include a post-button JPEG screenshot. Default false.", "default": false],
                        "wait_after_ms": ["type": "integer", "description": "Milliseconds to wait after button press (0..3000). Default 350.", "default": 350],
                    ],
                    "required": ["button"],
                ],
            ],
            [
                "name": "skydive_launch_app",
                "description": "Directly launch any installed iOS app by bundle ID (e.g. 'com.tencent.xin', 'com.miHoYo.Yuanshen'), alias (e.g. 'wechat', 'settings', 'meituan', 'genshin'), Shortcut ('shortcut:<name>'), or URL ('url:<scheme>://...') without OpenAI or WDA.",
                "inputSchema": [
                    "type": "object",
                    "properties": [
                        "target": [
                            "type": "string",
                            "description": "Bundle ID, known alias, 'shortcut:<name>', or 'url:<url>'.",
                        ],
                        "auto_connect": ["type": "boolean", "description": "Automatically connect direct control if needed. Default true.", "default": true],
                        "include_screenshot": ["type": "boolean", "description": "Include a post-launch JPEG screenshot. Default false.", "default": false],
                        "wait_after_ms": ["type": "integer", "description": "Milliseconds to wait after launch (0..3000). Default 600.", "default": 600],
                    ],
                    "required": ["target"],
                ],
            ],
        ]
    }

    /// Handles one HTTP request directed to the Skydive MCP server.
    public static func handleHTTP(
        _ request: MCPHTTPRequest,
        expectedToken: String,
        requireAuth: Bool = true,
        sessionID: String,
        serverVersion: String = "0.30.0",
        callTool: @Sendable (String, MCPArguments) async -> MCPToolResult
    ) async -> MCPHTTPResponse {
        if request.path == "/healthz" {
            guard request.method == "GET" else {
                return MCPHTTPResponse.json(["error": "method_not_allowed"], status: 405, reason: "Method Not Allowed")
            }
            return MCPHTTPResponse.json(["ok": true, "service": "skydive-mcp", "protocolVersion": MCPProtocol.protocolVersion])
        }

        guard request.path == "/mcp" || request.path == "/" else {
            return MCPHTTPResponse.json(["error": "not_found"], status: 404, reason: "Not Found")
        }

        guard MCPAuth.matches(request: request, expectedSecret: expectedToken, requireAuth: requireAuth) else {
            return MCPHTTPResponse.json(
                ["error": "unauthorized", "message": "Missing or invalid MCP password / Bearer token."],
                status: 401,
                reason: "Unauthorized",
                extraHeaders: ["WWW-Authenticate": "Bearer realm=\"skydive-mcp\""]
            )
        }

        if request.method == "DELETE" {
            return MCPHTTPResponse.empty(status: 204, reason: "No Content")
        }

        guard request.method == "POST" else {
            return MCPHTTPResponse.json(
                ["error": "method_not_allowed", "message": "Use POST /mcp with JSON-RPC 2.0."],
                status: 405,
                reason: "Method Not Allowed",
                extraHeaders: ["Allow": "POST, DELETE"]
            )
        }

        switch parseRPC(body: request.body, sessionID: sessionID, serverVersion: serverVersion) {
        case let .immediate(response):
            return response
        case let .toolCall(id, name, args):
            let toolResult = await callTool(name, args)
            return MCPHTTPResponse.json(
                jsonRPCResult(id: id.jsonValue, result: toolResult.jsonObject()),
                extraHeaders: ["Mcp-Session-Id": sessionID]
            )
        }
    }

    private enum MCPRequestID: Sendable {
        case string(String)
        case int(Int)
        case double(Double)
        case null

        init(_ raw: Any) {
            if let s = raw as? String {
                self = .string(s)
            } else if let i = raw as? Int {
                self = .int(i)
            } else if let d = raw as? Double {
                self = .double(d)
            } else if let n = raw as? NSNumber {
                self = .int(n.intValue)
            } else {
                self = .null
            }
        }

        var jsonValue: Any {
            switch self {
            case let .string(s): s
            case let .int(i): i
            case let .double(d): d
            case .null: NSNull()
            }
        }
    }

    private enum ParsedRPC: Sendable {
        case immediate(MCPHTTPResponse)
        case toolCall(id: MCPRequestID, name: String, arguments: MCPArguments)
    }

    private static func parseRPC(body: Data, sessionID: String, serverVersion: String) -> ParsedRPC {
        guard let rawObject = try? JSONSerialization.jsonObject(with: body),
              let rpc = rawObject as? [String: Any] else {
            return .immediate(MCPHTTPResponse.json(jsonRPCError(id: NSNull(), code: -32700, message: "Parse error"), status: 400, reason: "Bad Request"))
        }

        guard rpc["jsonrpc"] as? String == "2.0", let method = rpc["method"] as? String else {
            let id = MCPRequestID(rpc["id"] ?? NSNull())
            return .immediate(MCPHTTPResponse.json(jsonRPCError(id: id.jsonValue, code: -32600, message: "Invalid Request"), status: 400, reason: "Bad Request"))
        }

        guard let rawID = rpc["id"] else {
            return .immediate(MCPHTTPResponse.empty(status: 202, reason: "Accepted", extraHeaders: ["Mcp-Session-Id": sessionID]))
        }
        let responseID = MCPRequestID(rawID)
        let params = rpc["params"] as? [String: Any] ?? [:]

        switch method {
        case "initialize":
            let requested = params["protocolVersion"] as? String
            let negotiated = (requested == "2024-11-05" || requested == "2025-03-26") ? requested! : MCPProtocol.protocolVersion
            let result: [String: Any] = [
                "protocolVersion": negotiated,
                "capabilities": [
                    "tools": ["listChanged": false],
                ],
                "serverInfo": [
                    "name": "skydive-ios",
                    "version": serverVersion,
                ],
                "instructions": serverInstructions,
            ]
            return .immediate(MCPHTTPResponse.json(
                jsonRPCResult(id: responseID.jsonValue, result: result),
                extraHeaders: ["Mcp-Session-Id": sessionID]
            ))

        case "ping":
            return .immediate(MCPHTTPResponse.json(
                jsonRPCResult(id: responseID.jsonValue, result: [:] as [String: Any]),
                extraHeaders: ["Mcp-Session-Id": sessionID]
            ))

        case "tools/list":
            return .immediate(MCPHTTPResponse.json(
                jsonRPCResult(id: responseID.jsonValue, result: ["tools": toolDefinitions()]),
                extraHeaders: ["Mcp-Session-Id": sessionID]
            ))

        case "tools/call":
            guard let name = params["name"] as? String, !name.isEmpty else {
                return .immediate(MCPHTTPResponse.json(
                    jsonRPCError(id: responseID.jsonValue, code: -32602, message: "Missing tool name"),
                    extraHeaders: ["Mcp-Session-Id": sessionID]
                ))
            }
            let argsObject: [String: Any]
            if let rawArguments = params["arguments"] {
                guard let dict = rawArguments as? [String: Any] else {
                    return .immediate(MCPHTTPResponse.json(
                        jsonRPCError(id: responseID.jsonValue, code: -32602, message: "Invalid params: 'arguments' must be a JSON object."),
                        extraHeaders: ["Mcp-Session-Id": sessionID]
                    ))
                }
                argsObject = dict
            } else {
                argsObject = [:]
            }
            if name == "skydive_system_screenshot", !argsObject.isEmpty {
                let unexpected = argsObject.keys.sorted().joined(separator: ", ")
                return .immediate(MCPHTTPResponse.json(
                    jsonRPCError(id: responseID.jsonValue, code: -32602, message: "Invalid params: skydive_system_screenshot does not accept arguments (\(unexpected))."),
                    extraHeaders: ["Mcp-Session-Id": sessionID]
                ))
            }
            let argsData = (try? JSONSerialization.data(withJSONObject: argsObject)) ?? Data("{}".utf8)
            return .toolCall(id: responseID, name: name, arguments: MCPArguments(rawJSON: argsData))

        default:
            return .immediate(MCPHTTPResponse.json(
                jsonRPCError(id: responseID.jsonValue, code: -32601, message: "Method not found: \(method)"),
                extraHeaders: ["Mcp-Session-Id": sessionID]
            ))
        }
    }

    private static func jsonRPCResult(id: Any, result: Any) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "result": result]
    }

    private static func jsonRPCError(id: Any, code: Int, message: String) -> [String: Any] {
        ["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]]
    }
}
