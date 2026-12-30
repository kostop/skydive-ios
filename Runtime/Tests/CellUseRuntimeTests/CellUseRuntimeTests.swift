import CoreGraphics
import DeviceHubClient
import DeviceHubCore
import Foundation
import Network
import CellUse
import CellUseRuntime
import Testing

private actor Commands {
    var values: [DeviceCommand] = []
    func record(_ value: DeviceCommand) { values.append(value) }
}

private func session(_ commands: Commands) -> DeviceSession {
    DeviceSession(id: DeviceSessionID(rawValue: UUID()), device: DeviceSummary(
        id: DeviceID(rawValue: "fixture"), name: "Fixture", productType: "Fixture",
        operatingSystemVersion: nil, pairingState: .paired, reachability: .reachable),
        events: AsyncThrowingStream { $0.finish() }, frames: AsyncStream { $0.finish() },
        command: { await commands.record($0) }, disconnect: {})
}

private func frame(_ generation: UUID) throws -> RemoteDisplayFrame {
    let context = try #require(CGContext(data: nil, width: 100, height: 200,
        bitsPerComponent: 8, bytesPerRow: 400, space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    let image = try #require(context.makeImage())
    return RemoteDisplayFrame(metadata: .screenshot(ScreenshotMetadata(
        generation: SessionGeneration(rawValue: generation), receivedAt: Date(),
        pixelSize: PixelSize(width: 100, height: 200), orientation: .portrait)), image: image)
}

private func configuration() -> PhoneActionRunner.Configuration {
    var config = PhoneActionRunner.Configuration()
    config.initialDelay = 0.001; config.requiredFrames = 1; config.afterTapDelay = 0.001
    return config
}

@Test @MainActor func runtimeRejectsForeignSessionFramesThenDeliversFromOwnedSession() async throws {
    let commands = Commands(), native = session(Commands())
    // Use one observable transport for the test runtime.
    let owned = session(commands)
    let runtime = CellUseRuntime(runID: UUID(), session: owned,
        agent: ScriptedPhoneAgent(actions: [.tap(x: 0.25, y: 0.75), .finish]), configuration: configuration())
    runtime.start(at: ProcessInfo.processInfo.systemUptime - 0.01)
    runtime.receive(try frame(native.id.rawValue), inputReady: true)
    #expect(runtime.snapshot.observations.isEmpty)
    runtime.receive(try frame(owned.id.rawValue), inputReady: true)
    for _ in 0..<100 where runtime.snapshot.acceptedInputCount == 0 { try await Task.sleep(for: .milliseconds(5)) }
    let recorded = await commands.values
    #expect(recorded == [.tap(TargetPixelPoint(x: 25, y: 150))])
    #expect(runtime.snapshot.acceptedInputCount == 1)
    runtime.receive(try frame(owned.id.rawValue), inputReady: true)
    for _ in 0..<100 where runtime.snapshot.status != .completed { try await Task.sleep(for: .milliseconds(5)) }
    #expect(runtime.snapshot.status == .completed)
    runtime.cancel("testEnded", notify: false)
    await owned.disconnect(); await native.disconnect()
}

@Test @MainActor func rawScreenshotNeverInjectsKeyboardOrPowerEvents() async throws {
    let commands = Commands()
    let owned = session(commands)
    await #expect(throws: PhoneInputDelivery.Failure.self) {
        try await CellUseRuntime.deliver(.button(.screenshot), width: 100, height: 200, to: owned)
    }
    #expect(await commands.values.isEmpty)
    await owned.disconnect()
}

private actor DelayedAgent: PhoneAgent {
    private var continuation: CheckedContinuation<Void, Never>?
    var requested = false
    func nextAction(for observation: PhoneObservation) async throws -> PhoneDecision {
        await withCheckedContinuation { continuation = $0; requested = true }
        // Deliberately ignores task cancellation to emulate a late provider.
        return PhoneDecision(observation: observation, action: .typeText("do not type"))
    }
    func reply() { continuation?.resume(); continuation = nil }
}

@Test @MainActor func cancelledRuntimeRejectsLateProviderReply() async throws {
    let commands = Commands(), agent = DelayedAgent()
    let owned = session(commands)
    let runtime = CellUseRuntime(runID: UUID(), session: owned, agent: agent, configuration: configuration())
    runtime.start(at: ProcessInfo.processInfo.systemUptime - 0.01)
    runtime.receive(try frame(owned.id.rawValue), inputReady: true)
    for _ in 0..<100 {
        if await agent.requested { break }
        try await Task.sleep(for: .milliseconds(5))
    }
    let requested = await agent.requested
    #expect(requested)
    runtime.cancel("hostStopped")
    await agent.reply()
    try await Task.sleep(for: .milliseconds(30))
    let recorded = await commands.values
    #expect(recorded.isEmpty && runtime.snapshot.inputs.isEmpty)
    #expect(runtime.snapshot.stopReason == "hostStopped")
    await owned.disconnect()
}

private final class MockKeyboardPeer: @unchecked Sendable {
    enum Control: Equatable, Sendable {
        case welcome(sessionActive: Bool, testMode: Bool)
        case nextKeyboard(hasValidID: Bool)
    }

    private let queue = DispatchQueue(label: "test.mock.keyboard.peer")
    private var connection: NWConnection?
    private var buffer = Data()
    private var inserted: [String] = []
    private var controls: [Control] = []
    private let lock = NSLock()

    var receivedTexts: [String] {
        lock.lock(); defer { lock.unlock() }
        return inserted
    }

    var receivedControls: [Control] {
        lock.lock(); defer { lock.unlock() }
        return controls
    }

    func start(port: UInt16) {
        lock.lock()
        defer { lock.unlock() }
        guard connection == nil else { return }
        let nwPort = NWEndpoint.Port(rawValue: port)!
        let conn = NWConnection(host: .ipv4(.loopback), port: nwPort, using: .tcp)
        connection = conn
        conn.stateUpdateHandler = { [weak self, weak conn] state in
            guard let self, let conn else { return }
            if case .ready = state {
                let hello = Data("{\"type\":\"hello\",\"id\":\"mock-1\",\"fullAccess\":true}\n".utf8)
                conn.send(content: hello, completion: .contentProcessed { _ in })
                self.readLoop(on: conn)
            }
        }
        conn.start(queue: queue)
    }

    func stop() {
        lock.lock(); defer { lock.unlock() }
        connection?.cancel()
    }

    private func readLoop(on conn: NWConnection) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.buffer.append(data)
                while let nl = self.buffer.firstIndex(of: 0x0A) {
                    let line = self.buffer.subdata(in: self.buffer.startIndex..<nl)
                    self.buffer.removeSubrange(self.buffer.startIndex...nl)
                    guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
                    switch obj["type"] as? String {
                    case "welcome":
                        guard let sessionActive = obj["sessionActive"] as? Bool,
                              let testMode = obj["testMode"] as? Bool else { continue }
                        self.lock.lock()
                        self.controls.append(.welcome(sessionActive: sessionActive, testMode: testMode))
                        self.lock.unlock()
                    case "nextKeyboard":
                        let id = (obj["id"] as? String).flatMap { UUID(uuidString: $0) }
                        self.lock.lock()
                        self.controls.append(.nextKeyboard(hasValidID: id != nil))
                        self.lock.unlock()
                    case "insert":
                        guard let id = obj["id"] as? String, let text = obj["text"] as? String else { continue }
                        self.lock.lock()
                        self.inserted.append(text)
                        self.lock.unlock()
                        if var ack = try? JSONSerialization.data(withJSONObject: ["type": "ack", "id": id, "ok": true]) {
                            ack.append(0x0A)
                            conn.send(content: ack, completion: .contentProcessed { _ in })
                        }
                    default:
                        break
                    }
                }
            }
            if !isComplete && error == nil {
                self.readLoop(on: conn)
            }
        }
    }
}

@Test @MainActor func keyboardBridgeDeliversUnicodeOverLoopbackAndFallsBackToHidWhenDisconnected() async throws {
    let bridge = SkydiveKeyboardBridge(port: 0)
    defer { bridge.stop() }
    let port = try #require(await bridge.startAndWaitForPort(timeout: .seconds(3)))
    #expect(port > 0)

    let peer = MockKeyboardPeer()
    defer { peer.stop() }
    peer.start(port: port)

    let connected = await bridge.waitUntilConnected(timeout: .seconds(3))
    #expect(connected)

    let commands = Commands()
    let owned = session(commands)
    defer { Task { await owned.disconnect() } }

    let sample = "你好世界 Hello 123\n第二行 🚀"
    try await CellUseRuntime.deliverText(sample, to: owned, bridge: bridge, allowKeyboardSwitch: false)
    #expect(peer.receivedTexts == [sample])
    #expect(bridge.diagnostics().lastSwitchOutcome == "already_connected")
    #expect(await commands.values.isEmpty)

    // When the keyboard extension is disconnected, pure ASCII falls back cleanly to HID key taps.
    peer.stop()
    for _ in 0..<40 where bridge.isConnected { try await Task.sleep(for: .milliseconds(25)) }
    #expect(!bridge.isConnected)
    try await CellUseRuntime.deliverText("ab\n", to: owned, bridge: bridge, allowKeyboardSwitch: false)
    let fallback = await commands.values
    #expect(fallback == [
        .keyTap(.character("a"), modifiers: []),
        .keyTap(.character("b"), modifiers: []),
        .keyTap(.return, modifiers: []),
        .releaseAllInput,
    ])
}

@Test func keyboardBridgeReturnsToNextKeyboardOnlyOutsideTestMode() async throws {
    let bridge = SkydiveKeyboardBridge(port: 0)
    defer { bridge.stop() }
    let port = try #require(await bridge.startAndWaitForPort())

    let peer = MockKeyboardPeer()
    defer { peer.stop() }
    peer.start(port: port)
    try #require(await bridge.waitUntilConnected(timeout: .seconds(2)))

    bridge.setTestMode(true)
    bridge.setSessionActive(true)
    bridge.setSessionActive(false)
    // The insert ACK comes after the peer reads all previously sent control lines.
    try await bridge.insertText("Local test")
    let duringTest = peer.receivedControls
    #expect(duringTest == [
        .welcome(sessionActive: false, testMode: false),
        .welcome(sessionActive: false, testMode: true),
        .welcome(sessionActive: true, testMode: true),
        .welcome(sessionActive: false, testMode: true),
    ])

    bridge.setTestMode(false)
    bridge.setSessionActive(true)
    bridge.setSessionActive(false)
    try await bridge.insertText("Wire barrier")
    #expect(Array(peer.receivedControls.dropFirst(duringTest.count)) == [
        .welcome(sessionActive: false, testMode: false),
        .welcome(sessionActive: true, testMode: false),
        .nextKeyboard(hasValidID: true),
        .welcome(sessionActive: false, testMode: false),
    ])
}

@Test func keyboardBridgeRebindPreservesActivePeerAndAcceptsNewPeerAfterStop() async throws {
    let bridge = SkydiveKeyboardBridge(port: 0)
    defer { bridge.stop() }
    let initial = bridge.diagnostics()
    #expect(!initial.isConnected && !initial.hasEverConnected)
    #expect(initial.boundPort == 0)
    #expect(initial.lastSwitchOutcome == "none")

    let port = try #require(await bridge.startAndWaitForPort(timeout: .seconds(3)))
    let peer = MockKeyboardPeer()
    defer { peer.stop() }
    peer.start(port: port)
    try #require(await bridge.waitUntilConnected(timeout: .seconds(3)))

    bridge.rebindIfNeeded()
    bridge.recordSwitchOutcome("switched_depth_3")
    let connected = bridge.diagnostics()
    #expect(connected.isConnected && connected.hasEverConnected)
    #expect(connected.boundPort == port)
    #expect(connected.lastSwitchOutcome == "switched_depth_3")
    try await bridge.insertText("active")
    #expect(peer.receivedTexts == ["active"])

    bridge.stop()
    let stopped = bridge.diagnostics()
    #expect(!stopped.isConnected && stopped.hasEverConnected)
    #expect(stopped.boundPort == 0)
    #expect(stopped.lastSwitchOutcome == "switched_depth_3")

    bridge.rebindIfNeeded()
    bridge.setSessionActive(true)
    let deadline = ContinuousClock.now.advanced(by: .seconds(3))
    while bridge.boundPort == 0 && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(15))
    }
    let reboundPort = bridge.boundPort
    try #require(reboundPort != 0)
    let newPeer = MockKeyboardPeer()
    defer { newPeer.stop() }
    newPeer.start(port: reboundPort)
    try #require(await bridge.waitUntilConnected(timeout: .seconds(3)))
    try await bridge.insertText("rebound")
    #expect(newPeer.receivedTexts == ["rebound"])
}

@Test(arguments: 2...5)
func keyboardSwitchScheduleReachesEveryKeyboardUnderEachCycleOrder(count: Int) {
    // Simulate each keyboard at every possible offset both with and without a cached depth.
    let preferredDepths: [Int?] = [nil] + (1..<count).map(Optional.some)
    for preferredDepth in preferredDepths {
        let schedule = CellUseRuntime.keyboardSwitchSchedule(keyboardCount: count, preferredDepth: preferredDepth)
        if let preferredDepth { #expect(schedule.first == preferredDepth) }
        for target in 1..<count {
            // Fixed (Settings) order: offsets accumulate around the ring.
            var position = 0
            var reachedFixed = false
            // Recent-use order: depth d selects the d-th most recently used keyboard.
            var recent = Array(0..<count)
            var reachedRecent = false
            // Reset after detach: every attempt starts from the original keyboard.
            var reachedReset = false
            for depth in schedule {
                position = (position + depth) % count
                if position == target { reachedFixed = true }
                let chosen = recent.remove(at: depth)
                recent.insert(chosen, at: 0)
                if chosen == target { reachedRecent = true }
                if depth == target { reachedReset = true }
            }
            #expect(reachedFixed, "fixed order: \(count) keyboards, target \(target), schedule \(schedule)")
            #expect(reachedRecent, "recent order: \(count) keyboards, target \(target), schedule \(schedule)")
            #expect(reachedReset, "reset order: \(count) keyboards, target \(target), schedule \(schedule)")
        }
    }
}

@Test func keyboardSwitchScheduleUsesCompactFourKeyboardCycleAndIgnoresInvalidDepth() {
    #expect(CellUseRuntime.keyboardSwitchSchedule(keyboardCount: 4, preferredDepth: nil) == [1, 1, 2, 3])
    #expect(CellUseRuntime.keyboardSwitchSchedule(keyboardCount: 5, preferredDepth: nil) == [1, 2, 4, 3, 4])
    #expect(CellUseRuntime.keyboardSwitchSchedule(keyboardCount: 3, preferredDepth: 9) == [1, 1, 2])

    // Verify that bumping count -> count + 1 still covers the unbumped actual keyboard ring.
    for (effective, actual) in [(4, 3), (5, 4)] {
        for preferred in ([nil] + (1..<effective).map(Optional.some)) {
            let schedule = CellUseRuntime.keyboardSwitchSchedule(keyboardCount: effective, preferredDepth: preferred)
            for target in 1..<actual {
                var pos = 0
                var recent = Array(0..<actual)
                var rf = false, rr = false, r0 = false
                for d in schedule {
                    pos = (pos + d) % actual
                    if pos == target { rf = true }
                    let idx = d % actual
                    let chosen = recent.remove(at: idx)
                    recent.insert(chosen, at: 0)
                    if chosen == target { rr = true }
                    if idx == target { r0 = true }
                }
                #expect(rf && rr && r0, "effective \(effective) vs actual \(actual), target \(target), preferred \(String(describing: preferred))")
            }
        }
    }
}

@Test @MainActor func keyboardAutoSwitchDetachesVirtualHidBeforeWaitingForExtension() async throws {
    let bridge = SkydiveKeyboardBridge(port: 0)
    defer { bridge.stop() }
    _ = try #require(await bridge.startAndWaitForPort(timeout: .seconds(3)))

    let commands = Commands()
    let peerBox = MockKeyboardPeer()
    defer { peerBox.stop() }

    // Simulate iOS: the keyboard extension only boots and connects AFTER ReleaseAllInput
    // detaches the virtual USB HID keyboard so the soft keyboard reappears.
    let owned = DeviceSession(
        id: DeviceSessionID(rawValue: UUID()),
        device: DeviceSummary(
            id: DeviceID(rawValue: "fixture-switch"),
            name: "FixtureSwitch",
            productType: "Fixture",
            operatingSystemVersion: nil,
            pairingState: .paired,
            reachability: .reachable
        ),
        events: AsyncThrowingStream { $0.finish() },
        frames: AsyncStream { $0.finish() },
        command: { cmd in
            await commands.record(cmd)
            if cmd == .releaseAllInput, let port = await bridge.startAndWaitForPort(timeout: .seconds(3)) {
                peerBox.start(port: port)
            }
        },
        disconnect: {}
    )
    defer { Task { await owned.disconnect() } }

    let sample = "你好世界测试文本"
    try await CellUseRuntime.deliverText(sample, to: owned, bridge: bridge, allowKeyboardSwitch: true)
    #expect(peerBox.receivedTexts == [sample])
    let recorded = await commands.values
    // Expect Ctrl+Space press -> Ctrl+Space release -> ReleaseAllInput (before waiting) -> final ReleaseAllInput.
    let firstRelease = try #require(recorded.firstIndex(of: .releaseAllInput))
    try #require(firstRelease >= 2)
    #expect(recorded[0] == .key(KeyCommand(key: .space, phase: .press, modifiers: [.control])))
    #expect(recorded[firstRelease - 1] == .key(KeyCommand(key: .space, phase: .release, modifiers: [.control])))
    #expect(recorded.last == .releaseAllInput)
    #expect(bridge.diagnostics().lastSwitchOutcome == "switched_depth_\(firstRelease - 1)")
}
