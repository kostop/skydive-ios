import Foundation
import Testing
@testable import CellUse

@Test func httpParserHandlesFragmentationHeadersAndLimits() throws {
    let body = #"{"jsonrpc":"2.0","id":1,"method":"ping"}"#
    let raw = "POST /mcp?v=1 HTTP/1.1\r\nHost: 127.0.0.1:47892\r\nAuthorization: Bearer secret-123\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)"
    let fullData = Data(raw.utf8)

    // Partial header and partial body both report incomplete.
    #expect(MCPHTTPParser.parse(fullData.prefix(20)) == .incomplete)
    #expect(MCPHTTPParser.parse(fullData.prefix(fullData.count - 3)) == .incomplete)

    guard case let .request(req) = MCPHTTPParser.parse(fullData) else {
        Issue.record("Expected parsed HTTP request")
        return
    }
    #expect(req.method == "POST")
    #expect(req.path == "/mcp")
    #expect(req.header("authorization") == "Bearer secret-123")
    #expect(String(data: req.body, encoding: .utf8) == body)

    // Oversized Content-Length is rejected before waiting for body bytes.
    let tooBig = Data("POST /mcp HTTP/1.1\r\nContent-Length: 9999999\r\n\r\n".utf8)
    #expect(MCPHTTPParser.parse(tooBig) == .error(status: 413, reason: "Payload Too Large"))
}

@Test func bearerAuthChecksExactTokenAndRejectsMissingOrWrongTokens() {
    #expect(MCPAuth.matches(authorizationHeader: "Bearer tok_abc123", expectedToken: "tok_abc123"))
    #expect(MCPAuth.matches(authorizationHeader: "bearer tok_abc123", expectedToken: "tok_abc123"))
    #expect(!MCPAuth.matches(authorizationHeader: "Bearer tok_abc124", expectedToken: "tok_abc123"))
    #expect(!MCPAuth.matches(authorizationHeader: "Basic tok_abc123", expectedToken: "tok_abc123"))
    #expect(!MCPAuth.matches(authorizationHeader: nil, expectedToken: "tok_abc123"))
    #expect(!MCPAuth.matches(authorizationHeader: "Bearer ", expectedToken: ""))

    // Password header, Basic auth, and optional loopback passwordless USB mode
    let pwReq = MCPHTTPRequest(method: "POST", path: "/mcp", headers: ["x-skydive-password": "my-pass-123"], body: Data())
    #expect(MCPAuth.matches(request: pwReq, expectedSecret: "my-pass-123", requireAuth: true))
    #expect(!MCPAuth.matches(request: pwReq, expectedSecret: "wrong-pass", requireAuth: true))

    let basicToken = Data("skydive:my-pass-123".utf8).base64EncodedString()
    let basicReq = MCPHTTPRequest(method: "POST", path: "/mcp", headers: ["authorization": "Basic \(basicToken)"], body: Data())
    #expect(MCPAuth.matches(request: basicReq, expectedSecret: "my-pass-123", requireAuth: true))

    let bareReq = MCPHTTPRequest(method: "POST", path: "/mcp", headers: [:], body: Data())
    #expect(MCPAuth.matches(request: bareReq, expectedSecret: "my-pass-123", requireAuth: false))
    #expect(!MCPAuth.matches(request: bareReq, expectedSecret: "my-pass-123", requireAuth: true))
}

@Test func mcpRouterHandlesHealthzAuthInitializeListAndToolCalls() async throws {
    let token = "test-secret-token-xyz"
    let sid = "sess-42"

    // Unauthenticated healthz succeeds without leaking secrets.
    let healthResp = await MCPRouter.handleHTTP(
        MCPHTTPRequest(method: "GET", path: "/healthz", headers: [:], body: Data()),
        expectedToken: token,
        sessionID: sid,
        callTool: { _, _ in .text("unused") }
    )
    #expect(healthResp.status == 200)
    let healthJSON = try #require(try JSONSerialization.jsonObject(with: healthResp.body) as? [String: Any])
    #expect(healthJSON["ok"] as? Bool == true)

    // Unauthorized POST /mcp returns 401.
    let unauthResp = await MCPRouter.handleHTTP(
        MCPHTTPRequest(method: "POST", path: "/mcp", headers: [:], body: Data(#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#.utf8)),
        expectedToken: token,
        sessionID: sid,
        callTool: { _, _ in .text("unused") }
    )
    #expect(unauthResp.status == 401)

    let authHeaders = ["authorization": "Bearer \(token)"]

    // The USB bridge probes liveness before initialization, without a password on loopback.
    let pingResp = await MCPRouter.handleHTTP(
        MCPHTTPRequest(method: "POST", path: "/mcp", headers: [:], body: Data(#"{"jsonrpc":"2.0","id":0,"method":"ping"}"#.utf8)),
        expectedToken: token,
        requireAuth: false,
        sessionID: sid,
        callTool: { _, _ in .text("unused") }
    )
    #expect(pingResp.status == 200)
    let ping = try #require(try JSONSerialization.jsonObject(with: pingResp.body) as? [String: Any])
    #expect(ping["jsonrpc"] as? String == "2.0")
    #expect(ping["id"] as? Int == 0)
    #expect((ping["result"] as? [String: Any])?.isEmpty == true)

    // initialize
    let initResp = await MCPRouter.handleHTTP(
        MCPHTTPRequest(
            method: "POST",
            path: "/mcp",
            headers: authHeaders,
            body: Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26"}}"#.utf8)
        ),
        expectedToken: token,
        sessionID: sid,
        callTool: { _, _ in .text("unused") }
    )
    #expect(initResp.status == 200)
    #expect(initResp.headers["Mcp-Session-Id"] == sid)
    let initJSON = try #require(try JSONSerialization.jsonObject(with: initResp.body) as? [String: Any])
    let initResult = try #require(initJSON["result"] as? [String: Any])
    #expect(initResult["protocolVersion"] as? String == "2025-03-26")

    // notifications/initialized (no id -> 202 empty)
    let notifResp = await MCPRouter.handleHTTP(
        MCPHTTPRequest(
            method: "POST",
            path: "/mcp",
            headers: authHeaders,
            body: Data(#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#.utf8)
        ),
        expectedToken: token,
        sessionID: sid,
        callTool: { _, _ in .text("unused") }
    )
    #expect(notifResp.status == 202)
    #expect(notifResp.body.isEmpty)

    // tools/list includes skydive_send_prompt and skydive_screenshot
    let listResp = await MCPRouter.handleHTTP(
        MCPHTTPRequest(
            method: "POST",
            path: "/mcp",
            headers: authHeaders,
            body: Data(#"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#.utf8)
        ),
        expectedToken: token,
        sessionID: sid,
        callTool: { _, _ in .text("unused") }
    )
    #expect(listResp.status == 200)
    let listJSON = try #require(try JSONSerialization.jsonObject(with: listResp.body) as? [String: Any])
    let tools = try #require((listJSON["result"] as? [String: Any])?["tools"] as? [[String: Any]])
    let names = Set(tools.compactMap { $0["name"] as? String })
    #expect(names.contains("skydive_send_prompt"))
    #expect(names.contains("skydive_set_switch"))
    #expect(names.contains("skydive_set_settings"))
    #expect(names.contains("skydive_status"))
    #expect(names.contains("skydive_start_session"))
    #expect(names.contains("skydive_stop_session"))
    #expect(names.contains("skydive_screenshot"))
    let systemScreenshot = try #require(tools.first { $0["name"] as? String == "skydive_system_screenshot" })
    let systemSchema = try #require(systemScreenshot["inputSchema"] as? [String: Any])
    #expect(systemSchema["type"] as? String == "object")
    #expect((systemSchema["properties"] as? [String: Any])?.isEmpty == true)
    #expect(systemSchema["additionalProperties"] as? Bool == false)
    for name in ["skydive_start_session", "skydive_send_prompt"] {
        let tool = try #require(tools.first { $0["name"] as? String == name })
        let schema = try #require(tool["inputSchema"] as? [String: Any])
        let properties = try #require(schema["properties"] as? [String: Any])
        let newConversation = try #require(properties["new_conversation"] as? [String: Any])
        #expect(newConversation["type"] as? String == "boolean")
        #expect(!((schema["required"] as? [String]) ?? []).contains("new_conversation"))
    }

    // tools/call dispatches arguments and returns text + image blocks
    let callBody = Data(#"{"jsonrpc":"2.0","id":"req-9","method":"tools/call","params":{"name":"skydive_send_prompt","arguments":{"prompt":"打开微信","wait_seconds":10}}}"#.utf8)
    let callResp = await MCPRouter.handleHTTP(
        MCPHTTPRequest(method: "POST", path: "/mcp", headers: authHeaders, body: callBody),
        expectedToken: token,
        sessionID: sid,
        callTool: { name, args in
            let prompt = args.string("prompt") ?? ""
            return MCPToolResult(content: [
                .text("ran \(name): \(prompt)"),
                .image(base64: "AAAA", mimeType: "image/jpeg"),
            ])
        }
    )
    #expect(callResp.status == 200)
    let callJSON = try #require(try JSONSerialization.jsonObject(with: callResp.body) as? [String: Any])
    #expect(callJSON["id"] as? String == "req-9")
    let callResult = try #require(callJSON["result"] as? [String: Any])
    #expect(callResult["isError"] as? Bool == false)
    let content = try #require(callResult["content"] as? [[String: Any]])
    #expect(content.count == 2)
    #expect(content[0]["text"] as? String == "ran skydive_send_prompt: 打开微信")
    #expect(content[1]["type"] as? String == "image")
    #expect(content[1]["mimeType"] as? String == "image/jpeg")
}

@Test func systemScreenshotRoutesWithoutOrEmptyArgumentsAndRejectsInvalidArguments() async throws {
    for body in [
        #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"skydive_system_screenshot"}}"#,
        #"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"skydive_system_screenshot","arguments":{}}}"#,
    ] {
        let response = await MCPRouter.handleHTTP(
            MCPHTTPRequest(method: "POST", path: "/mcp", headers: [:], body: Data(body.utf8)),
            expectedToken: "",
            requireAuth: false,
            sessionID: "screenshot-test",
            callTool: { name, _ in
                .text(name == "skydive_system_screenshot" ? "No active input-ready Skydive session." : "Unexpected tool.", isError: true)
            }
        )
        #expect(response.status == 200)
        let json = try #require(try JSONSerialization.jsonObject(with: response.body) as? [String: Any])
        let result = try #require(json["result"] as? [String: Any])
        let content = try #require(result["content"] as? [[String: Any]])
        #expect(result["isError"] as? Bool == true)
        #expect(content.first?["text"] as? String == "No active input-ready Skydive session.")
    }

    for invalidBody in [
        #"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"skydive_system_screenshot","arguments":{"max_width":720}}}"#,
        #"{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"skydive_system_screenshot","arguments":"bad"}}"#,
        #"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"skydive_system_screenshot","arguments":["bad"]}}"#,
        #"{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"skydive_system_screenshot","arguments":null}}"#,
    ] {
        let response = await MCPRouter.handleHTTP(
            MCPHTTPRequest(method: "POST", path: "/mcp", headers: [:], body: Data(invalidBody.utf8)),
            expectedToken: "",
            requireAuth: false,
            sessionID: "screenshot-test",
            callTool: { _, _ in
                Issue.record("Invalid skydive_system_screenshot arguments must be rejected before tool dispatch")
                return .text("should not run", isError: true)
            }
        )
        #expect(response.status == 200)
        let json = try #require(try JSONSerialization.jsonObject(with: response.body) as? [String: Any])
        let error = try #require(json["error"] as? [String: Any])
        #expect(error["code"] as? Int == -32602)
    }
}

@Test func directControlToolsAndCoordinateNormalization() throws {
    let tools = MCPRouter.toolDefinitions()
    let names = Set(tools.compactMap { $0["name"] as? String })
    for expected in [
        "skydive_direct_connect",
        "skydive_direct_disconnect",
        "skydive_tap",
        "skydive_swipe",
        "skydive_type",
        "skydive_press_key",
        "skydive_press_button",
        "skydive_launch_app",
    ] {
        #expect(names.contains(expected))
    }

    // String array helper
    let args = MCPArguments(rawJSON: Data(#"{"modifiers":["cmd","shift"]}"#.utf8))
    #expect(args.stringArray("modifiers") == ["cmd", "shift"])
    #expect(args.stringArray("missing") == nil)

    // Portrait normalized & edge clamping
    let pNorm = try #require(MCPDirectCoordinates.normalize(
        x: 0.5, y: 1.0, space: .auto,
        screenshotWidth: 720, screenshotHeight: 1566,
        nativeWidth: 1260, nativeHeight: 2736
    ))
    #expect(abs(pNorm.x - 0.5) < 0.0001)
    #expect(pNorm.y >= 0.999 && pNorm.y < 1.0)

    // Portrait screenshot pixel space (auto & explicit)
    let pShot = try #require(MCPDirectCoordinates.normalize(
        x: 360, y: 783, space: .auto,
        screenshotWidth: 720, screenshotHeight: 1566,
        nativeWidth: 1260, nativeHeight: 2736
    ))
    #expect(abs(pShot.x - 0.5) < 0.001)
    #expect(abs(pShot.y - 0.5) < 0.001)

    // Landscape screenshot pixel space (1566x720)
    let lShot = try #require(MCPDirectCoordinates.normalize(
        x: 783, y: 360, space: .screenshot,
        screenshotWidth: 1566, screenshotHeight: 720,
        nativeWidth: 2736, nativeHeight: 1260
    ))
    #expect(abs(lShot.x - 0.5) < 0.001)
    #expect(abs(lShot.y - 0.5) < 0.001)

    // Native pixel fallback in auto mode & explicit native space
    let pNative = try #require(MCPDirectCoordinates.normalize(
        x: 630, y: 2000, space: .auto,
        screenshotWidth: 720, screenshotHeight: 1566,
        nativeWidth: 1260, nativeHeight: 2736
    ))
    #expect(abs(pNative.x - 0.5) < 0.001)
    #expect(abs(pNative.y - (2000.0 / 2736.0)) < 0.001)

    // Custom reference screenshot dimensions
    let custom = try #require(MCPDirectCoordinates.normalize(
        x: 200, y: 400, space: .auto,
        screenshotWidth: 720, screenshotHeight: 1566,
        nativeWidth: 1260, nativeHeight: 2736,
        imageWidth: 400, imageHeight: 800
    ))
    #expect(abs(custom.x - 0.5) < 0.001)
    #expect(abs(custom.y - 0.5) < 0.001)

    // Invalid / out-of-bounds rejected
    #expect(MCPDirectCoordinates.normalize(
        x: -1, y: 0.5, space: .auto,
        screenshotWidth: 720, screenshotHeight: 1566,
        nativeWidth: 1260, nativeHeight: 2736
    ) == nil)
    #expect(MCPDirectCoordinates.normalize(
        x: 1.5, y: 0.5, space: .normalized,
        screenshotWidth: 720, screenshotHeight: 1566,
        nativeWidth: 1260, nativeHeight: 2736
    ) == nil)
    #expect(MCPDirectCoordinates.normalize(
        x: 3000, y: 500, space: .auto,
        screenshotWidth: 720, screenshotHeight: 1566,
        nativeWidth: 1260, nativeHeight: 2736
    ) == nil)

    // Directional swipe
    let up = try #require(MCPDirectCoordinates.directionalSwipe(direction: "up", distance: "medium"))
    #expect(up.fromY > up.toY && abs(up.fromX - 0.5) < 0.001)
    let left = try #require(MCPDirectCoordinates.directionalSwipe(direction: "left", distance: "large"))
    #expect(left.fromX > left.toX && abs(left.fromY - 0.5) < 0.001)
    #expect(MCPDirectCoordinates.directionalSwipe(direction: "diagonal") == nil)
    #expect(MCPDirectCoordinates.directionalSwipe(direction: "up", distance: "huge") == nil)
}
