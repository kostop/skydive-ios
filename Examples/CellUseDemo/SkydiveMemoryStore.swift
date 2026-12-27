import Foundation
import Observation
import PhoneProbeCore

@MainActor @Observable final class SkydiveMemoryStore {
    static let shared = SkydiveMemoryStore()

    private var snapshot = SkydiveMemorySnapshot()
    private(set) var storageError = false
    private let file = URL.applicationSupportDirectory.appending(path: "Memory/memory.json")
    private let storage = SkydiveMemoryStorage()
    @ObservationIgnored private var loaded = false
    @ObservationIgnored private var hasPendingSave = false
    @ObservationIgnored private var saveTicket: UInt64 = 0

    var isLoaded: Bool { loaded }
    var customInstructions: String { snapshot.customInstructions }
    var continuityEnabled: Bool { snapshot.continuityEnabled }
    var conversations: [SkydiveConversation] { snapshot.conversations }
    var activeConversationID: UUID? { snapshot.activeConversationID }
    var activeConversation: SkydiveConversation? { SkydiveMemoryFormatter.activeConversation(in: snapshot) }

    private func accountScope(_ accountKey: String?) -> String? {
        let trimmed = accountKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed?.isEmpty == false ? trimmed : nil
    }

    func canAccessRecentTurns(forAccount accountKey: String?) -> Bool {
        guard loaded else { return false }
        if let owner = snapshot.contextAccountID { return owner == accountScope(accountKey) }
        return conversations.allSatisfy { $0.turns.allSatisfy { $0.source == "manual" } }
    }

    func visibleConversations(forAccount accountKey: String?) -> [SkydiveConversation] {
        canAccessRecentTurns(forAccount: accountKey) ? conversations : []
    }

    func visibleTurns(forAccount accountKey: String?) -> [SkydiveMemoryTurn] {
        canAccessRecentTurns(forAccount: accountKey) ? snapshot.turns : []
    }

    func hasActiveMemory(forAccount accountKey: String?) -> Bool {
        !customInstructions.isEmpty || (continuityEnabled && !visibleTurns(forAccount: accountKey).isEmpty)
    }

    private init() { load() }

    func load() {
        if loaded {
            retryPendingSaveIfNeeded()
            return
        }
        do {
            snapshot = try storage.load(from: file)
            loaded = true
            hasPendingSave = false
            storageError = false
        } catch CocoaError.fileReadNoSuchFile {
            loaded = true
            hasPendingSave = false
            storageError = false
        } catch {
            storageError = true
        }
    }

    func retryPendingSaveIfNeeded() {
        guard loaded, hasPendingSave else { return }
        save()
    }

    func syncAccount(_ accountKey: String?) {
        load()
        guard loaded else { return }
        if SkydiveMemoryFormatter.scopeTurns(to: accountKey, in: &snapshot) {
            save()
        }
    }

    func setCustomInstructions(_ text: String) {
        load()
        guard loaded else { return }
        let clean = SkydiveMemoryFormatter.sanitize(text, maxChars: SkydiveMemoryFormatter.maxCustomInstructionsChars)
        guard customInstructions != clean else { return }
        snapshot.customInstructions = clean
        save()
    }

    func setContinuityEnabled(_ enabled: Bool) {
        load()
        guard loaded, continuityEnabled != enabled else { return }
        snapshot.continuityEnabled = enabled
        save()
    }

    @discardableResult
    func createNewConversation(title: String = "", accountKey: String? = nil) -> SkydiveConversation? {
        load()
        guard canAccessRecentTurns(forAccount: accountKey) else { return nil }
        SkydiveMemoryFormatter.scopeTurns(to: accountKey, in: &snapshot)
        let conversation = SkydiveMemoryFormatter.createConversation(title: title, in: &snapshot)
        save()
        return conversation
    }

    func canCreateConversation(forAccount accountKey: String?) -> Bool {
        syncAccount(accountKey)
        return canAccessRecentTurns(forAccount: accountKey)
    }

    func prepareConversation(accountKey: String?, forceNew: Bool = false) -> UUID? {
        syncAccount(accountKey)
        guard canAccessRecentTurns(forAccount: accountKey) else { return nil }
        if !forceNew, let activeConversationID { return activeConversationID }
        return createNewConversation(accountKey: accountKey)?.id
    }

    @discardableResult
    func selectConversation(_ id: UUID, accountKey: String? = nil) -> Bool {
        load()
        guard canAccessRecentTurns(forAccount: accountKey) else { return false }
        if activeConversationID == id { return true }
        guard SkydiveMemoryFormatter.selectConversation(id: id, in: &snapshot) else { return false }
        save()
        return true
    }

    @discardableResult
    func renameConversation(_ id: UUID, title: String, accountKey: String? = nil) -> Bool {
        load()
        guard canAccessRecentTurns(forAccount: accountKey),
              SkydiveMemoryFormatter.renameConversation(id: id, title: title, in: &snapshot) else { return false }
        save()
        return true
    }

    @discardableResult
    func deleteConversation(_ id: UUID, accountKey: String? = nil) -> Bool {
        load()
        guard canAccessRecentTurns(forAccount: accountKey) else { return false }
        var updated = snapshot
        guard SkydiveMemoryFormatter.deleteConversation(id: id, in: &updated) else { return false }
        return saveSync(updated)
    }

    func record(
        role: SkydiveMemoryRole, text: String, source: String, date: Date = Date(),
        accountKey: String? = nil, conversationID: UUID? = nil
    ) {
        let scope = accountScope(accountKey)
        guard scope != nil || source == "manual" else { return }
        load()
        // A late live event must never re-bind storage to an old account.
        guard loaded, continuityEnabled, snapshot.contextAccountID == scope else { return }
        let added = SkydiveMemoryFormatter.appendTurn(
            SkydiveMemoryTurn(role: role, text: text, timestamp: date, source: source),
            into: &snapshot, conversationID: conversationID
        )
        if added { save() }
    }

    @discardableResult
    func addManualNote(_ text: String, accountKey: String? = nil) -> Bool {
        load()
        guard canAccessRecentTurns(forAccount: accountKey) else { return false }
        let scoped = SkydiveMemoryFormatter.scopeTurns(to: accountKey, in: &snapshot)
        let added = SkydiveMemoryFormatter.appendTurn(SkydiveMemoryTurn(role: .user, text: text, source: "manual"), into: &snapshot)
        if scoped || added { save() }
        return added
    }

    func removeTurns(at offsets: IndexSet, accountKey: String? = nil) {
        load()
        guard loaded, canAccessRecentTurns(forAccount: accountKey), !offsets.isEmpty else { return }
        var turns = snapshot.turns
        for index in offsets.reversed() { turns.remove(at: index) }
        snapshot.turns = turns
        save()
    }

    @discardableResult
    func clearRecentContext(conversationID: UUID, accountKey: String?) -> Bool {
        load()
        guard activeConversationID == conversationID, canAccessRecentTurns(forAccount: accountKey) else { return false }
        guard !snapshot.turns.isEmpty || hasPendingSave else { return true }
        var cleared = snapshot
        cleared.turns = []
        return saveSync(cleared)
    }

    @discardableResult
    func clearAllConversations() -> Bool {
        load()
        // As before, unreadable memory must not trap the user in a signed-in state.
        guard loaded else { return true }
        let needsSave = !conversations.isEmpty || hasPendingSave
        guard needsSave || snapshot.contextAccountID != nil else { return true }
        var cleared = snapshot
        cleared.conversations.removeAll()
        cleared.activeConversationID = nil
        cleared.contextAccountID = nil
        return saveSync(cleared) || !needsSave
    }

    func clearLongTermMemory() {
        load()
        guard loaded else { return }
        if snapshot.customInstructions.isEmpty && !hasPendingSave {
            return
        }
        var cleared = snapshot
        cleared.customInstructions = ""
        saveSync(cleared)
    }

    @discardableResult
    func clearAll() -> Bool {
        saveTicket &+= 1
        do {
            try storage.clearSync(file: file)
            snapshot = SkydiveMemorySnapshot()
            loaded = true
            hasPendingSave = false
            storageError = false
            return true
        } catch {
            storageError = true
            return false
        }
    }

    func promptContextSection(forAccount accountKey: String?, conversationID: UUID?) -> String {
        load()
        guard loaded else { return "" }
        return SkydiveMemoryFormatter.buildContextSection(
            from: snapshot, includeRecentTurns: conversationID != nil && canAccessRecentTurns(forAccount: accountKey),
            conversationID: conversationID
        )
    }

    private func save() {
        guard loaded else { return }
        hasPendingSave = true
        saveTicket &+= 1
        let ticket = saveTicket
        storage.saveAsync(snapshot, to: file) { [weak self] ok in
            Task { @MainActor [weak self] in
                guard let self, self.saveTicket == ticket else { return }
                self.hasPendingSave = !ok
                self.storageError = !ok
            }
        }
    }

    @discardableResult
    private func saveSync(_ updated: SkydiveMemorySnapshot) -> Bool {
        saveTicket &+= 1
        do {
            try storage.saveSync(updated, to: file)
            snapshot = updated
            hasPendingSave = false
            storageError = false
            return true
        } catch {
            storageError = true
            return false
        }
    }
}
