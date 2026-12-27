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
    var hasUnsavedChanges: Bool { hasPendingSave }
    var customInstructions: String { snapshot.customInstructions }
    var continuityEnabled: Bool { snapshot.continuityEnabled }
    var turns: [SkydiveMemoryTurn] { snapshot.turns }

    func canAccessRecentTurns(forAccount accountKey: String?) -> Bool {
        guard loaded else { return false }
        let trimmed = accountKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let scope = trimmed, !scope.isEmpty {
            return snapshot.contextAccountID == scope ||
                (snapshot.contextAccountID == nil && snapshot.turns.allSatisfy { $0.source == "manual" })
        }
        return snapshot.contextAccountID == nil && snapshot.turns.allSatisfy { $0.source == "manual" }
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

    func record(role: SkydiveMemoryRole, text: String, source: String, date: Date = Date(), accountKey: String? = nil) {
        load()
        guard loaded, continuityEnabled else { return }
        let scoped: Bool
        if let accountKey {
            scoped = SkydiveMemoryFormatter.scopeTurns(to: accountKey, in: &snapshot)
        } else if snapshot.contextAccountID != nil {
            // Never mix unidentified turns into an account-scoped history.
            return
        } else {
            scoped = false
        }
        let added = SkydiveMemoryFormatter.appendTurn(
            SkydiveMemoryTurn(role: role, text: text, timestamp: date, source: source),
            into: &snapshot
        )
        if scoped || added { save() }
    }

    @discardableResult
    func addManualNote(_ text: String, accountKey: String? = nil) -> Bool {
        load()
        guard loaded else { return false }
        let trimmed = accountKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        let scope = (trimmed?.isEmpty == false) ? trimmed : nil
        if scope == nil && snapshot.contextAccountID != nil {
            return false
        }
        let scoped = SkydiveMemoryFormatter.scopeTurns(to: scope, in: &snapshot)
        let added = SkydiveMemoryFormatter.appendTurn(SkydiveMemoryTurn(role: .user, text: text, source: "manual"), into: &snapshot)
        if scoped || added { save() }
        return added
    }

    func removeTurns(at offsets: IndexSet, accountKey: String? = nil) {
        load()
        guard loaded, canAccessRecentTurns(forAccount: accountKey), !offsets.isEmpty else { return }
        for index in offsets.reversed() { snapshot.turns.remove(at: index) }
        save()
    }

    @discardableResult
    func clearRecentContext() -> Bool {
        load()
        guard loaded else { return false }
        if snapshot.turns.isEmpty && snapshot.contextAccountID == nil && !hasPendingSave {
            return true
        }
        var cleared = snapshot
        cleared.turns.removeAll()
        cleared.contextAccountID = nil
        return saveSync(cleared)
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

    func promptContextSection(forAccount accountKey: String? = nil) -> String {
        load()
        guard loaded else { return "" }
        if let accountKey {
            if SkydiveMemoryFormatter.scopeTurns(to: accountKey, in: &snapshot) {
                save()
            }
            return SkydiveMemoryFormatter.buildContextSection(from: snapshot, includeRecentTurns: true)
        }
        let allowUnscopedManual = snapshot.contextAccountID == nil && snapshot.turns.allSatisfy { $0.source == "manual" }
        return SkydiveMemoryFormatter.buildContextSection(from: snapshot, includeRecentTurns: allowUnscopedManual)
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
