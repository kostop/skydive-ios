import AppIntents
import Foundation
import Network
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

    /// Waits for either Wi-Fi or Cellular internet to become satisfied.
    /// Returns immediately (~1 ms) when already online; when launched offline by
    /// a cellular-toggle Shortcut, waits up to `timeout` for mobile data to return.
    static func waitForInternet(timeout: Duration = .seconds(20)) async -> Bool {
        await InternetWaiter().wait(timeout: timeout)
    }
}

@MainActor
private final class InternetWaiter {
    private let wifi = NWPathMonitor(requiredInterfaceType: .wifi)
    private let cellular = NWPathMonitor(requiredInterfaceType: .cellular)
    private var continuation: CheckedContinuation<Bool, Never>?
    private var timer: Task<Void, Never>?
    private var sawOffline = false
    private var settling = false
    private var wifiReported = false
    private var cellularReported = false
    private var wifiOnline = false
    private var cellularOnline = false

    func wait(timeout: Duration) async -> Bool {
        await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                self.continuation = cont
                self.wifi.pathUpdateHandler = { [weak self] path in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.wifiReported = true
                        self.wifiOnline = path.status == .satisfied && path.usesInterfaceType(.wifi)
                        self.evaluate()
                    }
                }
                self.cellular.pathUpdateHandler = { [weak self] path in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.cellularReported = true
                        self.cellularOnline = path.status == .satisfied && path.usesInterfaceType(.cellular)
                        self.evaluate()
                    }
                }
                self.wifi.start(queue: .main)
                self.cellular.start(queue: .main)
                self.timer = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: timeout)
                    self?.finish(false)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.finish(false)
            }
        }
    }

    private func evaluate() {
        guard !settling else { return }
        if wifiOnline || cellularOnline {
            if sawOffline {
                settling = true
                timer?.cancel()
                wifi.cancel()
                cellular.cancel()
                timer = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .milliseconds(600))
                    self?.finish(true)
                }
            } else {
                finish(true)
            }
            return
        }
        if wifiReported && cellularReported {
            sawOffline = true
        }
    }

    private func finish(_ result: Bool) {
        timer?.cancel()
        timer = nil
        wifi.cancel()
        cellular.cancel()
        if let cont = continuation {
            continuation = nil
            cont.resume(returning: result)
        }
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
