import Foundation

public enum SkydiveMemoryRole: String, Codable, Sendable, Equatable {
    case user, assistant
}

public struct SkydiveMemoryTurn: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let role: SkydiveMemoryRole
    public let text: String
    public let timestamp: Date
    public let source: String

    public init(id: UUID = UUID(), role: SkydiveMemoryRole, text: String, timestamp: Date = Date(), source: String = "") {
        self.id = id
        self.role = role
        self.text = text
        self.timestamp = timestamp
        self.source = source
    }
}

public struct SkydiveMemorySnapshot: Codable, Sendable, Equatable {
    public var version: Int
    public var customInstructions: String
    public var continuityEnabled: Bool
    public var contextAccountID: String?
    public var turns: [SkydiveMemoryTurn]

    public init(
        version: Int = 1,
        customInstructions: String = "",
        continuityEnabled: Bool = true,
        contextAccountID: String? = nil,
        turns: [SkydiveMemoryTurn] = []
    ) {
        self.version = version
        self.customInstructions = customInstructions
        self.continuityEnabled = continuityEnabled
        self.contextAccountID = contextAccountID
        self.turns = turns
    }
}

public enum SkydiveMemoryFormatter {
    public static let maxCustomInstructionsChars = 2_000
    public static let maxStoredTurns = 24
    public static let maxTurnChars = 600
    public static let defaultPromptContextChars = 2_400
    public static let defaultPromptTurns = 12

    public static func sanitize(_ text: String, maxChars: Int) -> String {
        guard maxChars > 0 else { return "" }
        var normalized = ""
        var afterCR = false
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 13: normalized.append("\n")
            case 10 where !afterCR: normalized.append("\n")
            case 9, 32...126, 128...: normalized.unicodeScalars.append(scalar)
            default: break
            }
            afterCR = scalar.value == 13
        }
        let trimmed = normalized.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.contains("\n") else { return truncate(trimmed, maxChars: maxChars) }

        var clean = ""
        var blankLines = 0
        for line in trimmed.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.allSatisfy(\.isWhitespace) {
                blankLines = min(blankLines + 1, 2)
                continue
            }
            if !clean.isEmpty {
                for _ in 0...blankLines { clean.append("\n") }
            }
            clean.append(contentsOf: line)
            blankLines = 0
        }
        return truncate(clean, maxChars: maxChars)
    }

    /// Binds recent turns to an authenticated account scope. When the account
    /// changes, prior account turns are cleared while `customInstructions` and
    /// `continuityEnabled` stay intact. Returns `true` when the snapshot changed.
    @discardableResult
    public static func scopeTurns(to accountID: String?, in snapshot: inout SkydiveMemorySnapshot) -> Bool {
        let trimmed = accountID?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let scope = trimmed, !scope.isEmpty else { return false }
        if let existing = snapshot.contextAccountID {
            guard existing != scope else { return false }
            snapshot.turns.removeAll()
            snapshot.contextAccountID = scope
            return true
        }
        // Unscoped pre-existing session turns cannot be proven to belong to this account;
        // preserve only manual notes added locally before sign-in.
        snapshot.turns.removeAll { $0.source != "manual" }
        snapshot.contextAccountID = scope
        return true
    }

    /// Inserts a sanitized turn in chronological order by timestamp (so prompts
    /// acknowledged after a fast-feedback reply stay ordered before their reply)
    /// while deduplicating identical role+text within `dedupeWindowSeconds`.
    /// Returns `true` when `snapshot.turns` changed.
    @discardableResult
    public static func appendTurn(
        _ turn: SkydiveMemoryTurn,
        into snapshot: inout SkydiveMemorySnapshot,
        maxTurns: Int = maxStoredTurns,
        maxTurnChars: Int = maxTurnChars,
        dedupeWindowSeconds: TimeInterval = 5
    ) -> Bool {
        guard maxTurns > 0 else {
            let hadTurns = !snapshot.turns.isEmpty
            snapshot.turns.removeAll()
            return hadTurns
        }
        let text = sanitize(turn.text, maxChars: maxTurnChars)
        guard !text.isEmpty else { return false }
        if snapshot.turns.contains(where: { existing in
            existing.role == turn.role && existing.text == text &&
                abs(turn.timestamp.timeIntervalSince(existing.timestamp)) <= dedupeWindowSeconds
        }) {
            return false
        }
        let candidate = SkydiveMemoryTurn(id: turn.id, role: turn.role, text: text, timestamp: turn.timestamp, source: turn.source)
        var insertIndex = snapshot.turns.count
        while insertIndex > 0 && snapshot.turns[insertIndex - 1].timestamp > candidate.timestamp {
            insertIndex -= 1
        }
        if insertIndex == 0 && snapshot.turns.count >= maxTurns {
            return false
        }
        snapshot.turns.insert(candidate, at: insertIndex)
        if snapshot.turns.count > maxTurns {
            snapshot.turns.removeFirst(snapshot.turns.count - maxTurns)
        }
        return true
    }

    /// The preferences body has its own 2,000-character cap. The recent-context
    /// budget includes its heading, framing, line separators and bullets.
    public static func buildContextSection(
        from snapshot: SkydiveMemorySnapshot,
        includeRecentTurns: Bool = true,
        maxRecentTurns: Int = defaultPromptTurns,
        maxContextChars: Int = defaultPromptContextChars,
        timeZone: TimeZone = .current
    ) -> String {
        let instructions = sanitize(snapshot.customInstructions, maxChars: maxCustomInstructionsChars)
        var context = instructions.isEmpty ? "" : """
        [Persistent User Memory & Preferences]
        Follow these standing user preferences across sessions unless a newer spoken or typed instruction overrides them:
        \(instructions)
        """
        guard includeRecentTurns, snapshot.continuityEnabled, !snapshot.turns.isEmpty, maxRecentTurns > 0 else { return context }
        let heading = """
        [Recent Context From Prior Sessions]
        Background from earlier sessions on this phone for continuity ONLY. Never automatically re-execute earlier requests; wait for the user's new spoken or typed instruction and use this context only to understand follow-ups or ongoing tasks:
        """
        let headingLength = heading.count
        guard maxContextChars > headingLength else { return context }
        var remaining = maxContextChars - headingLength
        let time = DateFormatter()
        time.locale = Locale(identifier: "en_US_POSIX")
        time.calendar = Calendar(identifier: .gregorian)
        time.timeZone = timeZone
        time.dateFormat = "HH:mm"

        var newestFirst: [String] = []
        for turn in snapshot.turns.suffix(maxRecentTurns).reversed() {
            let text = sanitize(turn.text, maxChars: maxTurnChars)
                .split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard !text.isEmpty else { continue }
            let role = turn.role == .user ? "User" : "Assistant"
            let prefix = "- [\(time.string(from: turn.timestamp))] \(role): "
            let available = remaining - prefix.count - 1
            guard available > 0 else { break }
            let textCount = text.count
            if textCount > available {
                // Keep the newest turn even when its full text cannot fit.
                if newestFirst.isEmpty { newestFirst.append(prefix + truncate(text, maxChars: available)) }
                break
            }
            newestFirst.append(prefix + text)
            remaining = available - textCount
        }
        guard !newestFirst.isEmpty else { return context }
        if !context.isEmpty { context += "\n\n" }
        context += heading
        for line in newestFirst.reversed() {
            context += "\n" + line
        }
        return context
    }

    private static func truncate(_ text: String, maxChars: Int) -> String {
        guard let limit = text.index(text.startIndex, offsetBy: maxChars, limitedBy: text.endIndex),
              limit < text.endIndex else { return text }
        return String(text[..<text.index(before: limit)]) + "…"
    }
}

/// Use one storage instance per memory file. File I/O and directory state stay
/// on the queue; the generation lock lets queued writes discard stale snapshots.
public final class SkydiveMemoryStorage: @unchecked Sendable {
    private let queue = DispatchQueue(label: "skydive.memory.store", qos: .userInitiated)
    private let lock = NSLock()
    private var generation: UInt64 = 0
    private var preparedDirectory: URL?

    public init() {}

    public func load(from file: URL) throws -> SkydiveMemorySnapshot {
        try queue.sync {
            try JSONDecoder().decode(SkydiveMemorySnapshot.self, from: Data(contentsOf: file))
        }
    }

    /// Completion runs on the storage queue and is skipped for superseded writes.
    public func saveAsync(
        _ snapshot: SkydiveMemorySnapshot,
        to file: URL,
        completion: (@Sendable (Bool) -> Void)? = nil
    ) {
        let ticket = nextGeneration()
        queue.async {
            guard ticket == self.lock.withLock({ self.generation }) else { return }
            do {
                try self.writeOnQueue(snapshot, to: file)
                completion?(true)
            } catch {
                completion?(false)
            }
        }
    }

    public func saveSync(_ snapshot: SkydiveMemorySnapshot, to file: URL) throws {
        _ = nextGeneration()
        try queue.sync { try writeOnQueue(snapshot, to: file) }
    }

    public func clearSync(file: URL) throws {
        _ = nextGeneration()
        try queue.sync {
            preparedDirectory = nil
            do {
                try FileManager.default.removeItem(at: file)
            } catch CocoaError.fileNoSuchFile { }
        }
    }

    public func drain() {
        queue.sync {}
    }

    private func nextGeneration() -> UInt64 {
        lock.withLock {
            generation &+= 1
            return generation
        }
    }

    private func writeOnQueue(_ snapshot: SkydiveMemorySnapshot, to file: URL) throws {
        do {
            let directory = file.deletingLastPathComponent()
            if preparedDirectory != directory {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                #if canImport(Darwin)
                var protectedDirectory = directory
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                try protectedDirectory.setResourceValues(values)
                #endif
                preparedDirectory = directory
            }
            let data = try JSONEncoder().encode(snapshot)
            #if os(iOS)
            try data.write(to: file, options: [.atomic, .completeFileProtection])
            #else
            try data.write(to: file, options: .atomic)
            #endif
        } catch {
            preparedDirectory = nil
            throw error
        }
    }
}
