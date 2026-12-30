import SkydiveLocalization
import Foundation
import CellUse

struct GlideCursor {
    let width: Int
    let height: Int
    var x: Double?
    var y: Double?
    private(set) var dragStart: CGPoint?
    private(set) var heldModifiers: PhoneKeyModifiers = []

    var isVerticalDrag: Bool {
        guard let start = dragStart, let x, let y else { return false }
        return abs(y - start.y) > abs(x - start.x)
    }

    var heldModifierNames: [String] {
        var names = [String]()
        if heldModifiers.contains(.command) { names.append("cmd") }
        if heldModifiers.contains(.control) { names.append("ctrl") }
        if heldModifiers.contains(.option) { names.append("option") }
        if heldModifiers.contains(.shift) { names.append("shift") }
        return names
    }

    static func parseModifier(_ raw: String) -> PhoneKeyModifiers? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "cmd", "command", "meta", "super", "gui": return .command
        case "ctrl", "control": return .control
        case "option", "opt", "alt": return .option
        case "shift": return .shift
        default: return nil
        }
    }

    static func parseModifiers(_ value: Any?) -> PhoneKeyModifiers {
        guard let list = value as? [String] else { return [] }
        var result: PhoneKeyModifiers = []
        for item in list {
            if let mod = parseModifier(item) { result.insert(mod) }
        }
        return result
    }

    static func hardwareButton(_ key: String) -> PhoneButton? {
        switch key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "home": return .home
        case "volume_up", "volumeup": return .volumeUp
        case "volume_down", "volumedown": return .volumeDown
        case "mute": return .mute
        case "siri": return .siri
        case "screenshot", "system_screenshot": return .screenshot
        default: return nil
        }
    }

    static func specialKey(_ key: String) -> PhoneKey? {
        switch key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "enter", "return": return .returnKey
        case "backspace", "delete", "forward_delete", "del": return .delete
        case "escape", "esc": return .escape
        case "space", "spacebar": return .space
        case "tab": return .tab
        case "up", "arrowup", "arrow_up": return .upArrow
        case "down", "arrowdown", "arrow_down": return .downArrow
        case "left", "arrowleft", "arrow_left": return .leftArrow
        case "right", "arrowright", "arrow_right": return .rightArrow
        default: return nil
        }
    }

    static func systemGesture(_ name: String) -> PhoneAction? {
        switch name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "spotlight":
            return .swipe(fromX: 0.5, fromY: 0.3, toX: 0.5, toY: 0.77, duration: 0.3)
        case "app_switcher", "mission_control", "switcher":
            return .swipe(fromX: 0.5, fromY: 0.98, toX: 0.5, toY: 0.55, duration: 0.45)
        case "control_center":
            return .swipe(fromX: 0.88, fromY: 0.02, toX: 0.88, toY: 0.35, duration: 0.3)
        case "notification_center":
            return .swipe(fromX: 0.5, fromY: 0.02, toX: 0.5, toY: 0.45, duration: 0.3)
        case "back":
            return .swipe(fromX: 0.02, fromY: 0.5, toX: 0.55, toY: 0.5, duration: 0.28)
        default:
            return nil
        }
    }

    // Preserve only the self-tap guard on Skydive's own listening screen so the
    // model cannot accidentally tap Pause/Stop and terminate the session itself.
    // Navigation, hotkeys, launches, hardware buttons, and waits always pass.
    static func permitsCommand(_ command: [String:Any], outsideApp: Bool) -> Bool {
        if outsideApp || requestsHome(command) || QuickLaunch.parse(command) != nil { return true }
        switch command["type"] as? String {
        case "computer.inspect", "computer.wait", "computer.sleep", "computer.hotkey": return true
        case "computer.press":
            if let key = command["key"] as? String, hardwareButton(key) != nil { return true }
            return false
        case "computer.hold", "computer.release":
            if let key = command["key"] as? String, parseModifier(key) != nil { return true }
            return false
        default: return false
        }
    }

    static func requestsHome(_ command: [String:Any]) -> Bool {
        guard command["modifiers"] == nil || (command["modifiers"] as? [Any])?.isEmpty == true else { return false }
        switch command["type"] as? String {
        case "computer.press": return (command["key"] as? String)?.lowercased() == "home"
        case "computer.hotkey":
            let keys = command["keys"] as? [String]
            guard keys == nil || keys?.count == 1 else { return false }
            let name = (command["name"] as? String ?? keys?.first ?? "").lowercased()
            return name == "home" || name == "show_desktop"
        default: return false
        }
    }

    private func clamp(_ value: Double, limit: Int) -> Double {
        min(max(value, 0), Double(limit) - 0.001)
    }

    // A desktop drag can span several server messages, including a long hold
    // without movement. Keep a physical contact down across those messages.
    mutating func contact(_ command: [String:Any]) throws -> [PhoneInputEvent]? {
        let kind = command["type"] as? String
        let invalid = GlideError(String(localized: "Invalid touch sequence.", bundle: .skydive, locale: .skydive))
        func point(_ x: Double?, _ y: Double?) throws -> CGPoint {
            guard let x, let y, x.isFinite, y.isFinite else { throw invalid }
            return CGPoint(x: clamp(x, limit: width) / Double(width),
                           y: clamp(y, limit: height) / Double(height))
        }
        if dragStart == nil {
            if kind == "computer.release" { return nil }
            guard kind == "computer.drag" || kind == "computer.hold",
                  command["to"] == nil, command["x"] == nil, command["y"] == nil else { return nil }
            if let key = command["key"] as? String, Self.parseModifier(key) != nil { return nil }
            if command["character"] != nil { return nil }
            _ = try decode(command)
            let p = try point(x, y)
            return [.touch(x: p.x, y: p.y, phase: .began)]
        }
        switch kind {
        case "computer.move":
            let a = try point(x, y)
            _ = try decode(command)
            let b = try point(x, y)
            let count = min(12, max(1, Int(ceil(hypot(b.x - a.x, b.y - a.y) * 22))))
            let slowFinish = isVerticalDrag
            return (1...count).map { i in
                let t = Double(i) / Double(count)
                let f = slowFinish ? t * (2 - t) : t
                return .touch(x: a.x + (b.x - a.x) * f, y: a.y + (b.y - a.y) * f, phase: .moved)
            }
        case "computer.release":
            let p = try point(x, y)
            dragStart = nil
            return [.touch(x: p.x, y: p.y, phase: .ended)]
        case "computer.wait", "computer.sleep", "computer.inspect": return nil
        default: throw invalid
        }
    }

    private func swipe(_ from: CGPoint, _ to: CGPoint) throws -> PhoneAction {
        let fx = clamp(from.x, limit: width) / Double(width)
        let fy = clamp(from.y, limit: height) / Double(height)
        let tx = clamp(to.x, limit: width) / Double(width)
        let ty = clamp(to.y, limit: height) / Double(height)
        let action = PhoneAction.swipe(fromX: fx, fromY: fy, toX: tx, toY: ty, duration: 0.35)
        guard action.inputValidationError == nil else {
            throw GlideError(String(localized: "Swipe outside app area.", bundle: .skydive, locale: .skydive))
        }
        return action
    }

    mutating func decode(_ command: [String:Any]) throws -> PhoneAction? {
        let invalid = GlideError(String(localized: "Unsupported control request", bundle: .skydive, locale: .skydive))
        func axis(_ value: Any?, _ previous: Double?, _ limit: Int) throws -> Double? {
            guard let value else { return previous }
            let axis = value as? [String:Any]
            var n = value as? Double ?? axis?["absolute"] as? Double
            if let delta = axis?["relative"] as? Double, let previous { n = previous + delta }
            guard let n, n.isFinite else { throw invalid }
            return clamp(n, limit: limit)
        }
        switch command["type"] as? String {
        case "computer.move", "computer.click":
            let a = try axis(command["x"], x, width)
            let b = try axis(command["y"], y, height)
            x = a; y = b
            if command["type"] as? String == "computer.move" { return nil }
            guard let a, let b else { throw invalid }
            let nx = a / Double(width)
            let ny = b / Double(height)
            let button = (command["button"] as? String ?? "left").lowercased()
            if button == "right" {
                return .longPress(x: nx, y: ny, duration: 0.55)
            }
            let count = max(1, min(5, ((command["count"] ?? command["clicks"]) as? NSNumber)?.intValue ?? 1))
            if count > 1 {
                return .multiTap(x: nx, y: ny, count: count)
            }
            return .tap(x: nx, y: ny)
        case "computer.drag", "computer.hold":
            if let key = command["key"] as? String, let mod = Self.parseModifier(key) {
                heldModifiers.insert(mod)
                return nil
            }
            let button = ((command["button"] ?? command["key"]) as? String)?.lowercased()
            guard button == nil || button == "left" || button == "right" else { throw invalid }
            let from = command["from"] as? [String:Any]
            guard let a = try axis(from?["x"], x, width), let b = try axis(from?["y"], y, height) else { throw invalid }
            let start = CGPoint(x: a, y: b)
            let end = command["to"] as? [String:Any] ?? command
            if end["x"] == nil && end["y"] == nil {
                dragStart = start; x = a; y = b
                return nil
            }
            dragStart = nil
            guard let c = try axis(end["x"], a, width), let d = try axis(end["y"], b, height) else { throw invalid }
            let action = try swipe(start, CGPoint(x: c, y: d))
            x = c; y = d
            return action
        case "computer.scroll":
            let dx = (command["dx"] ?? command["delta_x"]) as? Double ?? 0
            let vertical = (command["dy"] ?? command["delta_y"] ?? command["y"]) as? Double ?? 0
            guard dx.isFinite, vertical.isFinite else { throw invalid }
            if abs(dx) > abs(vertical) {
                let start = dx < 0 ? 0.8 : 0.2
                return .swipe(fromX: start, fromY: 0.5, toX: 1 - start, toY: 0.5, duration: 0.35)
            }
            let dy = vertical
            guard dy != 0 else { throw invalid }
            let distance: Double
            switch abs(dy) {
            case ...3: distance = 0.08
            case ...12: distance = 0.25
            default: distance = 0.64
            }
            let start = 0.5 + (dy < 0 ? distance : -distance) / 2
            return .swipe(fromX: 0.5, fromY: start, toX: 0.5, toY: 1 - start, duration: distance < 0.4 ? 0.23 : 0.30)
        case "computer.hotkey":
            if let name = (command["name"] as? String)?.lowercased() {
                switch name {
                case "spotlight":
                    return .swipe(fromX: 0.5, fromY: 0.3, toX: 0.5, toY: 0.77, duration: 0.3)
                case "app_switcher", "mission_control", "switcher":
                    return .swipe(fromX: 0.5, fromY: 0.98, toX: 0.5, toY: 0.55, duration: 0.45)
                case "control_center":
                    return .swipe(fromX: 0.88, fromY: 0.02, toX: 0.88, toY: 0.35, duration: 0.3)
                case "notification_center":
                    return .swipe(fromX: 0.5, fromY: 0.02, toX: 0.5, toY: 0.45, duration: 0.3)
                case "back":
                    return .swipe(fromX: 0.02, fromY: 0.5, toX: 0.55, toY: 0.5, duration: 0.28)
                case "space_left":
                    return .swipe(fromX: 0.2, fromY: 0.5, toX: 0.8, toY: 0.5, duration: 0.3)
                case "space_right":
                    return .swipe(fromX: 0.8, fromY: 0.5, toX: 0.2, toY: 0.5, duration: 0.3)
                default:
                    if let button = Self.hardwareButton(name) { return .button(button) }
                    if let key = Self.specialKey(name) { return .key(key, modifiers: heldModifiers, count: 1) }
                }
            }
            if let keys = command["keys"] as? [String], !keys.isEmpty {
                var mods = heldModifiers.union(Self.parseModifiers(command["modifiers"]))
                var primary: String?
                for token in keys {
                    if let mod = Self.parseModifier(token) {
                        mods.insert(mod)
                    } else {
                        primary = token
                    }
                }
                if let primary {
                    if let button = Self.hardwareButton(primary) { return .button(button) }
                    if let key = Self.specialKey(primary) { return .key(key, modifiers: mods, count: 1) }
                    if primary.utf8.count == 1, (32...126).contains(primary.utf8.first ?? 0) {
                        return mods.isEmpty ? .typeText(primary) : .shortcut(primary, modifiers: mods)
                    }
                }
            }
            throw invalid
        case "computer.press":
            let mods = heldModifiers.union(Self.parseModifiers(command["modifiers"]))
            let count = max(1, min(50, (command["count"] as? NSNumber)?.intValue ?? 1))
            if let value = command["character"] as? String, !value.isEmpty {
                if value == "\n" || value == "\r" { return .key(.returnKey, modifiers: mods, count: count) }
                if value == "\t" { return .key(.tab, modifiers: mods, count: count) }
                if !mods.isEmpty, value.utf8.count == 1, (32...126).contains(value.utf8.first ?? 0) {
                    return .shortcut(value, modifiers: mods)
                }
                let text = count > 1 ? String(repeating: value, count: count) : value
                let action = PhoneAction.typeText(text)
                guard action.inputValidationError == nil else { throw invalid }
                return action
            }
            guard let key = command["key"] as? String, !key.isEmpty else { throw invalid }
            if let button = Self.hardwareButton(key) { return .button(button) }
            if let special = Self.specialKey(key) { return .key(special, modifiers: mods, count: count) }
            if key.utf8.count == 1, (32...126).contains(key.utf8.first ?? 0) {
                if !mods.isEmpty { return .shortcut(key, modifiers: mods) }
                let text = count > 1 ? String(repeating: key, count: count) : key
                let action = PhoneAction.typeText(text)
                guard action.inputValidationError == nil else { throw invalid }
                return action
            }
            throw invalid
        case "computer.text":
            guard !QuickLaunch.reserved(command) else { throw invalid }
            let action = PhoneAction.typeText(command["text"] as? String ?? "")
            guard action.inputValidationError == nil else { throw invalid }
            return action
        case "computer.release":
            if let key = command["key"] as? String, let mod = Self.parseModifier(key) {
                heldModifiers.remove(mod)
                return nil
            }
            defer {
                dragStart = nil
                heldModifiers = []
            }
            guard let start = dragStart, let x, let y else { return nil }
            return try swipe(start, CGPoint(x: x, y: y))
        default: throw invalid
        }
    }
}

// Keep the session alive while the target app changes orientation, the
// input service reattaches, or the display waits for a fresh frame.
enum GlideControlState: Equatable {
    case disconnected, paused, ready

    static func evaluate(sameDevice: Bool, channelOpen: Bool, background: Bool,
                         inputReady: Bool, freshFrame: Bool) -> Self {
        guard sameDevice, channelOpen else { return .disconnected }
        return background && inputReady && freshFrame ? .ready : .paused
    }
}

// A screenshot can still be in flight when a swipe ends. Require the prior
// capture to have arrived after lift, and allow the page animation to settle.
// Reject commands already queued against the old view, even in the same batch.
struct NavigationFeedback {
    private(set) var pending: Date?
    private var publishedAt = -Double.infinity

    private(set) var vertical = false

    private(set) var tap = false
    private(set) var target: CGPoint?

    mutating func began(at lift: Date, vertical: Bool = false, tap: Bool = false, target: CGPoint? = nil) {
        self.target = target
        self.tap = tap
        pending = lift
        self.vertical = vertical
    }

    func canSample(previous: Date, frame: Date) -> Bool {
        guard let pending else { return true }
        if vertical || (tap && target != nil) {
            return frame > previous && frame.timeIntervalSince(pending) >= 0.12
        }
        return ready(previous: previous, frame: frame)
    }

    func ready(previous: Date, frame: Date, switchChanged: Bool = false) -> Bool {
        guard let pending else { return true }
        if tap, target != nil, switchChanged, frame > previous, frame.timeIntervalSince(pending) >= 0.12 { return true }
        let minimum = tap ? 0.12 : (vertical ? 0.24 : 0.35)
        return previous > pending && frame > previous && frame.timeIntervalSince(pending) >= minimum
    }

    mutating func published(at time: Double) {
        guard pending != nil else { return }
        pending = nil
        vertical = false
        tap = false
        target = nil
        publishedAt = time
    }

    func accepts(arrival: Double, kind: String?) -> Bool {
        switch kind {
        case "computer.inspect", "computer.sleep", "computer.wait": return true
        default: return pending == nil && arrival >= publishedAt
        }
    }
}

// Launch any installed app by alias or bundle ID, run any Shortcut, or open a URL.
enum QuickLaunch: Equatable, Hashable, Sendable {
    case bundle(String)
    case shortcut(String)
    case url(URL)

    static let routineName = "Skydive Alarms"
    static let routineURL = URL(string: "shortcuts://run-shortcut?name=Skydive%20Alarms")!

    var isShortcut: Bool {
        if case .shortcut = self { return true }
        return false
    }

    static let aliases: [String: String] = [
        "clock": "com.apple.mobiletimer",
        "timer": "com.apple.mobiletimer",
        "spotify": "com.spotify.client",
        "maps": "com.apple.Maps",
        "wechat": "com.tencent.xin",
        "weixin": "com.tencent.xin",
        "meituan": "com.meituan.imeituan",
        "alipay": "com.alipay.iphoneclient",
        "zhifubao": "com.alipay.iphoneclient",
        "taobao": "com.taobao.taobao4iphone",
        "jd": "com.360buy.jdmobile",
        "jingdong": "com.360buy.jdmobile",
        "pdd": "com.xunmeng.pinduoduo",
        "pinduoduo": "com.xunmeng.pinduoduo",
        "douyin": "com.ss.iphone.ugc.Aweme",
        "tiktok": "com.zhiliaoapp.musically",
        "xiaohongshu": "com.xingin.discover",
        "xhs": "com.xingin.discover",
        "eleme": "me.ele.ios.eleme",
        "didi": "com.xiaojukeji.didi",
        "amap": "com.autonavi.amap",
        "gaode": "com.autonavi.amap",
        "baidu": "com.baidu.BaiduMobile",
        "baidumap": "com.baidu.map",
        "qq": "com.tencent.mqq",
        "feishu": "com.bytedance.ee.lark",
        "lark": "com.bytedance.ee.lark",
        "dingtalk": "com.laiwang.DingTalk",
        "wecom": "com.tencent.ww",
        "bilibili": "tv.danmaku.bilianime",
        "neteasemusic": "com.netease.cloudmusic",
        "qqmusic": "com.tencent.QQMusic",
        "ctrip": "ctrip.com",
        "12306": "cn.12306.rails12306",
        "settings": "com.apple.Preferences",
        "safari": "com.apple.mobilesafari",
        "messages": "com.apple.MobileSMS",
        "phone": "com.apple.mobilephone",
        "mail": "com.apple.mobilemail",
        "notes": "com.apple.mobilenotes",
        "photos": "com.apple.mobileslideshow",
        "camera": "com.apple.camera",
        "calculator": "com.apple.calculator",
        "calendar": "com.apple.mobilecal",
        "reminders": "com.apple.reminders",
        "appstore": "com.apple.AppStore",
        "files": "com.apple.DocumentsApp",
        "shortcuts": "com.apple.shortcuts",
        "weather": "com.apple.weather",
        "wallet": "com.apple.Passbook",
        "music": "com.apple.Music",
        "genshin": "com.miHoYo.Yuanshen",
        "yuanshen": "com.miHoYo.Yuanshen",
    ]

    private static let functionKeys: [String: QuickLaunch] = [
        "f1": .bundle("com.apple.mobiletimer"),
        "f2": .bundle("com.spotify.client"),
        "f3": .bundle("com.apple.Maps"),
        "f4": .shortcut(routineName),
        "f5": .bundle("com.tencent.xin"),
        "f6": .bundle("com.meituan.imeituan"),
    ]

    static func reserved(_ command: [String:Any]) -> Bool {
        command["type"] as? String == "computer.text" &&
            (command["text"] as? String)?.lowercased().hasPrefix("[[skydive:") == true
    }

    private static func validBundleID(_ raw: String) -> Bool {
        guard !raw.isEmpty, raw.count <= 256, raw.contains(".") else { return false }
        return raw.utf8.allSatisfy { b in
            (48...57).contains(b) || (65...90).contains(b) || (97...122).contains(b) || b == 46 || b == 45 || b == 95
        }
    }

    static func parse(_ command: [String:Any]) -> Self? {
        if reserved(command) {
            guard let rawText = command["text"] as? String else { return nil }
            let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.lowercased().hasPrefix("[[skydive:"), trimmed.hasSuffix("]]") else { return nil }
            let inner = String(trimmed.dropFirst(10).dropLast(2)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !inner.isEmpty else { return nil }
            let low = inner.lowercased()
            if low.hasPrefix("shortcut:") {
                let name = String(inner.dropFirst(9)).trimmingCharacters(in: .whitespacesAndNewlines)
                return name.isEmpty ? nil : .shortcut(name)
            }
            if low.hasPrefix("url:") {
                let rawURL = String(inner.dropFirst(4)).trimmingCharacters(in: .whitespacesAndNewlines)
                guard let url = URL(string: rawURL), url.scheme != nil else { return nil }
                return .url(url)
            }
            if low == "routine" { return .shortcut(routineName) }
            if let aliased = aliases[low] { return .bundle(aliased) }
            if validBundleID(inner) { return .bundle(inner) }
            return nil
        }
        guard command["type"] as? String == "computer.press",
              command["modifiers"] == nil || (command["modifiers"] as? [Any])?.isEmpty == true,
              command["character"] == nil, command["keys"] == nil,
              (command["count"] as? Int ?? 1) == 1,
              let key = command["key"] as? String else { return nil }
        return functionKeys[key.lowercased()]
    }

    static func parseDirectTarget(_ raw: String) -> Self? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.lowercased().hasPrefix("[[skydive:") {
            return parse(["type": "computer.text", "text": trimmed])
        }
        let low = trimmed.lowercased()
        if low.hasPrefix("shortcut:") {
            let name = String(trimmed.dropFirst(9)).trimmingCharacters(in: .whitespacesAndNewlines)
            return name.isEmpty ? nil : .shortcut(name)
        }
        if low.hasPrefix("url:") {
            let rawURL = String(trimmed.dropFirst(4)).trimmingCharacters(in: .whitespacesAndNewlines)
            guard let url = URL(string: rawURL), url.scheme != nil else { return nil }
            return .url(url)
        }
        if trimmed.contains("://"), let url = URL(string: trimmed), url.scheme != nil {
            return .url(url)
        }
        if low == "routine" { return .shortcut(routineName) }
        if let aliased = aliases[low] { return .bundle(aliased) }
        if validBundleID(trimmed) { return .bundle(trimmed) }
        return nil
    }

    func permitted(disabled: Bool) -> Bool {
        !disabled
    }
}
