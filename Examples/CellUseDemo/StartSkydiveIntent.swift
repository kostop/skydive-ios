import AppIntents
import Foundation
import Observation

// Handoff survives a cold launch in memory only. Never start sharing later
// from an old shortcut request or resume an explicitly paused session.
@MainActor @Observable final class SkydiveLaunch {
    static let shared = SkydiveLaunch()
    private(set) var pending: Date?
    @ObservationIgnored private var localReadyWaiters: [CheckedContinuation<Void, Never>] = []

    func request() { pending = Date() }

    func consume() -> Bool {
        guard let pending else { return false }
        self.pending = nil
        return (0...10).contains(-pending.timeIntervalSinceNow)
    }

    /// Unblocks any awaiting `StartSkydiveIntent` as soon as local phone control
    /// either becomes ready or stops trying, so a cellular-toggle Shortcut can
    /// immediately restore mobile data without a fragile hardcoded sleep.
    func resolveLocalReady() {
        let waiters = localReadyWaiters
        localReadyWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }

    func requestAndWaitForLocalControl(timeout: Duration = .seconds(15)) async {
        pending = Date()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                localReadyWaiters.append(cont)
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: timeout)
                    self?.resolveLocalReady()
                }
            }
        } onCancel: {
            Task { @MainActor in
                SkydiveLaunch.shared.resolveLocalReady()
            }
        }
    }

    /// Waits until outbound HTTPS to ChatGPT actually succeeds through the
    /// active route (Wi-Fi, 5G, or a system VPN like Clash Mi where
    /// `NWPathMonitor(requiredInterfaceType: .cellular)` stays unsatisfied).
    static func waitForInternet(timeout: Duration = .seconds(20)) async -> Bool {
        let probeURL = URL(string: "https://chatgpt.com/robots.txt")!
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline && !Task.isCancelled {
            let config = URLSessionConfiguration.ephemeral
            config.waitsForConnectivity = false
            config.timeoutIntervalForRequest = 2.5
            config.timeoutIntervalForResource = 3.0
            config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            let session = URLSession(configuration: config)
            var request = URLRequest(url: probeURL)
            request.httpMethod = "HEAD"
            request.timeoutInterval = 2.5
            request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
            let ok: Bool
            if let (_, response) = try? await session.data(for: request),
               response is HTTPURLResponse {
                ok = true
            } else {
                ok = false
            }
            session.invalidateAndCancel()
            if ok { return true }
            guard !Task.isCancelled, ContinuousClock.now < deadline else { break }
            try? await Task.sleep(for: .milliseconds(400))
        }
        return false
    }
}

struct StartSkydiveIntent: AppIntent {
    static let title: LocalizedStringResource = "Start Skydive"
    static let description = IntentDescription("Open Skydive and start sharing your screen and microphone with OpenAI using your sharing preferences.")
    static var supportedModes: IntentModes { .foreground(.immediate) }
    static var authenticationPolicy: IntentAuthenticationPolicy { .requiresLocalDeviceAuthentication }

    @MainActor func perform() async throws -> some IntentResult {
        await SkydiveLaunch.shared.requestAndWaitForLocalControl(timeout: .seconds(15))
        return .result()
    }
}

struct SkydiveShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: StartSkydiveIntent(), phrases: [
            "Start \(.applicationName)",
            "Start a session in \(.applicationName)"
        ], shortTitle: "Start Skydive", systemImageName: "waveform")
    }
}
