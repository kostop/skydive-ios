import Foundation

/// A presentation preference, independent of system or other apps' languages.
public enum SkydiveLanguage: String, CaseIterable, Sendable {
    case system
    case simplifiedChinese = "zh-Hans"
    case english = "en"

    /// Stored only in this app's defaults. Unknown values follow the system.
    public static let preferenceKey = "skydive.displayLanguage"

    public static var current: Self {
        selection(in: .standard)
    }

    public static func selection(in defaults: UserDefaults) -> Self {
        defaults.string(forKey: preferenceKey).flatMap(Self.init(rawValue:)) ?? .system
    }

    public var locale: Locale {
        switch self {
        case .system: .autoupdatingCurrent
        case .simplifiedChinese: Locale(identifier: "zh-Hans")
        case .english: Locale(identifier: "en")
        }
    }

    /// Selects the localized subbundle without changing AppleLanguages.
    /// Missing resources fall back to the supplied bundle's normal selection.
    public func bundle(in base: Bundle) -> Bundle {
        guard self != .system,
              let path = base.path(forResource: rawValue, ofType: "lproj"),
              let localized = Bundle(path: path) else { return base }
        return localized
    }

    public static var bundle: Bundle {
        current.bundle(in: .main)
    }
}

public extension Bundle {
    static var skydive: Bundle { SkydiveLanguage.bundle }
}

public extension Locale {
    static var skydive: Locale { SkydiveLanguage.current.locale }
}
