import Foundation
import SkydiveLocalization

// Plain text only. Only the bounded preview goes into a Live Activity.
// Never pass these strings to input delivery or the diagnostic recorder.
struct SessionNote: Codable, Hashable, Sendable {
    enum Kind: String, Codable { case progress, reply, help, done }
    let kind: Kind
    let text: String

    init?(_ kind: Kind, _ raw: String?) {
        guard let raw else { return nil }
        let clean = String(raw.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0) || CharacterSet.whitespacesAndNewlines.contains($0)
        }).trimmingCharacters(in:.whitespacesAndNewlines)
        guard !clean.isEmpty else { return nil }
        self.kind = kind
        text = kind == .progress ? Self.clip(clean,bytes:240) : clean
    }

    private static func clip(_ value:String,bytes:Int) -> String {
        guard value.utf8.count > bytes else { return value }
        var result = ""
        for character in value {
            if result.utf8.count + character.utf8.count > bytes - 3 { break }
            result.append(character)
        }
        return result + "…"
    }

    var needsAlert: Bool {
        kind == .reply || kind == .help
    }

    func islandPreview(hidden: Bool) -> SessionNote {
        if hidden && needsAlert { return SessionNote(kind,String(localized: "Message", bundle: SkydiveLanguage.bundle, locale: SkydiveLanguage.current.locale)) ?? preview }
        return preview
    }

    var islandText: String {
        if kind == .progress { return "…" }
        let line = preview.text
        return line.count > 10 ? String(line.prefix(9)) + "…" : line
    }

    var preview: SessionNote {
        let compact = text.split(whereSeparator: { $0.isWhitespace }).joined(separator:" ")
        return SessionNote(kind,Self.clip(compact,bytes:240)) ?? self
    }

    func appending(_ fragment: SessionNote) -> SessionNote {
        guard fragment.text != text else { return self }
        return SessionNote(kind,text + "\n" + fragment.text) ?? self
    }

    static func ink(_ body: [String:Any]) -> SessionNote? {
        guard body["type"] as? String == "computer.ink" else { return nil }
        let ink = body["ink"] as? [String:Any] ?? body
        guard let tool = (ink["tool"] ?? body["tool"]) as? String,
              tool.caseInsensitiveCompare("text1") == .orderedSame
                  || tool.caseInsensitiveCompare("text") == .orderedSame else { return nil }
        guard let reply = SessionNote(.reply,(ink["text"] ?? body["text"]) as? String) else { return nil }
        for (prefix,kind) in [("[done]",Kind.done),("[help]",.help)] where reply.text.lowercased().hasPrefix(prefix) {
            return SessionNote(kind,String(reply.text.dropFirst(prefix.count)))
        }
        return reply
    }

    static func label(_ event: [String:Any]) -> SessionNote? {
        guard event["type"] as? String == "computer.label.updated" else { return nil }
        return SessionNote(.progress,event["title"] as? String)
    }
}

struct SavedReply: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    let date: Date
    let note: SessionNote

    static func insert(_ entry: SavedReply, into items: inout [SavedReply]) -> [UUID] {
        items.removeAll { $0.id == entry.id }
        items.insert(entry,at:0)
        let expired = items.dropFirst(30).map(\.id)
        items.removeLast(expired.count)
        return expired
    }
}

// Keep transient connection status separate from answers and saved history.
enum ControlIssue: String, Codable, Sendable {
    case screen, touch, orientation, safety, silent, muted, interrupted, disconnected, service, confirmation

    var title: String { title(in: SkydiveLanguage.current) }

    func title(in language: SkydiveLanguage) -> String {
        switch self {
        case .screen: String(localized: "Waiting for the screen", bundle: language.bundle(in: .main), locale: language.locale)
        case .touch: String(localized: "Waiting for touch control", bundle: language.bundle(in: .main), locale: language.locale)
        case .orientation: String(localized: "Rotate your iPhone", bundle: language.bundle(in: .main), locale: language.locale)
        case .safety: String(localized: "Checking this action", bundle: language.bundle(in: .main), locale: language.locale)
        case .silent: String(localized: "No sound detected", bundle: language.bundle(in: .main), locale: language.locale)
        case .muted: String(localized: "Paused · Mic muted", bundle: language.bundle(in: .main), locale: language.locale)
        case .interrupted: String(localized: "Paused · Audio interrupted", bundle: language.bundle(in: .main), locale: language.locale)
        case .disconnected: String(localized: "Phone disconnected", bundle: language.bundle(in: .main), locale: language.locale)
        case .service: String(localized: "Connection lost", bundle: language.bundle(in: .main), locale: language.locale)
        case .confirmation: String(localized: "Confirmation needed", bundle: language.bundle(in: .main), locale: language.locale)
        }
    }

    var hint: String { hint(in: SkydiveLanguage.current) }

    func hint(in language: SkydiveLanguage) -> String {
        switch self {
        case .screen: String(localized: "Unlock your iPhone and keep the screen on.", bundle: language.bundle(in: .main), locale: language.locale)
        case .touch: String(localized: "If control doesn’t return, reconnect in Skydive.", bundle: language.bundle(in: .main), locale: language.locale)
        case .orientation: String(localized: "Hold your iPhone upright to continue.", bundle: language.bundle(in: .main), locale: language.locale)
        case .safety: String(localized: "Wait for the check to finish.", bundle: language.bundle(in: .main), locale: language.locale)
        case .silent: String(localized: "Check your microphone and audio input.", bundle: language.bundle(in: .main), locale: language.locale)
        case .muted: String(localized: "Open Skydive to unmute and resume.", bundle: language.bundle(in: .main), locale: language.locale)
        case .interrupted: String(localized: "Resume in Skydive when your audio is available.", bundle: language.bundle(in: .main), locale: language.locale)
        case .disconnected: String(localized: "Open Skydive to reconnect this iPhone.", bundle: language.bundle(in: .main), locale: language.locale)
        case .service: String(localized: "Check your network and start another session.", bundle: language.bundle(in: .main), locale: language.locale)
        case .confirmation: String(localized: "Review the action on your iPhone before continuing.", bundle: language.bundle(in: .main), locale: language.locale)
        }
    }
}

struct ControlWait {
    private var candidate: ControlIssue?
    private var since = 0.0
    mutating func update(_ reason: ControlIssue?, now: Double) -> ControlIssue? {
        if reason != candidate {
            candidate = reason
            since = now
        }
        return now - since >= 1.5 ? reason : nil
    }
}
