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
    private let queue = DispatchQueue(label: "test.mock.keyboard.peer")
    private let conn: NWConnection
    private var buffer = Data()
    private var inserted: [String] = []
    private var started = false
    private let lock = NSLock()

    init(port: UInt16) {
        let nwPort = NWEndpoint.Port(rawValue: port)!
        conn = NWConnection(host: .ipv4(.loopback), port: nwPort, using: .tcp)
    }

    var receivedTexts: [String] {
        lock.lock(); defer { lock.unlock() }
        return inserted
    }

    func start() {
        lock.lock()
        if started {
            lock.unlock()
            return
        }
        started = true
        lock.unlock()
        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            if case .ready = state {
                let hello = Data("{\"type\":\"hello\",\"id\":\"mock-1\",\"fullAccess\":true}\n".utf8)
                self.conn.send(content: hello, completion: .contentProcessed { _ in })
                self.readLoop()
            }
        }
        conn.start(queue: queue)
    }

    func stop() {
        conn.cancel()
    }

    private func readLoop() {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.buffer.append(data)
                while let nl = self.buffer.firstIndex(of: 0x0A) {
                    let line = self.buffer.subdata(in: self.buffer.startIndex..<nl)
                    self.buffer.removeSubrange(self.buffer.startIndex...nl)
                    if let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                       obj["type"] as? String == "insert",
                       let id = obj["id"] as? String,
                       let text = obj["text"] as? String {
                        self.lock.lock()
                        self.inserted.append(text)
                        self.lock.unlock()
                        if var ack = try? JSONSerialization.data(withJSONObject: ["type": "ack", "id": id, "ok": true]) {
                            ack.append(0x0A)
                            self.conn.send(content: ack, completion: .contentProcessed { _ in })
                        }
                    }
                }
            }
            if !isComplete && error == nil {
                self.readLoop()
            }
        }
    }
}

@Test @MainActor func keyboardBridgeDeliversUnicodeOverLoopbackAndFallsBackToHidWhenDisconnected() async throws {
    let bridge = SkydiveKeyboardBridge(port: 0)
    defer { bridge.stop() }
    let port = try #require(await bridge.startAndWaitForPort(timeout: .seconds(3)))
    #expect(port > 0)

    let peer = MockKeyboardPeer(port: port)
    defer { peer.stop() }
    peer.start()

    let connected = await bridge.waitUntilConnected(timeout: .seconds(3))
    #expect(connected)

    let commands = Commands()
    let owned = session(commands)
    defer { Task { await owned.disconnect() } }

    let sample = "你好世界 Hello 123\n第二行 🚀"
    try await CellUseRuntime.deliverText(sample, to: owned, bridge: bridge, allowKeyboardSwitch: false)
    #expect(peer.receivedTexts == [sample])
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

@Test func keyboardSwitchScheduleReachesEveryKeyboardUnderEachCycleOrder() {
    // Simulate N keyboards with Skydive at every possible offset from the start keyboard.
    for count in 2...5 {
        let schedule = CellUseRuntime.keyboardSwitchSchedule(keyboardCount: count, preferredDepth: nil)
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
    #expect(CellUseRuntime.keyboardSwitchSchedule(keyboardCount: 3, preferredDepth: 2).first == 2)
    #expect(CellUseRuntime.keyboardSwitchSchedule(keyboardCount: 3, preferredDepth: 9) == [1, 1, 2])
}

@Test @MainActor func keyboardAutoSwitchDetachesVirtualHidBeforeWaitingForExtension() async throws {
    let bridge = SkydiveKeyboardBridge(port: 0)
    defer { bridge.stop() }
    let port = try #require(await bridge.startAndWaitForPort(timeout: .seconds(3)))
    #expect(port > 0)

    let commands = Commands()
    let peerBox = MockKeyboardPeer(port: port)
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
            if cmd == .releaseAllInput {
                peerBox.start()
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
    #expect(firstRelease >= 2)
    #expect(recorded[0] == .key(KeyCommand(key: .space, phase: .press, modifiers: [.control])))
    #expect(recorded[1] == .key(KeyCommand(key: .space, phase: .release, modifiers: [.control])))
}
