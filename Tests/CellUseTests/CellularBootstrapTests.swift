import Testing
@testable import CellUse

@Test func cellularBootstrapConsumesOneRequestAcrossPathFlaps() {
    var gate = CellularBootstrap.Gate()
    #expect(gate.decide(.update, path: .offline, ready: false) == .ignore)
    #expect(gate.decide(.begin, path: .cellular, ready: false) == .wait)
    #expect(gate.decide(.update, path: .unknown, ready: false) == .wait)
    #expect(gate.isWaiting)
    #expect(gate.decide(.update, path: .offline, ready: false) == .connect)
    #expect(!gate.isWaiting)
    for path in [CellularBootstrap.Path.cellular, .offline, .wifi] {
        #expect(gate.decide(.update, path: path, ready: false) == .ignore)
    }
    #expect(gate.decide(.tryNow, path: .cellular, ready: false) == .ignore)
    #expect(gate.decide(.begin, path: .offline, ready: false) == .connect)
}

@Test func cellularBootstrapAllowsWiFiWithoutWaitingForOffline() {
    var gate = CellularBootstrap.Gate()
    #expect(gate.decide(.begin, path: .wifi, ready: false) == .connect)
    #expect(gate.decide(.begin, path: .cellular, ready: false) == .wait)
    #expect(gate.decide(.update, path: .wifi, ready: false) == .connect)
}

@Test(arguments: [CellularBootstrap.Path.unknown, .cellular])
func cellularBootstrapManualOverrideRequiresPendingRequest(path: CellularBootstrap.Path) {
    var gate = CellularBootstrap.Gate()
    #expect(gate.decide(.begin, path: path, ready: false) == .wait)
    gate.cancel()
    #expect(gate.decide(.tryNow, path: path, ready: false) == .ignore)
    #expect(gate.decide(.update, path: .offline, ready: false) == .ignore)
    #expect(gate.decide(.begin, path: path, ready: false) == .wait)
    #expect(gate.decide(.tryNow, path: path, ready: false) == .connect)
    #expect(gate.decide(.update, path: .offline, ready: false) == .ignore)
}

@Test func cellularBootstrapReusesFreshSessionBeforeConsideringPathOrOverride() {
    var gate = CellularBootstrap.Gate()
    #expect(gate.decide(.begin, path: .cellular, ready: true) == .reuse)
    #expect(gate.decide(.update, path: .offline, ready: false) == .ignore)
    #expect(gate.decide(.begin, path: .unknown, ready: false) == .wait)
    #expect(gate.decide(.update, path: .offline, ready: true) == .reuse)
    #expect(gate.decide(.begin, path: .cellular, ready: false) == .wait)
    #expect(gate.decide(.tryNow, path: .cellular, ready: true) == .reuse)
    #expect(!gate.isWaiting)
}
