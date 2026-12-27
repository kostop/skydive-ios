import PhoneProbeCore
import SkydiveLocalization
import SwiftUI
import UIKit

@main
struct PhoneProbeApp: App {
    @AppStorage(SkydiveLanguage.preferenceKey) private var language: SkydiveLanguage = .system

    init() {
        SessionActivity.clearPreviousSessions()
        ContinuedWork.shared.prepareConfiguration()
    }
    var body: some Scene {
        WindowGroup {
            GlideHome(language: $language)
                .environment(\.locale, language.locale)
        }
    }
}
