import Foundation
import Testing
import SkydiveLocalization

@Suite("Presentation language")
struct SkydiveLanguageTests {
    @Test func readsPersistentPreferenceFromIsolatedSuite() throws {
        let name = "SkydiveLanguageTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        #expect(SkydiveLanguage.selection(in: defaults) == .system)
        for language in SkydiveLanguage.allCases {
            defaults.set(language.rawValue, forKey: SkydiveLanguage.preferenceKey)
            let reader = try #require(UserDefaults(suiteName: name))
            #expect(SkydiveLanguage.selection(in: reader) == language)
        }
        defaults.set("unsupported", forKey: SkydiveLanguage.preferenceKey)
        #expect(SkydiveLanguage.selection(in: defaults) == .system)
        #expect(SkydiveLanguage.english.locale.language.languageCode?.identifier == "en")
        #expect(SkydiveLanguage.simplifiedChinese.locale.language.languageCode?.identifier == "zh")
        #expect(SkydiveLanguage.system.locale == .autoupdatingCurrent)
    }

    @Test func resolvesLocalizedResourcesAndFormatsArguments() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("SkydiveLanguage-\(UUID().uuidString).bundle", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let info: [String: Any] = [
            "CFBundleIdentifier": "test.skydive.language",
            "CFBundleDevelopmentRegion": "en",
            "CFBundlePackageType": "BNDL"
        ]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: root.appendingPathComponent("Info.plist"))
        let translations = [
            "en": "\"Connect\" = \"Connect\";\n\"Session %@: %lld\" = \"Session %@: %lld\";",
            "zh-Hans": "\"Connect\" = \"连接\";\n\"Session %@: %lld\" = \"会话 %@：%lld\";"
        ]
        for (code, contents) in translations {
            let folder = root.appendingPathComponent("\(code).lproj", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try contents.write(to: folder.appendingPathComponent("Localizable.strings"), atomically: true, encoding: .utf8)
        }
        let host = try #require(Bundle(url: root))
        #expect(SkydiveLanguage.system.bundle(in: host) === host)
        #if canImport(Darwin)
        // The system choice delegates lookup to the normal host bundle and locale.
        let systemBundle = SkydiveLanguage.system.bundle(in: host)
        #expect(String(localized: "Connect", bundle: systemBundle, locale: SkydiveLanguage.system.locale)
                == String(localized: "Connect", bundle: host, locale: .autoupdatingCurrent))
        #endif

        for (language, title, sentence) in [
            (SkydiveLanguage.english, "Connect", "Session A: 12"),
            (.simplifiedChinese, "连接", "会话 A：12")
        ] {
            let selected = language.bundle(in: host)
            #expect(selected.bundleURL.lastPathComponent == "\(language.rawValue).lproj")
            #expect(selected.localizedString(forKey: "Connect", value: nil, table: nil) == title)
            let format = selected.localizedString(forKey: "Session %@: %lld", value: nil, table: nil)
            let formatted = String(format: format, locale: language.locale, "A", Int64(12))
            #expect(formatted == sentence)
            #if canImport(Darwin)
            // Exercise the same typed interpolation used by the app.
            let name = "A"
            let count: Int64 = 12
            #expect(String(localized: "Connect", bundle: selected, locale: language.locale) == title)
            #expect(String(localized: "Session \(name): \(count)", bundle: selected, locale: language.locale) == sentence)
            #endif
            #expect(selected.localizedString(forKey: "Missing", value: "English fallback", table: nil) == "English fallback")
        }
    }
}
