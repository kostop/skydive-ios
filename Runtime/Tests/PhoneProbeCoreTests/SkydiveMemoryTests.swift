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

    // Switching to another account clears recent turns and preserves standing preferences.
    #expect(SkydiveMemoryFormatter.scopeTurns(to: "acct_beta", in: &snapshot))
    #expect(snapshot.contextAccountID == "acct_beta")
    #expect(snapshot.turns.isEmpty)
    #expect(snapshot.customInstructions == "Keep replies concise.")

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
