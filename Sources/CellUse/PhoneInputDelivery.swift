import Foundation

/// Transient input only. Never serialize these events into diagnostics.
public enum PhoneInputEvent: Sendable, Equatable {
    case tap(x: Double, y: Double)
    case touch(x: Double, y: Double, phase: Phase)
    case character(Character)
    case modifiedCharacter(Character, PhoneKeyModifiers)
    case key(PhoneKey, PhoneKeyModifiers)
    case button(PhoneButton)
    case insertText(String)
    case releaseAll
    public enum Phase: Sendable { case began, moved, ended }
}

/// Delivers one bounded action. Acceptance means the transport accepted the
/// commands, not that the target app produced the intended result.
@MainActor public enum PhoneInputDelivery {
    public enum Failure: Error { case invalidAction, contextChanged }
    public static func deliver(
        _ action: PhoneAction,
        settleVertical: Bool = false,
        contextIsValid: @MainActor () -> Bool,
        send: @MainActor (PhoneInputEvent) async throws -> Void,
        saveScreenshot: (@MainActor () async throws -> Void)? = nil,
        sleep: @MainActor (Double) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
    ) async throws {
        // Validate the entire text/gesture before the first side effect.
        guard action.inputValidationError == nil else { throw Failure.invalidAction }
        func check() throws {
            try Task.checkCancellation()
            guard contextIsValid() else { throw Failure.contextChanged }
        }
        // A Photos transaction is not HID input. Do not send release-all or
        // reclassify a committed write as failed if the session changes later.
        if action == .button(.screenshot) {
            try check()
            guard let saveScreenshot else { throw Failure.invalidAction }
            try await saveScreenshot()
            return
        }
        do {
            try check()
            switch action {
            case let .tap(x, y): try await send(.tap(x: x, y: y))
            case let .multiTap(x, y, count):
                for index in 0..<count {
                    try check()
                    try await send(.tap(x: x, y: y))
                    if index + 1 < count { try await sleep(0.08) }
                }
            case let .longPress(x, y, duration):
                try await send(.touch(x: x, y: y, phase: .began))
                try await sleep(duration)
                try check()
                try await send(.touch(x: x, y: y, phase: .ended))
            case let .swipe(x, y, endX, endY, duration):
                try await send(.touch(x: x, y: y, phase: .began))
                let settle = settleVertical && abs(endY - y) > abs(endX - x)
                let steps = 12
                for index in 1...steps {
                    try await sleep(duration / Double(steps))
                    try check()
                    let t = Double(index) / Double(steps)
                    let fraction = settle ? t * (2 - t) : t
                    try await send(.touch(x: x + (endX - x) * fraction,
                                          y: y + (endY - y) * fraction,
                                          phase: index == steps && !settle ? .ended : .moved))
                }
                if settle {
                    try await sleep(0.12)
                    try check()
                    try await send(.touch(x: endX, y: endY, phase: .ended))
                }
            case let .key(key, modifiers, count):
                for index in 0..<count {
                    try check()
                    try await send(.key(key, modifiers))
                    if index + 1 < count { try await sleep(0.04) }
                }
            case let .shortcut(char, modifiers):
                guard let first = char.first else { throw Failure.invalidAction }
                try await send(modifiers.isEmpty ? .character(first) : .modifiedCharacter(first, modifiers))
            case let .button(button):
                try await send(.button(button))
            case let .typeText(text):
                try check()
                try await send(.insertText(text))
                try await sleep(0.06)
            case .wait, .finish: throw Failure.invalidAction
            }
            try check()
        } catch {
            // Best effort even on cancellation; the session also releases input
            // on teardown. A partial gesture/string is never replayed here.
            try? await send(.releaseAll)
            throw error
        }
    }
}
