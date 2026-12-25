import DeviceHubClient
import DeviceHubCore
import DeviceHubMedia
import Foundation
import ImageIO
import CellUse
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit
#endif

/// Platform adapter: native screenshots and HID delivery, independent of the
/// provider's decision policy. No network connection is created by this adapter.
@MainActor
public final class CellUseRuntime {
    public private(set) var snapshot: PhoneActionRunner.Snapshot
    public var onUpdate: ((PhoneActionRunner.Snapshot) -> Void)?
    public var onObservation: ((RemoteDisplayFrame, PhoneActionRunner.Snapshot) -> Void)?
    public var onEnded: (() -> Void)?
    private var runner: PhoneActionRunner
    private let agent: any PhoneAgent
    private let session: DeviceSession
    private var agentTask: Task<Void, Never>?
    private var watchdog: Task<Void, Never>?
    private var endedNotified = false
    private var latestFrame: RemoteDisplayFrame?
    private var currentInputReady = false
    public var runID: UUID { snapshot.runID }
    public var active: Bool { runner.active || snapshot.status == .idle }

    public init(runID: UUID, session: DeviceSession, agent: any PhoneAgent,
                configuration: PhoneActionRunner.Configuration = .init()) {
        self.runner = PhoneActionRunner(runID: runID, configuration: configuration)
        self.snapshot = runner.snapshot
        self.session = session; self.agent = agent
    }

    public func start(at time: Double = ProcessInfo.processInfo.systemUptime) {
        guard runner.snapshot.status == .idle else { return }
        SkydiveKeyboardBridge.shared.start()
        SkydiveKeyboardBridge.shared.setSessionActive(true)
        runner.start(at: time)
        publish()
        watchdog = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
                guard let self else { return }
                self.runner.tick(at: ProcessInfo.processInfo.systemUptime)
                self.publish()
                if !self.runner.active { self.finishIfNeeded(); return }
            }
        }
    }

    public func cancel(_ reason: String, notify: Bool = true) {
        runner.stop(reason)
        agentTask?.cancel(); watchdog?.cancel()
        publish()
        if notify { finishIfNeeded() }
    }

    public func receive(_ frame: RemoteDisplayFrame, inputReady: Bool) {
        guard runner.active, frame.metadata.generation.rawValue == session.id.rawValue else { return }
        latestFrame = frame
        currentInputReady = inputReady
        let now = ProcessInfo.processInfo.systemUptime
        let age = Date().timeIntervalSince(frame.metadata.receivedAt)
        let metadata = PhoneFrame(runID: runID, width: frame.image.width, height: frame.image.height,
                                  capturedAt: now - age, portrait: frame.metadata.orientation == .portrait)
        let request = runner.offer(metadata, inputReady: inputReady, now: now)
        publish()
        guard request else { finishIfNeeded(); return }
        guard let png = Self.encodePNG(frame) else { cancel("screenshotEncodingFailed"); return }
        runner.noteScreenshotBytes(png.count, observationID: metadata.id)
        onObservation?(frame, runner.snapshot)
        let observation = PhoneObservation(frame: metadata, screenshotPNG: png,
            decisionIndex: runner.snapshot.observations.count - 1,
            acceptedTapCount: runner.snapshot.acceptedTapCount, acceptedInputCount: runner.snapshot.acceptedInputCount)
        publish()
        agentTask = Task { [weak self, agent] in
            do {
                let decision = try await agent.nextAction(for: observation)
                guard !Task.isCancelled, let self, self.runner.active else { return }
                if decision.action.isInput {
                    guard self.currentInputReady, let latest = self.latestFrame,
                          latest.metadata.orientation == .portrait,
                          latest.image.width == observation.frame.width,
                          latest.image.height == observation.frame.height,
                          (0...self.runner.configuration.maximumFrameAge).contains(Date().timeIntervalSince(latest.metadata.receivedAt)) else {
                        self.cancel("inputContextChanged"); return
                    }
                }
                let command = self.runner.resolve(decision, now: ProcessInfo.processInfo.systemUptime)
                self.publish()
                if let command {
                    do {
                        try await PhoneInputDelivery.deliver(command.action, contextIsValid: {
                            guard self.runner.active, self.currentInputReady, let latest = self.latestFrame else { return false }
                            return latest.metadata.orientation == .portrait && latest.image.width == command.imageWidth &&
                                latest.image.height == command.imageHeight &&
                                (0...self.runner.configuration.maximumFrameAge).contains(Date().timeIntervalSince(latest.metadata.receivedAt))
                        }, send: { event in
                            try await Self.deliver(event, width: command.imageWidth, height: command.imageHeight, to: self.session)
                        })
                        guard !Task.isCancelled else { return }
                        self.runner.acknowledge(command: command.id, accepted: true, now: ProcessInfo.processInfo.systemUptime)
                    } catch {
                        self.runner.acknowledge(command: command.id, accepted: false, now: ProcessInfo.processInfo.systemUptime)
                    }
                    self.publish()
                }
                self.finishIfNeeded()
            } catch {
                guard !Task.isCancelled, let self, self.runner.active else { return }
                self.cancel("agentFailed")
            }
        }
    }

    public func updateInputReadiness(_ ready: Bool) { currentInputReady = ready }

    private static var lastSwitchProbeFailureAt: Double = -.infinity

    public static func deliver(_ event: PhoneInputEvent, width: Int, height: Int, to session: DeviceSession) async throws {
        if case let .insertText(text) = event {
            try await deliverText(text, to: session, bridge: SkydiveKeyboardBridge.shared, allowKeyboardSwitch: true)
            return
        }
        try await session.command(nativeCommand(event, width: width, height: height))
    }

    public static func deliverText(
        _ text: String,
        to session: DeviceSession,
        bridge: SkydiveKeyboardBridge,
        allowKeyboardSwitch: Bool = true
    ) async throws {
        bridge.start()

        // 1. Fast path: Skydive Keyboard extension is already active on 127.0.0.1
        //    (or currently finishing boot right after tapping a text field).
        var ready = bridge.isConnected
        if !ready && allowKeyboardSwitch && bridge.hasEverConnected && shouldProbeCustomKeyboard() {
            ready = await bridge.waitUntilConnected(timeout: .milliseconds(320))
        }
        if ready {
            do {
                try await bridge.insertText(text)
                return
            } catch {
                // Connection dropped or timed out; fall through to switch/fallback.
            }
        }

        // 2. Auto-switch path: cycle keyboards via MRU-aware Ctrl+Space until Skydive Keyboard connects.
        let now = ProcessInfo.processInfo.systemUptime
        let shouldAttemptSwitch = allowKeyboardSwitch &&
            (bridge.hasEverConnected || (now - lastSwitchProbeFailureAt) >= 10) &&
            shouldProbeCustomKeyboard()
        if shouldAttemptSwitch {
            if await switchToSkydiveKeyboard(using: session, bridge: bridge) {
                lastSwitchProbeFailureAt = -.infinity
                do {
                    try await bridge.insertText(text)
                    // Detach the on-demand virtual USB keyboard immediately so iOS restores
                    // the soft keyboard and manual Globe (🌐) switcher right away.
                    try? await session.command(.releaseAllInput)
                    return
                } catch {
                    // Fall through to fallback below.
                }
            } else {
                lastSwitchProbeFailureAt = ProcessInfo.processInfo.systemUptime
                try? await session.command(.releaseAllInput)
            }
        }

        // 3. Graceful fallback (e.g. password fields where iOS forbids third-party keyboards,
        //    or before the user has enabled Skydive Keyboard in iOS Settings).
        if text.utf8.allSatisfy({ (32...126).contains($0) || $0 == 10 || $0 == 13 || $0 == 9 }) {
            for scalar in text.unicodeScalars {
                try Task.checkCancellation()
                if scalar.value == 10 {
                    try await session.command(.keyTap(.return, modifiers: []))
                } else if scalar.value == 13 {
                    continue
                } else if scalar.value == 9 {
                    try await session.command(.keyTap(.tab, modifiers: []))
                } else {
                    try await session.command(.keyTap(.character(Character(scalar)), modifiers: []))
                }
                try await Task.sleep(for: .milliseconds(35))
            }
            // Immediately detach the lazy virtual USB keyboard so iOS restores
            // the on-screen keyboard and Globe switcher right away.
            try? await session.command(.releaseAllInput)
            return
        }

        #if canImport(UIKit)
        UIPasteboard.general.string = text
        #endif
        try await Task.sleep(for: .milliseconds(100))
        try await session.command(.keyTap(.character("v"), modifiers: [.command]))
        try await Task.sleep(for: .milliseconds(120))
        try? await session.command(.releaseAllInput)
    }

    private static func shouldProbeCustomKeyboard() -> Bool {
        #if canImport(UIKit)
        if let keyboards = UserDefaults.standard.array(forKey: "AppleKeyboards") as? [String], !keyboards.isEmpty {
            let mainID = Bundle.main.bundleIdentifier
            return keyboards.contains { entry in
                if let mainID, entry.hasPrefix(mainID) { return true }
                return entry.contains(".keyboard") || entry.localizedCaseInsensitiveContains("skydive")
            }
        }
        #endif
        return true
    }

    private static let preferredDepthKey = "skydive.keyboard.switchDepth"

    private static func installedKeyboardCount() -> Int? {
        #if canImport(UIKit)
        if let keyboards = UserDefaults.standard.array(forKey: "AppleKeyboards") as? [String], !keyboards.isEmpty {
            return keyboards.count
        }
        #endif
        return nil
    }

    /// Ctrl+Space depths to try, in order, until SkydiveKeyboard connects.
    ///
    /// Each attempt starts from wherever the previous one left the keyboard. iOS may
    /// order the switcher by recent use, by the Settings list, or reset after the
    /// virtual keyboard detaches. Escalating depths alone (1, 2, 3…) skip a slot under
    /// fixed-order cycling: with 3 keyboards the cumulative offsets 1, 3, 6 never reach
    /// offset 2, so the switch bounces between the other two. Single steps first cover
    /// fixed-order cycling; the escalating tail covers recent-use order and reset.
    nonisolated public static func keyboardSwitchSchedule(keyboardCount: Int?, preferredDepth: Int?) -> [Int] {
        let count = min(max(keyboardCount ?? 4, 2), 5)
        var schedule = Array(repeating: 1, count: count - 1)
        if count > 2 { schedule += Array(2...(count - 1)) }
        if let preferredDepth, (1...(count - 1)).contains(preferredDepth) {
            schedule.insert(preferredDepth, at: 0)
        }
        return schedule
    }

    private static func switchToSkydiveKeyboard(
        using session: DeviceSession,
        bridge: SkydiveKeyboardBridge
    ) async -> Bool {
        let stored = UserDefaults.standard.integer(forKey: preferredDepthKey)
        let schedule = keyboardSwitchSchedule(keyboardCount: installedKeyboardCount(),
                                              preferredDepth: stored > 0 ? stored : nil)
        for (attempt, depth) in schedule.enumerated() {
            if Task.isCancelled { return false }
            if bridge.isConnected { return true }
            do {
                // First Ctrl+Space Down holds Left Control and taps Space cleanly.
                try await session.command(.key(KeyCommand(key: .space, phase: .press, modifiers: [.control])))
                if depth == 1 {
                    try await Task.sleep(for: .milliseconds(70))
                } else {
                    // Wait for iOS Input Switcher HUD to appear while Left Control stays held,
                    // then pulse Space once per additional MRU slot.
                    try await Task.sleep(for: .milliseconds(260))
                    for _ in 2...depth {
                        try await session.command(.key(KeyCommand(key: .space, phase: .press, modifiers: [.control])))
                        try await Task.sleep(for: .milliseconds(150))
                    }
                }
                try await session.command(.key(KeyCommand(key: .space, phase: .release, modifiers: [.control])))
                // Detach the lazy virtual USB HID keyboard immediately before waiting:
                // while an external HID keyboard stays attached, iOS suppresses the on-screen
                // software keyboard and may not instantiate SkydiveKeyboard.appex.
                try? await session.command(.releaseAllInput)
            } catch {
                try? await session.command(.releaseAllInput)
                return false
            }
            // Allow cold-launching the SkydiveKeyboard extension once the soft keyboard returns.
            // Pressing again too early moves away from Skydive just as it finishes loading.
            if await bridge.waitUntilConnected(timeout: .milliseconds(attempt == 0 ? 1800 : 1400)) {
                UserDefaults.standard.set(depth, forKey: preferredDepthKey)
                return true
            }
        }
        UserDefaults.standard.removeObject(forKey: preferredDepthKey)
        return bridge.isConnected
    }

    private static func nativeModifiers(_ modifiers: PhoneKeyModifiers) -> KeyModifiers {
        var result: KeyModifiers = []
        if modifiers.contains(.command) { result.insert(.command) }
        if modifiers.contains(.control) { result.insert(.control) }
        if modifiers.contains(.option) { result.insert(.option) }
        if modifiers.contains(.shift) { result.insert(.shift) }
        return result
    }

    public static func nativeCommand(_ event: PhoneInputEvent, width: Int, height: Int) -> DeviceCommand {
        func point(_ x: Double, _ y: Double) -> TargetPixelPoint {
            TargetPixelPoint(x: x * Double(width), y: y * Double(height))
        }
        switch event {
        case let .tap(x, y): return .tap(point(x, y))
        case let .touch(x, y, phase):
            let nativePhase: TouchPhase = switch phase { case .began: .began; case .moved: .moved; case .ended: .ended }
            return .touch(TouchCommand(contactID: 0, point: point(x, y), phase: nativePhase))
        case let .character(character): return .keyTap(.character(character), modifiers: [])
        case let .modifiedCharacter(character, modifiers):
            return .keyTap(.character(character), modifiers: nativeModifiers(modifiers))
        case let .key(key, modifiers):
            let deviceKey: DeviceKey = switch key {
            case .delete: .delete
            case .downArrow: .downArrow
            case .escape: .escape
            case .leftArrow: .leftArrow
            case .returnKey: .return
            case .rightArrow: .rightArrow
            case .space: .space
            case .tab: .tab
            case .upArrow: .upArrow
            }
            return .keyTap(deviceKey, modifiers: nativeModifiers(modifiers))
        case let .button(button):
            let deviceButton: DeviceButton = switch button {
            case .home: .home
            case .volumeUp: .volumeUp
            case .volumeDown: .volumeDown
            case .mute: .mute
            case .siri: .siri
            }
            return .buttonTap(deviceButton)
        case let .insertText(text):
            #if canImport(UIKit)
            UIPasteboard.general.string = text
            #endif
            return .keyTap(.character("v"), modifiers: [.command])
        case .releaseAll: return .releaseAllInput
        }
    }

    private func publish() { snapshot = runner.snapshot; onUpdate?(snapshot) }

    private func finishIfNeeded() {
        guard [.completed, .stopped].contains(runner.snapshot.status), !endedNotified else { return }
        endedNotified = true
        SkydiveKeyboardBridge.shared.setSessionActive(false)
        watchdog?.cancel(); agentTask?.cancel()
        onEnded?()
    }

    private static func encodePNG(_ frame: RemoteDisplayFrame) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data as CFMutableData,
                UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, frame.image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}
