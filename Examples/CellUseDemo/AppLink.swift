import SkydiveLocalization
import UIKit

@MainActor final class PairedLauncher {
    private var pendingLaunch: UInt64?
    private(set) var pickupMs: Int?
    private(set) var serviceMs: Int?
    func cancelLaunch() {
        if let id = pendingLaunch { _ = skydive_launch_poll(id, true) }
        pendingLaunch = nil
    }

    // Launch any installed bundle ID via the paired app service, or open a Shortcut / URL.
    func openApp(_ app: QuickLaunch, valid: () -> Bool) async throws -> (Bool, GlideReport.LinkPath) {
        pickupMs = nil
        serviceMs = nil
        try Task.checkCancellation()
        guard valid() else { throw GlideError(String(localized: "Launch cancelled.", bundle: .skydive, locale: .skydive)) }
        switch app {
        case .shortcut(let name):
            let encoded = name.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? name
            guard let url = URL(string: "shortcuts://run-shortcut?name=\(encoded)") else {
                return (false, .launchRejected)
            }
            let opened = await UIApplication.shared.open(url, options: [:])
            return (opened, .alarmShortcut)
        case .url(let url):
            let opened = await UIApplication.shared.open(url, options: [:])
            return (opened, .foreground)
        case .bundle(let bundleID):
            guard skydive_launch_available() else { return (false, .serviceUnavailable) }
            let id = bundleID.withCString { skydive_launch_bundle($0) }
            guard id != 0 else { return (false, .launchExpired) }
            pendingLaunch = id
            defer {
                if pendingLaunch == id {
                    let pickup = skydive_launch_ms(id, false)
                    let service = skydive_launch_ms(id, true)
                    if pickup >= 0 { pickupMs = Int(pickup) }
                    if service >= 0 { serviceMs = Int(service) }
                    cancelLaunch()
                }
            }
            let deadline = ContinuousClock.now.advanced(by: .milliseconds(4000))
            while pendingLaunch == id && valid() {
                try Task.checkCancellation()
                switch skydive_launch_poll(id, false) {
                case 1: return (true, .paired)
                case -2: return (false, .serviceUnavailable)
                case -3: return (false, .launchRejected)
                case 0:
                    guard ContinuousClock.now < deadline else { return (false, .launchTimeout) }
                    try await Task.sleep(for: .milliseconds(10))
                case -4: return (false, .launchTimeout)
                default: return (false, .launchExpired)
                }
            }
            throw GlideError(String(localized: "Launch cancelled.", bundle: .skydive, locale: .skydive))
        }
    }
}
