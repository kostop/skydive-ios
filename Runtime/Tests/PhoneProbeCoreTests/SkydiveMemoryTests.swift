import Foundation
import Testing
import PhoneProbeCore

private let utc = TimeZone(secondsFromGMT: 0)!
private let sampleTime = Date(timeIntervalSince1970: 13 * 3_600 + 5 * 60)

@Test func memorySanitizationPreservesGraphemesAndParagraphs() {
    let messy = " \t\u{0}你好\u{1B}\r\n\t这里\u{7F}\r再见\r\n\r\n \t\n\n\n末尾\u{0B} \n"
    #expect(SkydiveMemoryFormatter.sanitize(messy, maxChars: 100) == "你好\n\t这里\n再见\n\n\n末尾")
    #expect(SkydiveMemoryFormatter.sanitize("一👩🏽‍🚀二三", maxChars: 3) == "一👩🏽‍🚀…")
    #expect(SkydiveMemoryFormatter.sanitize("e\u{301}中", maxChars: 2) == "e\u{301}中")
    #expect(SkydiveMemoryFormatter.sanitize("中文", maxChars: 1) == "…")
    #expect(SkydiveMemoryFormatter.sanitize("中文", maxChars: 0).isEmpty)
}

@Test func memoryDeduplicationUsesSanitizedTextRoleAndAbsoluteTime() {
    var snapshot = SkydiveMemorySnapshot()
    let original = SkydiveMemoryTurn(role: .user, text: " \u{0}标记\n", timestamp: sampleTime, source: "typed")
    SkydiveMemoryFormatter.appendTurn(original, into: &snapshot)
    #expect(snapshot.turns == [
        SkydiveMemoryTurn(id: original.id, role: .user, text: "标记", timestamp: sampleTime, source: "typed"),
    ])

    for offset in [-5.0, 0, 5] {
        SkydiveMemoryFormatter.appendTurn(
            SkydiveMemoryTurn(role: .user, text: "标记", timestamp: sampleTime.addingTimeInterval(offset), source: "voice"),
            into: &snapshot
        )
    }
    SkydiveMemoryFormatter.appendTurn(SkydiveMemoryTurn(role: .assistant, text: " \n\u{7F}\t"), into: &snapshot)
    #expect(snapshot.turns.map(\.id) == [original.id])

    let later = SkydiveMemoryTurn(role: .user, text: "标记", timestamp: sampleTime.addingTimeInterval(5.01))
    let reply = SkydiveMemoryTurn(role: .assistant, text: "标记", timestamp: later.timestamp)
    SkydiveMemoryFormatter.appendTurn(later, into: &snapshot)
    SkydiveMemoryFormatter.appendTurn(reply, into: &snapshot)
    #expect(snapshot.turns.map(\.id) == [original.id, later.id, reply.id])
}

@Test func memoryTurnRetentionDropsTheOldestEntries() {
    var snapshot = SkydiveMemorySnapshot()
    let turns = (0..<27).map {
        SkydiveMemoryTurn(role: .user, text: "Turn \($0)", timestamp: sampleTime.addingTimeInterval(Double($0)))
    }
    for turn in turns { SkydiveMemoryFormatter.appendTurn(turn, into: &snapshot) }
    #expect(snapshot.turns == Array(turns.dropFirst(3)))

    SkydiveMemoryFormatter.appendTurn(SkydiveMemoryTurn(role: .assistant, text: "甲乙丙"), into: &snapshot, maxTurns: 2, maxTurnChars: 2)
    #expect(snapshot.turns.map(\.text) == ["Turn 26", "甲…"])
}

@Test func memoryContextOmitsEmptySectionsAndRespectsDisabledContinuity() {
    var snapshot = SkydiveMemorySnapshot(customInstructions: " \n\u{0}")
    #expect(SkydiveMemoryFormatter.buildContextSection(from: snapshot, timeZone: utc).isEmpty)

    snapshot.customInstructions = "  Keep updates brief.\u{0}\n"
    let preferences = """
    [Persistent User Memory & Preferences]
    Follow these standing user preferences across sessions unless a newer spoken or typed instruction overrides them:
    Keep updates brief.
    """
    #expect(SkydiveMemoryFormatter.buildContextSection(from: snapshot, timeZone: utc) == preferences)

    snapshot.turns = [SkydiveMemoryTurn(role: .user, text: "Synthetic older request", timestamp: sampleTime)]
    snapshot.continuityEnabled = false
    #expect(SkydiveMemoryFormatter.buildContextSection(from: snapshot, timeZone: utc) == preferences)
    snapshot.customInstructions = ""
    #expect(SkydiveMemoryFormatter.buildContextSection(from: snapshot, timeZone: utc).isEmpty)
}

@Test func memoryContextKeepsNewestWholeTurnsInChronologicalOrderWithinItsBudget() {
    let user = SkydiveMemoryTurn(role: .user, text: "  第一行\r\n\t下一行  ", timestamp: sampleTime)
    let assistant = SkydiveMemoryTurn(role: .assistant, text: "Last synthetic reply", timestamp: sampleTime.addingTimeInterval(60))
    var snapshot = SkydiveMemorySnapshot(turns: [user, assistant])
    let expected = """
    [Recent Context From Prior Sessions]
    Background from earlier sessions on this phone for continuity ONLY. Never automatically re-execute earlier requests; wait for the user's new spoken or typed instruction and use this context only to understand follow-ups or ongoing tasks:
    - [13:05] User: 第一行 下一行
    - [13:06] Assistant: Last synthetic reply
    """
    #expect(SkydiveMemoryFormatter.buildContextSection(from: snapshot, timeZone: utc) == expected)

    snapshot.turns.insert(SkydiveMemoryTurn(role: .user, text: "Earlier synthetic request", timestamp: sampleTime), at: 0)
    snapshot.customInstructions = String(repeating: "简", count: 2_100)
    let context = SkydiveMemoryFormatter.buildContextSection(from: snapshot, maxContextChars: expected.count, timeZone: utc)
    let cappedPreferences = String(repeating: "简", count: 1_999) + "…"
    #expect(context.hasSuffix("\n\(cappedPreferences)\n\n\(expected)"))
    #expect(!context.contains("Earlier synthetic request"))

    let shifted = SkydiveMemoryFormatter.buildContextSection(from: snapshot, maxRecentTurns: 1, timeZone: TimeZone(secondsFromGMT: 7_200)!)
    #expect(shifted.hasSuffix("\n- [15:06] Assistant: Last synthetic reply"))
    #expect(!shifted.contains("第一行"))
}

@Test func memoryContextFitsTheNewestTurnEvenWhenItNeedsTruncation() {
    let snapshot = SkydiveMemorySnapshot(turns: [SkydiveMemoryTurn(role: .user, text: "一👩🏽‍🚀二三", timestamp: sampleTime)])
    let full = SkydiveMemoryFormatter.buildContextSection(from: snapshot, timeZone: utc)
    let shorter = SkydiveMemoryFormatter.buildContextSection(from: snapshot, maxContextChars: full.count - 1, timeZone: utc)
    #expect(shorter.count == full.count - 1)
    #expect(shorter.hasSuffix("- [13:05] User: 一👩🏽‍🚀…"))
    #expect(SkydiveMemoryFormatter.buildContextSection(from: snapshot, maxContextChars: 1, timeZone: utc).isEmpty)
}

private func expectMissingMemoryFile(_ file: URL, in storage: SkydiveMemoryStorage) throws {
    do {
        _ = try storage.load(from: file)
        Issue.record("Expected the memory file to be absent.")
    } catch CocoaError.fileReadNoSuchFile {}
}

@Test func memoryStorageRoundTripsAndClearsNestedFiles() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("Memory/memory.json")
    let storage = SkydiveMemoryStorage()
    try expectMissingMemoryFile(file, in: storage)
    try storage.clearSync(file: file)

    let snapshot = SkydiveMemorySnapshot(
        customInstructions: "Prefer short summaries.",
        continuityEnabled: false,
        turns: [SkydiveMemoryTurn(role: .assistant, text: "Synthetic reply 你好", timestamp: sampleTime, source: "reply")]
    )
    try storage.saveSync(snapshot, to: file)
    #expect(try SkydiveMemoryStorage().load(from: file) == snapshot)

    storage.saveAsync(SkydiveMemorySnapshot(customInstructions: "Pending deletion"), to: file)
    try storage.clearSync(file: file)
    storage.drain()
    try expectMissingMemoryFile(file, in: storage)
}

@Test func memoryStorageCoalescesPendingWrites() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("memory.json")
    let stale = directory.appendingPathComponent("superseded.json")
    let storage = SkydiveMemoryStorage()
    let writing = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    storage.saveAsync(SkydiveMemorySnapshot(), to: file) { _ in
        writing.signal()
        release.wait()
    }
    let firstFinished = writing.wait(timeout: .now() + .seconds(3))
    storage.saveAsync(SkydiveMemorySnapshot(customInstructions: "Superseded"), to: stale)
    let latest = SkydiveMemorySnapshot(customInstructions: "Keep this note locally.", continuityEnabled: false)
    storage.saveAsync(latest, to: file)
    release.signal()
    storage.drain()

    #expect(firstFinished == .success)
    #expect(!FileManager.default.fileExists(atPath: stale.path))
    #expect(try SkydiveMemoryStorage().load(from: file) == latest)
}

@Test func memoryScopesRecentTurnsPerAccountWhileKeepingStandingPreferences() {
    var snapshot = SkydiveMemorySnapshot(
        customInstructions: "Keep replies concise.",
        continuityEnabled: true,
        contextAccountID: "acct_alpha",
        turns: [SkydiveMemoryTurn(role: .user, text: "Alpha turn", timestamp: sampleTime, source: "typed")]
    )
    #expect(!SkydiveMemoryFormatter.scopeTurns(to: "acct_alpha", in: &snapshot))
    #expect(snapshot.turns.count == 1)

    // Temporary logout (nil) preserves turns until another account actually signs in,
    // while includeRecentTurns: false keeps them out of an unidentified prompt.
    #expect(!SkydiveMemoryFormatter.scopeTurns(to: nil, in: &snapshot))
    #expect(snapshot.turns.count == 1)
    let withheld = SkydiveMemoryFormatter.buildContextSection(from: snapshot, includeRecentTurns: false, timeZone: utc)
    #expect(withheld.contains("Keep replies concise."))
    #expect(!withheld.contains("Alpha turn"))

    // Switching accounts clears every window, including inactive ones.
    SkydiveMemoryFormatter.createConversation(title: "Other window", now: sampleTime, in: &snapshot)
    #expect(SkydiveMemoryFormatter.scopeTurns(to: "acct_beta", in: &snapshot))
    #expect(snapshot.contextAccountID == "acct_beta")
    #expect(snapshot.conversations.isEmpty)
    #expect(snapshot.activeConversationID == nil)
    #expect(snapshot.customInstructions == "Keep replies concise.")
    #expect(snapshot.continuityEnabled)

    // Unscoped snapshot with mixed manual and legacy session turns preserves only manual notes on bind.
    var legacy = SkydiveMemorySnapshot(turns: [
        SkydiveMemoryTurn(role: .user, text: "Manual reminder", timestamp: sampleTime, source: "manual"),
        SkydiveMemoryTurn(role: .assistant, text: "Legacy session reply", timestamp: sampleTime.addingTimeInterval(10), source: "reply"),
    ])
    #expect(SkydiveMemoryFormatter.scopeTurns(to: "acct_beta", in: &legacy))
    #expect(legacy.turns.map(\.text) == ["Manual reminder"])
}

@Test func memoryInsertsLateAcknowledgedPromptBeforeEarlierFastFeedbackReply() {
    var snapshot = SkydiveMemorySnapshot()
    let submittedAt = sampleTime
    let replyAt = sampleTime.addingTimeInterval(2)
    #expect(SkydiveMemoryFormatter.appendTurn(
        SkydiveMemoryTurn(role: .assistant, text: "Fast reply", timestamp: replyAt, source: "reply"),
        into: &snapshot
    ))
    #expect(SkydiveMemoryFormatter.appendTurn(
        SkydiveMemoryTurn(role: .user, text: "Original prompt", timestamp: submittedAt, source: "typed"),
        into: &snapshot
    ))
    #expect(snapshot.turns.map(\.role) == [.user, .assistant])
    #expect(snapshot.turns.map(\.text) == ["Original prompt", "Fast reply"])

    // Duplicate late prompt within dedupe window is rejected cleanly.
    #expect(!SkydiveMemoryFormatter.appendTurn(
        SkydiveMemoryTurn(role: .user, text: "Original prompt", timestamp: submittedAt.addingTimeInterval(1), source: "typed"),
        into: &snapshot
    ))
}

@Test func memoryMigratesLegacyTurnsToAnActiveV2Conversation() throws {
    let json = """
    {
      "version": 1, "customInstructions": "Keep it brief.", "continuityEnabled": false,
      "contextAccountID": "acct_alpha", "turns": [
        {"id":"00000000-0000-0000-0000-000000000001","role":"user","text":"First","timestamp":10,"source":"typed"},
        {"id":"00000000-0000-0000-0000-000000000002","role":"assistant","text":"Last","timestamp":15,"source":"reply"}
      ]
    }
    """
    let decoder = JSONDecoder()
    for legacy in [json, json.replacingOccurrences(of: "\"turns\":", with: "\"conversations\": [], \"turns\":")] {
        let snapshot = try decoder.decode(SkydiveMemorySnapshot.self, from: Data(legacy.utf8))
        let conversation = try #require(SkydiveMemoryFormatter.activeConversation(in: snapshot))
        #expect(snapshot.conversations.count == 1)
        #expect(conversation.title.isEmpty)
        #expect(conversation.createdAt == Date(timeIntervalSinceReferenceDate: 10))
        #expect(conversation.updatedAt == Date(timeIntervalSinceReferenceDate: 15))
        #expect(conversation.turns.map(\.text) == ["First", "Last"])
        #expect(conversation.turns.map(\.source) == ["typed", "reply"])
        #expect(snapshot.contextAccountID == "acct_alpha")
        #expect(snapshot.customInstructions == "Keep it brief.")
        #expect(!snapshot.continuityEnabled)

        let data = try JSONEncoder().encode(snapshot)
        let encoded = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(encoded["version"] as? Int == 2)
        #expect(encoded["turns"] == nil)
        #expect(try decoder.decode(SkydiveMemorySnapshot.self, from: data) == snapshot)
    }
}

@Test func memoryManagesConversationsAndPrunesLeastRecentlyUpdated() throws {
    var snapshot = SkydiveMemorySnapshot()
    let first = SkydiveMemoryFormatter.createConversation(now: sampleTime, in: &snapshot, maxConversations: 2)
    let second = SkydiveMemoryFormatter.createConversation(now: sampleTime.addingTimeInterval(1), in: &snapshot, maxConversations: 2)
    #expect(SkydiveMemoryFormatter.selectConversation(id: first.id, in: &snapshot))
    #expect(SkydiveMemoryFormatter.activeConversation(in: snapshot)?.id == first.id)
    #expect(SkydiveMemoryFormatter.appendTurn(
        SkydiveMemoryTurn(role: .user, text: "Updated", timestamp: sampleTime.addingTimeInterval(2)),
        into: &snapshot
    ))

    let third = SkydiveMemoryFormatter.createConversation(now: sampleTime.addingTimeInterval(3), in: &snapshot, maxConversations: 2)
    #expect(Set(snapshot.conversations.map(\.id)) == Set([first.id, third.id]))
    #expect(snapshot.activeConversationID == third.id)
    #expect(!SkydiveMemoryFormatter.selectConversation(id: second.id, in: &snapshot))
    let longTitle = "  会话\n" + String(repeating: "👩🏽‍🚀", count: 70)
    #expect(SkydiveMemoryFormatter.renameConversation(id: first.id, title: longTitle, in: &snapshot))
    let renamed = try #require(snapshot.conversations.first { $0.id == first.id })
    #expect(renamed.title.count == SkydiveMemoryFormatter.maxConversationTitleChars)
    #expect(SkydiveMemoryFormatter.displayTitle(for: renamed, maxChars: 5) == "会话 👩🏽‍🚀…")
    #expect(renamed.turns.map(\.text) == ["Updated"])
    #expect(snapshot.activeConversationID == third.id)

    let fourth = SkydiveMemoryFormatter.createConversation(now: sampleTime.addingTimeInterval(4), in: &snapshot)
    #expect(SkydiveMemoryFormatter.deleteConversation(id: fourth.id, in: &snapshot))
    #expect(snapshot.activeConversationID == third.id)
    #expect(SkydiveMemoryFormatter.deleteConversation(id: first.id, in: &snapshot))
    #expect(snapshot.activeConversationID == third.id)
    #expect(SkydiveMemoryFormatter.deleteConversation(id: third.id, in: &snapshot))
    #expect(snapshot.activeConversationID == nil)
    #expect(!SkydiveMemoryFormatter.deleteConversation(id: first.id, in: &snapshot))
}

@Test func memoryProtectsPreviouslySelectedWindowAtCapacity() {
    var snapshot = SkydiveMemorySnapshot()
    let selected = SkydiveMemoryFormatter.createConversation(now: sampleTime, in: &snapshot)
    let inactive = SkydiveMemoryFormatter.createConversation(now: sampleTime.addingTimeInterval(1), in: &snapshot)
    let recent = SkydiveMemoryFormatter.createConversation(now: sampleTime.addingTimeInterval(2), in: &snapshot)
    #expect(SkydiveMemoryFormatter.selectConversation(id: selected.id, in: &snapshot))

    let next = SkydiveMemoryFormatter.createConversation(now: sampleTime.addingTimeInterval(3), in: &snapshot, maxConversations: 3)
    #expect(Set(snapshot.conversations.map(\.id)) == Set([selected.id, recent.id, next.id]))
    #expect(snapshot.activeConversationID == next.id)
    #expect(!SkydiveMemoryFormatter.selectConversation(id: inactive.id, in: &snapshot))

    let only = SkydiveMemoryFormatter.createConversation(now: sampleTime.addingTimeInterval(4), in: &snapshot, maxConversations: 1)
    #expect(snapshot.conversations == [only])
    #expect(snapshot.activeConversationID == only.id)
}

@Test func pinnedOfferContextHonorsCurrentContinuityAndHistory() {
    var snapshot = SkydiveMemorySnapshot(customInstructions: "Standing preference.")
    let pinned = SkydiveMemoryFormatter.createConversation(now: sampleTime, in: &snapshot)
    SkydiveMemoryFormatter.appendTurn(
        SkydiveMemoryTurn(role: .user, text: "Pinned history", timestamp: sampleTime), into: &snapshot
    )
    let other = SkydiveMemoryFormatter.createConversation(now: sampleTime, in: &snapshot)
    SkydiveMemoryFormatter.appendTurn(
        SkydiveMemoryTurn(role: .user, text: "Other window", timestamp: sampleTime), into: &snapshot
    )

    let pinnedContext = SkydiveMemoryFormatter.buildContextSection(from: snapshot, conversationID: pinned.id)
    #expect(pinnedContext.contains("Pinned history"))
    #expect(!pinnedContext.contains("Other window"))
    snapshot.continuityEnabled = false
    let preferencesOnly = SkydiveMemoryFormatter.buildContextSection(from: snapshot, conversationID: pinned.id)
    #expect(preferencesOnly.contains("Standing preference."))
    #expect(!preferencesOnly.contains("Pinned history"))
    #expect(!preferencesOnly.contains("Other window"))

    snapshot.continuityEnabled = true
    #expect(SkydiveMemoryFormatter.selectConversation(id: pinned.id, in: &snapshot))
    snapshot.turns = []
    #expect(SkydiveMemoryFormatter.selectConversation(id: other.id, in: &snapshot))
    #expect(SkydiveMemoryFormatter.buildContextSection(from: snapshot, conversationID: pinned.id) == preferencesOnly)
    #expect(SkydiveMemoryFormatter.deleteConversation(id: pinned.id, in: &snapshot))
    #expect(SkydiveMemoryFormatter.buildContextSection(from: snapshot, conversationID: pinned.id) == preferencesOnly)
}

@Test func memorySharesPreferencesButOnlyInjectsTheActiveWindow() throws {
    var snapshot = SkydiveMemorySnapshot(customInstructions: "Use metric units.")
    let first = SkydiveMemoryFormatter.createConversation(now: sampleTime, in: &snapshot)
    SkydiveMemoryFormatter.appendTurn(SkydiveMemoryTurn(role: .assistant, text: "Opening reply", timestamp: sampleTime), into: &snapshot)
    let opening = try #require(SkydiveMemoryFormatter.activeConversation(in: snapshot))
    #expect(SkydiveMemoryFormatter.displayTitle(for: opening) == "Opening reply")
    SkydiveMemoryFormatter.appendTurn(SkydiveMemoryTurn(role: .user, text: "   Trip\nbudget  ", timestamp: sampleTime), into: &snapshot)
    let untitled = try #require(SkydiveMemoryFormatter.activeConversation(in: snapshot))
    #expect(SkydiveMemoryFormatter.displayTitle(for: untitled) == "Trip budget")

    let second = SkydiveMemoryFormatter.createConversation(now: sampleTime, in: &snapshot)
    #expect(SkydiveMemoryFormatter.displayTitle(for: second).isEmpty)
    let newContext = SkydiveMemoryFormatter.buildContextSection(from: snapshot)
    #expect(newContext.contains("Use metric units."))
    #expect(!newContext.contains("Trip budget"))
    SkydiveMemoryFormatter.appendTurn(SkydiveMemoryTurn(role: .user, text: "Dinner plans", timestamp: sampleTime), into: &snapshot)
    let secondContext = SkydiveMemoryFormatter.buildContextSection(from: snapshot)
    #expect(secondContext.contains("Dinner plans"))
    #expect(!secondContext.contains("Opening reply"))

    #expect(SkydiveMemoryFormatter.selectConversation(id: first.id, in: &snapshot))
    let reopened = SkydiveMemoryFormatter.buildContextSection(from: snapshot)
    #expect(reopened.contains("Use metric units."))
    #expect(reopened.contains("Trip budget"))
    #expect(!reopened.contains("Dinner plans"))
}

@Test func memoryPinsLateTurnsAndIgnoresWritesToDeletedWindows() throws {
    var snapshot = SkydiveMemorySnapshot()
    let first = SkydiveMemoryFormatter.createConversation(now: sampleTime, in: &snapshot)
    let next = SkydiveMemoryFormatter.createConversation(now: sampleTime, in: &snapshot)
    let reply = SkydiveMemoryTurn(role: .assistant, text: "Late reply", timestamp: sampleTime.addingTimeInterval(2))
    let prompt = SkydiveMemoryTurn(role: .user, text: "Earlier prompt", timestamp: sampleTime.addingTimeInterval(1))
    #expect(SkydiveMemoryFormatter.appendTurn(reply, into: &snapshot, conversationID: first.id))
    #expect(SkydiveMemoryFormatter.appendTurn(prompt, into: &snapshot, conversationID: first.id))
    #expect(!SkydiveMemoryFormatter.appendTurn(reply, into: &snapshot, conversationID: first.id))
    let original = try #require(snapshot.conversations.first { $0.id == first.id })
    #expect(original.turns == [prompt, reply])
    #expect(original.updatedAt == reply.timestamp)
    #expect(snapshot.activeConversationID == next.id)
    #expect(snapshot.turns.isEmpty)

    #expect(SkydiveMemoryFormatter.deleteConversation(id: first.id, in: &snapshot))
    #expect(!SkydiveMemoryFormatter.appendTurn(reply, into: &snapshot, conversationID: first.id))
    #expect(snapshot.conversations == [next])
}
