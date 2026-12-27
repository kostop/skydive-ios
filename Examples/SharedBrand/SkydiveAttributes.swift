import ActivityKit
import SkydiveLocalization
import Foundation

struct SkydiveAttributes: ActivityAttributes {
    // App-selected language is captured once per activity. Older activities may omit it.
    var languageID: String? = nil
    var language: SkydiveLanguage {
        languageID.flatMap(SkydiveLanguage.init(rawValue:)) ?? .system
    }

    struct ContentState: Codable, Hashable {
        var phase: Phase = .ready
        var levels = [Int](repeating:0,count:5)
        var turns = 0
        var issue: ControlIssue?
        var title: String { title(in: SkydiveLanguage.current) }
        func title(in language: SkydiveLanguage) -> String {
            issue?.title(in: language) ?? phase.title(in: language)
        }
        var sharingActive: Bool { phase.sharingActive }
        var feedbackNote: SessionNote? {
            if case .feedback(let note) = phase { return note }
            return nil
        }
    }

    enum Phase: Codable, Hashable {
        case ready, sharing, paused, feedback(SessionNote)

        var title: String { title(in: SkydiveLanguage.current) }

        func title(in language: SkydiveLanguage) -> String {
            switch self {
            case .ready: String(localized: "Connecting", bundle: language.bundle(in: .main), locale: language.locale)
            case .sharing: String(localized: "Listening", bundle: language.bundle(in: .main), locale: language.locale)
            case .paused: String(localized: "Sharing paused", bundle: language.bundle(in: .main), locale: language.locale)
            case .feedback(let note):
                switch note.kind {
                case .reply: String(localized: "Reply", bundle: language.bundle(in: .main), locale: language.locale)
                case .done: String(localized: "Done", bundle: language.bundle(in: .main), locale: language.locale)
                case .progress: String(localized: "Working", bundle: language.bundle(in: .main), locale: language.locale)
                case .help: String(localized: "Needs help", bundle: language.bundle(in: .main), locale: language.locale)
                }
            }
        }

        var sharingActive: Bool {
            switch self {
            case .sharing, .feedback: true
            default: false
            }
        }
    }
}
