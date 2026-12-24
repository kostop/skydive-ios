import Foundation

/// Transient input only. Never serialize these events into diagnostics.
public enum PhoneInputEvent: Sendable, Equatable {
    case tap(x: Double, y: Double)
    case touch(x: Double, y: Double, phase: Phase)
    case character(Character)
    case modifiedCharacter(Character, PhoneKeyModifiers)
    case key(PhoneKey, PhoneKeyModifiers)
    case button(PhoneButton)
    case setClipboard(String)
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
        sleep: @MainActor (Double) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
    ) async throws {
        // Validate the entire text/gesture before the first side effect.
        guard action.inputValidationError == nil else { throw Failure.invalidAction }
        func check() throws {
            try Task.checkCancellation()
            guard contextIsValid() else { throw Failure.contextChanged }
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
                // Type pure ASCII (including newline/tab) directly over HID so it never depends on pasteboard;
                // use clipboard + Cmd+V for Unicode / Chinese text, with a brief settle delay before Cmd+V.
                if text.utf8.allSatisfy({ (32...126).contains($0) || $0 == 10 || $0 == 13 || $0 == 9 }) {
                    for scalar in text.unicodeScalars {
                        try check()
                        if scalar.value == 10 {
                            try await send(.key(.returnKey, []))
                        } else if scalar.value == 13 {
                            continue
                        } else if scalar.value == 9 {
                            try await send(.key(.tab, []))
                        } else {
                            try await send(.character(Character(scalar)))
                        }
                        try await sleep(0.04)
                    }
                } else {
                    try check()
                    try await send(.setClipboard(text))
                    try await sleep(0.10)
                    try check()
                    try await send(.modifiedCharacter("v", .command))
                    try await sleep(0.12)
                }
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
