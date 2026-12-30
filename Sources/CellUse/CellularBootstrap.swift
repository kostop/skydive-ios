/// One local connection attempt per explicit user request. Network paths are
/// hints for when to start, never evidence that screen and input are ready.
public enum CellularBootstrap {
    public enum Path: Sendable, Equatable {
        case wifi, cellular, offline, unknown
    }

    public enum Event: Sendable, Equatable {
        case begin, update, tryNow
    }

    public enum Decision: Sendable, Equatable {
        case ignore, wait, connect, reuse
    }

    public struct Gate: Sendable, Equatable {
        public private(set) var isWaiting = false

        public init() {}

        public mutating func cancel() {
            isWaiting = false
        }

        /// Only a user action may begin a flow. Consume it before the caller
        /// starts asynchronous work so path changes cannot trigger a retry.
        public mutating func decide(_ event: Event, path: Path, ready: Bool) -> Decision {
            guard event == .begin || isWaiting else { return .ignore }
            if ready {
                isWaiting = false
                return .reuse
            }
            if event == .tryNow || path == .offline || path == .wifi {
                isWaiting = false
                return .connect
            }
            isWaiting = true
            return .wait
        }
    }
}
