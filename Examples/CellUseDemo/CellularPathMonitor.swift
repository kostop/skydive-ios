import CellUse
import Network
import Observation

/// Passive route hints only. A VPN can hide the default route's physical
/// interface, so also ask Network for each interface independently.
@MainActor @Observable
final class CellularPathMonitor {
    private(set) var path: CellularBootstrap.Path = .unknown
    @ObservationIgnored private var sources: Sources?

    init() {}

    func start() {
        guard sources == nil else { return }
        let sources = Sources()
        self.sources = sources
        for monitor in [sources.route, sources.wifi, sources.cellular] {
            let id = ObjectIdentifier(monitor)
            monitor.pathUpdateHandler = { [weak self, weak sources] _ in
                MainActor.assumeIsolated {
                    guard let self, let sources, self.sources === sources else { return }
                    sources.reported.insert(id)
                    self.refresh()
                }
            }
            monitor.start(queue: .main)
        }
    }

    func stop() {
        sources?.route.cancel()
        sources?.wifi.cancel()
        sources?.cellular.cancel()
        sources = nil
        path = .unknown
    }

    func refresh() {
        // currentPath can look unsatisfied before the first callback. Never
        // consume a pending request on those initial placeholder values.
        guard let sources, sources.reported.count == 3 else { return }
        let route = sources.route.currentPath
        let wifi = sources.wifi.currentPath
        let cellular = sources.cellular.currentPath
        if uses(.wifi, on: wifi) || uses(.wifi, on: route) {
            path = .wifi
        } else if uses(.cellular, on: cellular) || uses(.cellular, on: route) {
            path = .cellular
        } else if route.status == .unsatisfied, wifi.status == .unsatisfied, cellular.status == .unsatisfied {
            path = .offline
        } else {
            // A tunnel-only route or a path requiring connection is ambiguous.
            path = .unknown
        }
    }

    private func uses(_ type: NWInterface.InterfaceType, on path: NWPath) -> Bool {
        path.status == .satisfied && path.usesInterfaceType(type)
    }

    @MainActor private final class Sources {
        let route = NWPathMonitor()
        let wifi = NWPathMonitor(requiredInterfaceType: .wifi)
        let cellular = NWPathMonitor(requiredInterfaceType: .cellular)
        var reported = Set<ObjectIdentifier>()
    }
}
