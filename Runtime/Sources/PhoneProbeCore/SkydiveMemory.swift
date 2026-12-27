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

public struct SkydiveConversation: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public var title: String
    public let createdAt: Date
    public var updatedAt: Date
    public var turns: [SkydiveMemoryTurn]

    public init(id: UUID = UUID(), title: String, createdAt: Date, updatedAt: Date, turns: [SkydiveMemoryTurn]) {
        self.id = id
        self.title = title
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.turns = turns
    }
}

public struct SkydiveMemorySnapshot: Codable, Sendable, Equatable {
    public let version = 2
    public var customInstructions: String
    public var continuityEnabled: Bool
    public var contextAccountID: String?
    public var conversations: [SkydiveConversation]
    public var activeConversationID: UUID?

    var activeConversationIndex: Int? {
        guard let activeConversationID else { return nil }
        return conversations.firstIndex { $0.id == activeConversationID }
    }

    public var turns: [SkydiveMemoryTurn] {
        get { activeConversationIndex.map { conversations[$0].turns } ?? [] }
        set {
            if let index = activeConversationIndex {
                conversations[index].turns = newValue
                if let latest = newValue.last?.timestamp {
                    conversations[index].updatedAt = max(conversations[index].updatedAt, latest)
                }
            } else if let first = newValue.first, let last = newValue.last {
                let conversation = SkydiveConversation(
                    title: "", createdAt: first.timestamp, updatedAt: last.timestamp, turns: newValue
                )
                conversations.append(conversation)
                activeConversationID = conversation.id
            }
        }
    }

    public init(
        customInstructions: String = "",
        continuityEnabled: Bool = true,
        contextAccountID: String? = nil,
        conversations: [SkydiveConversation] = [],
        activeConversationID: UUID? = nil,
        turns: [SkydiveMemoryTurn] = []
    ) {
        self.customInstructions = customInstructions
        self.continuityEnabled = continuityEnabled
        self.contextAccountID = contextAccountID
        self.conversations = conversations
        self.activeConversationID = activeConversationID
        if conversations.isEmpty, !turns.isEmpty { self.turns = turns }
    }

    private enum CodingKeys: String, CodingKey {
        case version, customInstructions, continuityEnabled, contextAccountID, conversations, activeConversationID, turns
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        customInstructions = try values.decode(String.self, forKey: .customInstructions)
        continuityEnabled = try values.decode(Bool.self, forKey: .continuityEnabled)
        contextAccountID = try values.decodeIfPresent(String.self, forKey: .contextAccountID)
        conversations = try values.decodeIfPresent([SkydiveConversation].self, forKey: .conversations) ?? []
        activeConversationID = try values.decodeIfPresent(UUID.self, forKey: .activeConversationID)
        if conversations.isEmpty, let legacyTurns = try values.decodeIfPresent([SkydiveMemoryTurn].self, forKey: .turns) {
            turns = legacyTurns
        }
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(version, forKey: .version)
        try values.encode(customInstructions, forKey: .customInstructions)
        try values.encode(continuityEnabled, forKey: .continuityEnabled)
        try values.encodeIfPresent(contextAccountID, forKey: .contextAccountID)
        try values.encode(conversations, forKey: .conversations)
        try values.encodeIfPresent(activeConversationID, forKey: .activeConversationID)
    }
}

public enum SkydiveMemoryFormatter {
    public static let maxCustomInstructionsChars = 2_000
    public static let maxStoredConversations = 20
    public static let maxConversationTitleChars = 60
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

    public static func activeConversation(in snapshot: SkydiveMemorySnapshot) -> SkydiveConversation? {
        snapshot.activeConversationIndex.map { snapshot.conversations[$0] }
    }

    public static func displayTitle(for conversation: SkydiveConversation, maxChars: Int = 28) -> String {
        let title = cleanTitle(conversation.title, maxChars: maxConversationTitleChars)
        if !title.isEmpty { return truncate(title, maxChars: maxChars) }
        let first = conversation.turns.first { $0.role == .user } ?? conversation.turns.first
        return cleanTitle(first?.text ?? "", maxChars: maxChars)
    }

    @discardableResult
    public static func createConversation(
        title: String = "", now: Date = Date(), in snapshot: inout SkydiveMemorySnapshot,
        maxConversations: Int = maxStoredConversations
    ) -> SkydiveConversation {
        let conversation = SkydiveConversation(
            title: cleanTitle(title, maxChars: maxConversationTitleChars), createdAt: now, updatedAt: now, turns: []
        )
        let retained = max(1, maxConversations) - 1
        let protectedID = retained > 0 ? snapshot.activeConversationID : nil
        while snapshot.conversations.count > retained {
            var oldest: Int?
            for index in snapshot.conversations.indices where snapshot.conversations[index].id != protectedID {
                if let current = oldest, snapshot.conversations[current].updatedAt <= snapshot.conversations[index].updatedAt {
                    continue
                }
                oldest = index
            }
            guard let oldest else { break }
            snapshot.conversations.remove(at: oldest)
        }
        snapshot.conversations.append(conversation)
        snapshot.activeConversationID = conversation.id
        return conversation
    }

    @discardableResult
    public static func selectConversation(id: UUID, in snapshot: inout SkydiveMemorySnapshot) -> Bool {
        guard snapshot.conversations.contains(where: { $0.id == id }) else { return false }
        snapshot.activeConversationID = id
        return true
    }

    @discardableResult
    public static func renameConversation(id: UUID, title: String, in snapshot: inout SkydiveMemorySnapshot) -> Bool {
        guard let index = snapshot.conversations.firstIndex(where: { $0.id == id }) else { return false }
        snapshot.conversations[index].title = cleanTitle(title, maxChars: maxConversationTitleChars)
        return true
    }

    @discardableResult
    public static func deleteConversation(id: UUID, in snapshot: inout SkydiveMemorySnapshot) -> Bool {
        guard let index = snapshot.conversations.firstIndex(where: { $0.id == id }) else { return false }
        snapshot.conversations.remove(at: index)
        if snapshot.activeConversationID == id {
            snapshot.activeConversationID = snapshot.conversations.max { $0.updatedAt < $1.updatedAt }?.id
        }
        return true
    }

    private static func cleanTitle(_ text: String, maxChars: Int) -> String {
        let singleLine = sanitize(text, maxChars: .max).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return truncate(singleLine, maxChars: maxChars)
    }

    /// Binds recent conversations to an authenticated account scope, keeping shared preferences.
    @discardableResult
    public static func scopeTurns(to accountID: String?, in snapshot: inout SkydiveMemorySnapshot) -> Bool {
        let trimmed = accountID?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let scope = trimmed, !scope.isEmpty else { return false }
        guard snapshot.contextAccountID != scope else { return false }
        // Unscoped session turns and titles cannot be proven to belong to this account.
        let manualTurns = snapshot.contextAccountID == nil
            ? snapshot.conversations.flatMap { $0.turns.filter { $0.source == "manual" } }
                .sorted { $0.timestamp < $1.timestamp }
            : []
        snapshot.conversations.removeAll()
        snapshot.activeConversationID = nil
        snapshot.contextAccountID = scope
        snapshot.turns = Array(manualTurns.suffix(maxStoredTurns))
        return true
    }

    /// Inserts a sanitized turn in chronological order by timestamp (so prompts
    /// acknowledged after a fast-feedback reply stay ordered before their reply)
    /// while deduplicating identical role+text within `dedupeWindowSeconds`.
    /// An explicit ID pins the write even when another conversation is active.
    @discardableResult
    public static func appendTurn(
        _ turn: SkydiveMemoryTurn,
        into snapshot: inout SkydiveMemorySnapshot,
        conversationID: UUID? = nil,
        maxTurns: Int = maxStoredTurns,
        maxTurnChars: Int = maxTurnChars,
        dedupeWindowSeconds: TimeInterval = 5
    ) -> Bool {
        let index: Int?
        if let conversationID {
            guard let pinned = snapshot.conversations.firstIndex(where: { $0.id == conversationID }) else { return false }
            index = pinned
        } else {
            index = snapshot.activeConversationIndex
        }
        guard maxTurns > 0 else {
            guard let index, !snapshot.conversations[index].turns.isEmpty else { return false }
            snapshot.conversations[index].turns.removeAll()
            return true
        }
        let text = sanitize(turn.text, maxChars: maxTurnChars)
        guard !text.isEmpty else { return false }
        let candidate = SkydiveMemoryTurn(id: turn.id, role: turn.role, text: text, timestamp: turn.timestamp, source: turn.source)
        if let index {
            return insertTurn(candidate, into: &snapshot.conversations[index], maxTurns: maxTurns,
                dedupeWindowSeconds: dedupeWindowSeconds)
        }
        createConversation(now: candidate.timestamp, in: &snapshot)
        snapshot.conversations[snapshot.conversations.count - 1].turns = [candidate]
        return true
    }

    private static func insertTurn(
        _ candidate: SkydiveMemoryTurn, into conversation: inout SkydiveConversation,
        maxTurns: Int, dedupeWindowSeconds: TimeInterval
    ) -> Bool {
        if conversation.turns.contains(where: { existing in
            existing.id == candidate.id || (existing.role == candidate.role && existing.text == candidate.text &&
                abs(candidate.timestamp.timeIntervalSince(existing.timestamp)) <= dedupeWindowSeconds)
        }) {
            return false
        }
        var insertIndex = conversation.turns.count
        while insertIndex > 0 && conversation.turns[insertIndex - 1].timestamp > candidate.timestamp {
            insertIndex -= 1
        }
        if insertIndex == 0 && conversation.turns.count >= maxTurns {
            return false
        }
        conversation.turns.insert(candidate, at: insertIndex)
        if conversation.turns.count > maxTurns {
            conversation.turns.removeFirst(conversation.turns.count - maxTurns)
        }
        conversation.updatedAt = max(conversation.updatedAt, candidate.timestamp)
        return true
    }

    /// The preferences body has its own 2,000-character cap. The recent-context
    /// budget includes its heading, framing, line separators and bullets.
    public static func buildContextSection(
        from snapshot: SkydiveMemorySnapshot,
        includeRecentTurns: Bool = true,
        conversationID: UUID? = nil,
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
        guard includeRecentTurns, snapshot.continuityEnabled, maxRecentTurns > 0 else { return context }
        guard let id = conversationID ?? snapshot.activeConversationID,
              let conversation = snapshot.conversations.first(where: { $0.id == id }),
              !conversation.turns.isEmpty else { return context }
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
        for turn in conversation.turns.suffix(maxRecentTurns).reversed() {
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
        guard maxChars > 0 else { return "" }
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
