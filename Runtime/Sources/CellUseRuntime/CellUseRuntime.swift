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
        let bridge = SkydiveKeyboardBridge.shared
        bridge.rebindIfNeeded()
        bridge.setSessionActive(true)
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
                            try await Self.deliver(
                                event,
                                width: command.imageWidth,
                                height: command.imageHeight,
                                to: self.session,
                                maxTotalDuration: .milliseconds(4500)
                            )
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

    public static func deliver(
        _ event: PhoneInputEvent,
        width: Int,
        height: Int,
        to session: DeviceSession,
        maxTotalDuration: Duration? = nil
    ) async throws {
        if case let .insertText(text) = event {
            try await deliverText(
                text,
                to: session,
                bridge: SkydiveKeyboardBridge.shared,
                allowKeyboardSwitch: true,
                maxTotalDuration: maxTotalDuration
            )
            return
        }
        try await session.command(nativeCommand(event, width: width, height: height))
    }

    public static func deliverText(
        _ text: String,
        to session: DeviceSession,
        bridge: SkydiveKeyboardBridge,
        allowKeyboardSwitch: Bool = true,
        maxTotalDuration: Duration? = nil
    ) async throws {
        let totalDeadline = maxTotalDuration.map { ContinuousClock.now.advanced(by: $0) }
        bridge.start()

        // 1. Fast path: Skydive Keyboard extension is already active on 127.0.0.1
        //    (or currently finishing boot right after tapping a text field).
        let canProbe = appleKeyboardsInfo().status != "not_found"
        var ready = bridge.isConnected
        if !ready && allowKeyboardSwitch && bridge.hasEverConnected && canProbe {
            ready = await bridge.waitUntilConnected(timeout: .milliseconds(320))
        }
        if ready {
            do {
                try await bridge.insertText(text)
                lastSwitchProbeFailureAt = -.infinity
                bridge.recordSwitchOutcome("already_connected")
                return
            } catch {
                // Connection dropped or timed out; fall through to switch/fallback.
            }
        }

        // 2. Auto-switch path: cycle keyboards via MRU-aware Ctrl+Space until Skydive Keyboard connects.
        let pureASCII = text.utf8.allSatisfy { (32...126).contains($0) || $0 == 10 || $0 == 13 || $0 == 9 }
        let hidChars = pureASCII ? text.unicodeScalars.filter { $0.value != 13 }.count : 0
        let hidEstimateMs = hidChars * 35 + 450
        #if canImport(UIKit)
        let canPopulateClipboard = true
        #else
        let canPopulateClipboard = false
        #endif
        // Under a tight delivery deadline on iOS, long ASCII strings would exceed the watchdog
        // if typed char-by-char via HID; reserve paste fallback instead so switching stays viable.
        let useHID = pureASCII && (!canPopulateClipboard || maxTotalDuration == nil || hidEstimateMs <= 1500)
        let fallbackReserve: Duration = useHID ? .milliseconds(hidEstimateMs) : .milliseconds(700)
        let ackReserve: Duration = .milliseconds(450)
        let switchBudget: Duration? = totalDeadline.map { deadline in
            ContinuousClock.now.duration(to: deadline) - fallbackReserve - ackReserve
        }

        let fallbackReason: String?
        if !allowKeyboardSwitch {
            fallbackReason = "switch_disabled"
        } else if !canProbe {
            fallbackReason = nil
        } else if let switchBudget, switchBudget < .milliseconds(700) {
            fallbackReason = "budget"
        } else if ProcessInfo.processInfo.systemUptime - lastSwitchProbeFailureAt < (bridge.hasEverConnected ? 4 : 10) {
            fallbackReason = "cooldown"
        } else {
            if let outcome = await switchToSkydiveKeyboard(
                using: session,
                bridge: bridge,
                maxDuration: switchBudget
            ) {
                let ackTimeout: Duration
                if let totalDeadline {
                    let available = ContinuousClock.now.duration(to: totalDeadline) - fallbackReserve
                    if available >= .seconds(2) {
                        ackTimeout = .seconds(2)
                    } else if available >= .milliseconds(250) {
                        ackTimeout = available
                    } else {
                        ackTimeout = .milliseconds(250)
                    }
                } else {
                    ackTimeout = .seconds(2)
                }
                do {
                    try await bridge.insertText(text, timeout: ackTimeout)
                    lastSwitchProbeFailureAt = -.infinity
                    bridge.recordSwitchOutcome(outcome)
                    try? await session.command(.releaseAllInput)
                    return
                } catch {
                    // Fall through to fallback below.
                }
            }
            lastSwitchProbeFailureAt = ProcessInfo.processInfo.systemUptime
            try? await session.command(.releaseAllInput)
            fallbackReason = "switch_failed"
        }

        // 3. Graceful fallback (e.g. password fields where iOS forbids third-party keyboards,
        //    or before the user has enabled Skydive Keyboard in iOS Settings).
        if let fallbackReason {
            bridge.recordSwitchOutcome("\(fallbackReason)_fallback_\(useHID ? "hid" : "paste")")
        } else {
            bridge.recordSwitchOutcome("skipped_not_in_apple_keyboards")
        }
        if useHID {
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

    nonisolated public static func appleKeyboardsInfo() -> (count: Int, status: String) {
        #if canImport(UIKit)
        if let keyboards = UserDefaults.standard.array(forKey: "AppleKeyboards") as? [String], !keyboards.isEmpty {
            let mainID = Bundle.main.bundleIdentifier
            let matched = keyboards.contains { entry in
                if let mainID, entry == mainID || entry.hasPrefix(mainID + ".") { return true }
                return entry.localizedCaseInsensitiveContains("skydive")
            }
            return (keyboards.count, matched ? "found" : "not_found")
        }
        #endif
        return (0, "unknown")
    }

    private static let preferredDepthKey = "skydive.keyboard.switchDepth"

    private static func installedKeyboardCount() -> Int? {
        let count = appleKeyboardsInfo().count
        return count > 0 ? count : nil
    }

    private static func effectiveSwitchKeyboardCount() -> Int? {
        guard let count = installedKeyboardCount() else { return nil }
        // iOS may show one more keyboard in the switcher than AppleKeyboards lists.
        return count >= 3 ? min(max(count + 1, 4), 5) : count
    }

    /// Ctrl+Space depths to try, in order, until SkydiveKeyboard connects.
    ///
    /// Each attempt starts from wherever the previous one left the keyboard. iOS may
    /// order the switcher by recent use, by the Settings list, or reset after the
    /// virtual keyboard detaches. Escalating depths alone (1, 2, 3…) skip a slot under
    /// fixed-order cycling: with 3 keyboards the cumulative offsets 1, 3, 6 never reach
    /// offset 2, so the switch bounces between the other two. Initial single steps
    /// and an escalating tail together cover fixed order, recent-use order, and reset.
    nonisolated public static func keyboardSwitchSchedule(keyboardCount: Int?, preferredDepth: Int?) -> [Int] {
        let count = min(max(keyboardCount ?? 4, 2), 5)
        // count == 4 also covers an actual 3-keyboard ring; count == 5 also covers an actual 4-keyboard ring.
        var schedule: [Int] = switch count {
        case 2: [1]
        case 3: [1, 1, 2]
        case 4: [1, 1, 2, 3]
        default: [1, 2, 4, 3, 4]
        }
        if let preferredDepth, (1..<count).contains(preferredDepth) {
            schedule.insert(preferredDepth, at: 0)
        }
        return schedule
    }

    private static func switchToSkydiveKeyboard(
        using session: DeviceSession,
        bridge: SkydiveKeyboardBridge,
        maxDuration: Duration? = nil
    ) async -> String? {
        if !bridge.isConnected { bridge.rebindIfNeeded() }
        let deadline = maxDuration.map { ContinuousClock.now.advanced(by: $0) }
        let stored = UserDefaults.standard.integer(forKey: preferredDepthKey)
        let schedule = keyboardSwitchSchedule(keyboardCount: effectiveSwitchKeyboardCount(),
                                              preferredDepth: stored > 0 ? stored : nil)
        var lastDepth: Int?
        for (attempt, depth) in schedule.enumerated() {
            if Task.isCancelled { return nil }
            if bridge.isConnected { break }
            if let deadline, ContinuousClock.now.duration(to: deadline) < .milliseconds(700) {
                break
            }
            do {
                // The HID consumer times the HUD and each Space pulse after lazy attach.
                for _ in 0..<depth {
                    try await session.command(.key(KeyCommand(key: .space, phase: .press, modifiers: [.control])))
                }
                try await session.command(.key(KeyCommand(key: .space, phase: .release, modifiers: [.control])))
                // The extension can launch only after the virtual keyboard detaches
                // and iOS restores the software keyboard.
                try await session.command(.releaseAllInput)
            } catch {
                return nil
            }
            lastDepth = depth
            // Budget for lazy HID attach and serialized HUD pulses before the extension
            // can cold-launch. A hello immediately completes the wait.
            var waitDuration: Duration = .milliseconds((attempt == 0 ? 1900 : 1500) + 550 + (depth - 1) * 320)
            if let deadline {
                let remaining = ContinuousClock.now.duration(to: deadline)
                if remaining <= .zero { break }
                if remaining < waitDuration { waitDuration = remaining }
            }
            if await bridge.waitUntilConnected(timeout: waitDuration) { break }
        }
        guard bridge.isConnected else {
            UserDefaults.standard.removeObject(forKey: preferredDepthKey)
            return nil
        }
        guard let lastDepth else { return "already_connected" }
        UserDefaults.standard.set(lastDepth, forKey: preferredDepthKey)
        return "switched_depth_\(lastDepth)"
    }

    private static func nativeModifiers(_ modifiers: PhoneKeyModifiers) -> KeyModifiers {
        var result: KeyModifiers = []
        if modifiers.contains(.command) { result.insert(.command) }
        if modifiers.contains(.control) { result.insert(.control) }
        if modifiers.contains(.option) { result.insert(.option) }
        if modifiers.contains(.shift) { result.insert(.shift) }
        return result
    }

    public static func nativeCommand(_ event: PhoneInputEvent, width: Int, height: Int) throws -> DeviceCommand {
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
        case .button(.home): return .buttonTap(.home)
        case .button(.volumeUp): return .buttonTap(.volumeUp)
        case .button(.volumeDown): return .buttonTap(.volumeDown)
        case .button(.mute): return .buttonTap(.mute)
        case .button(.siri): return .buttonTap(.siri)
        case .button(.screenshot): throw PhoneInputDelivery.Failure.invalidAction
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
