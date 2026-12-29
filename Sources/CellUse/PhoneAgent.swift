import Foundation

/// Coordinates are fractions of the full portrait screenshot, in [0, 1).
public enum PhoneKey: String, Codable, Sendable, Equatable {
    case delete, downArrow, escape, leftArrow, returnKey, rightArrow, space, tab, upArrow
}

public struct PhoneKeyModifiers: OptionSet, Codable, Sendable, Hashable {
    public let rawValue: UInt8
    public init(rawValue: UInt8) { self.rawValue = rawValue }
    public static let command = Self(rawValue: 1 << 0)
    public static let control = Self(rawValue: 1 << 1)
    public static let option = Self(rawValue: 1 << 2)
    public static let shift = Self(rawValue: 1 << 3)
}

public enum PhoneButton: String, Codable, Sendable, Equatable {
    case home, volumeUp, volumeDown, mute, siri, screenshot
}

public enum PhoneAction: Codable, Sendable, Equatable {
    case tap(x: Double, y: Double)
    case multiTap(x: Double, y: Double, count: Int)
    case longPress(x: Double, y: Double, duration: Double)
    case swipe(fromX: Double, fromY: Double, toX: Double, toY: Double, duration: Double)
    /// Any non-empty Unicode text up to 32768 UTF-8 bytes. Delivered directly
    /// through the Skydive Keyboard extension when available (immune to active
    /// Chinese/third-party IMEs), with automatic HID/clipboard fallback.
    case typeText(String)
    case key(PhoneKey, modifiers: PhoneKeyModifiers, count: Int)
    case shortcut(String, modifiers: PhoneKeyModifiers)
    case button(PhoneButton)
    case wait(seconds: Double)
    case finish
}

extension PhoneAction {
    public var isInput: Bool {
        switch self {
        case .tap, .multiTap, .longPress, .swipe, .typeText, .key, .shortcut, .button: true
        case .wait, .finish: false
        }
    }
    public var kind: String {
        switch self {
        case .tap: "tap"
        case .multiTap: "multiTap"
        case .longPress: "longPress"
        case .swipe: "swipe"
        case .typeText: "typeText"
        case .key: "key"
        case .shortcut: "shortcut"
        case .button: "button"
        case .wait: "wait"
        case .finish: "finish"
        }
    }
    public var inputValidationError: String? {
        func point(_ x: Double, _ y: Double) -> Bool { x.isFinite && y.isFinite && (0..<1).contains(x) && (0..<1).contains(y) }
        switch self {
        case let .tap(x, y): return point(x, y) ? nil : "invalidTap"
        case let .multiTap(x, y, count):
            return point(x, y) && (1...5).contains(count) ? nil : "invalidTap"
        case let .longPress(x, y, duration):
            return point(x, y) && duration.isFinite && (0.05...5).contains(duration) ? nil : "invalidTap"
        case let .swipe(x, y, endX, endY, duration):
            return point(x, y) && point(endX, endY) && (x != endX || y != endY) && duration.isFinite && (0.05...5).contains(duration) ? nil : "invalidSwipe"
        case let .typeText(text):
            return !text.isEmpty && text.utf8.count <= 32768 ? nil : "unsupportedText"
        case let .key(_, _, count):
            return (1...50).contains(count) ? nil : "invalidKey"
        case let .shortcut(char, _):
            return char.utf8.count == 1 && (32...126).contains(char.utf8.first ?? 0) ? nil : "invalidKey"
        case .button: return nil
        case .wait, .finish: return "notInput"
        }
    }
}

public struct PhoneFrame: Codable, Sendable, Equatable {
    public let id: UUID
    public let runID: UUID
    public let width: Int
    public let height: Int
    /// Monotonic seconds in the host clock, not wall-clock time.
    public let capturedAt: Double
    public let portrait: Bool
    public init(id: UUID = UUID(), runID: UUID, width: Int, height: Int,
                capturedAt: Double, portrait: Bool = true) {
        self.id = id; self.runID = runID; self.width = width; self.height = height
        self.capturedAt = capturedAt; self.portrait = portrait
    }
}

/// Image data belongs to the provider; it is never embedded in runner diagnostics.
public struct PhoneObservation: Codable, Sendable {
    public let frame: PhoneFrame
    public let screenshotPNG: Data
    public let decisionIndex: Int
    public let acceptedTapCount: Int
    public let acceptedInputCount: Int
    public init(frame: PhoneFrame, screenshotPNG: Data, decisionIndex: Int, acceptedTapCount: Int, acceptedInputCount: Int? = nil) {
        self.frame = frame; self.screenshotPNG = screenshotPNG
        self.decisionIndex = decisionIndex; self.acceptedTapCount = acceptedTapCount
        self.acceptedInputCount = acceptedInputCount ?? acceptedTapCount
    }
}

/// One response authorizes at most one action for this exact observation.
public struct PhoneDecision: Codable, Sendable {
    public let version: Int
    public let runID: UUID
    public let observationID: UUID
    public let action: PhoneAction
    public init(version: Int = 1, runID: UUID, observationID: UUID, action: PhoneAction) {
        self.version = version; self.runID = runID; self.observationID = observationID; self.action = action
    }
    public init(observation: PhoneObservation, action: PhoneAction) {
        self.init(runID: observation.frame.runID, observationID: observation.frame.id, action: action)
    }
}

public protocol PhoneAgent: Sendable {
    func nextAction(for observation: PhoneObservation) async throws -> PhoneDecision
}

/// A deterministic integration client, not a model or visual recognizer.
public struct ScriptedPhoneAgent: PhoneAgent {
    public let actions: [PhoneAction]
    public init(actions: [PhoneAction]) { self.actions = actions }
    public func nextAction(for observation: PhoneObservation) async throws -> PhoneDecision {
        try Task.checkCancellation()
        let index = observation.decisionIndex
        let action: PhoneAction = actions.indices.contains(index) ? actions[index] : .finish
        return PhoneDecision(observation: observation, action: action)
    }
}
