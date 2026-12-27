@preconcurrency import ActivityKit
import SkydiveLocalization
import Foundation

@MainActor final class SessionActivity {
    private var current: Activity<SkydiveAttributes>?
    private var state = SkydiveAttributes.ContentState()
    private var dispatch = IslandDispatchState()
    private var sessionActive = false
    private weak var trackedAudio: SkydiveAudio?
    private var waveform: Task<Void, Never>?
    private var stateObserver: Task<Void, Never>?
    private var startRetry: Task<Void, Never>?
    private var pending: Task<Void, Never>?

    static func clearPreviousSessions() {
        for activity in Activity<SkydiveAttributes>.activities {
            Task { await activity.end(nil, dismissalPolicy: .immediate) }
        }
    }

    static func alertTitle(for kind: SessionNote.Kind, hidden: Bool) -> String {
        if hidden { return String(localized: "Skydive replied", bundle: SkydiveLanguage.bundle, locale: SkydiveLanguage.current.locale) }
        switch kind {
        case .reply: return "Skydive"
        case .done: return String(localized: "Skydive · Done", bundle: SkydiveLanguage.bundle, locale: SkydiveLanguage.current.locale)
        case .help: return String(localized: "Skydive needs help", bundle: SkydiveLanguage.bundle, locale: SkydiveLanguage.current.locale)
        case .progress: return "Skydive"
        }
    }

    private static func alertConfiguration(for note: SessionNote, hidden: Bool) -> AlertConfiguration {
        let title = alertTitle(for: note.kind, hidden: hidden)
        let body = hidden ? String(localized: "Open Skydive to read the reply.", bundle: SkydiveLanguage.bundle, locale: SkydiveLanguage.current.locale) : note.text
        return AlertConfiguration(title: "\(title)", body: "\(body)", sound: .default)
    }

    private static func relevanceScore(for state: SkydiveAttributes.ContentState) -> Double {
        if state.feedbackNote?.needsAlert == true { return 100 }
        if state.issue != nil { return 80 }
        return state.sharingActive ? 60 : 20
    }

    private static func isLive(_ activity: Activity<SkydiveAttributes>?) -> Bool {
        guard let activity else { return false }
        return activity.activityState == .active || activity.activityState == .stale
    }

    func setBackgrounded(_ value: Bool) {
        dispatch.setBackgrounded(value)
        if !value && sessionActive {
            ensureActive()
        }
    }

    func start() {
        sessionActive = true
        startRetry?.cancel()
        startRetry = nil
        if Self.isLive(current) { return }
        detachDeadActivity()
        state = .init()
        dispatch.clearAlertState()
        if !requestActivity() {
            scheduleStartRetry()
        }
    }

    func ensureActive() {
        guard sessionActive else { return }
        if Self.isLive(current) { return }
        detachDeadActivity()
        if requestActivity(), let audio = trackedAudio {
            follow(audio)
        }
    }

    @discardableResult
    private func requestActivity() -> Bool {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return false }
        // End any lingering activities from a previous session before requesting a fresh one.
        let stale = Activity<SkydiveAttributes>.activities
        for old in stale {
            Task { await old.end(nil, dismissalPolicy: .immediate) }
        }
        let content = ActivityContent(
            state: state,
            staleDate: nil,
            relevanceScore: Self.relevanceScore(for: state)
        )
        guard let created = try? Activity.request(
            attributes: SkydiveAttributes(languageID: SkydiveLanguage.current.rawValue),
            content: content,
            pushType: nil
        ) else { return false }
        current = created
        observeState(of: created)
        return true
    }

    private func observeState(of activity: Activity<SkydiveAttributes>) {
        stateObserver?.cancel()
        stateObserver = Task { [weak self] in
            for await activityState in activity.activityStateUpdates {
                guard !Task.isCancelled, let self, self.current === activity else { return }
                if activityState == .dismissed || activityState == .ended {
                    self.detachDeadActivity()
                    return
                }
            }
        }
    }

    private func detachDeadActivity() {
        stateObserver?.cancel()
        stateObserver = nil
        waveform?.cancel()
        waveform = nil
        current = nil
        pending?.cancel()
        pending = nil
        dispatch.resetSession()
    }

    private func scheduleStartRetry() {
        startRetry?.cancel()
        startRetry = Task { [weak self] in
            for delayMs in [150, 500] {
                do { try await Task.sleep(for: .milliseconds(delayMs), clock: .continuous) } catch { return }
                guard !Task.isCancelled, let self, self.sessionActive, !Self.isLive(self.current) else { return }
                if self.requestActivity() {
                    if let audio = self.trackedAudio {
                        self.follow(audio)
                    }
                    return
                }
            }
        }
    }

    func update(_ phase: SkydiveAttributes.Phase) {
        guard phase != state.phase else { return }
        let wasAlert = state.feedbackNote?.needsAlert == true
        state.phase = phase
        if !phase.sharingActive {
            dispatch.clearAlertState()
            state.issue = nil
            state.levels = Array(repeating: 0, count: 5)
        } else if wasAlert {
            dispatch.clearAlertState()
        }
        if phase == .paused {
            waveform?.cancel()
            waveform = nil
        }
        if case .feedback(let note) = phase, note.kind == .progress { /* Keep the badge steady. */ }
        else { state.turns += 1 }
        publish()
    }

    func setIssue(_ issue: ControlIssue?) {
        guard state.issue != issue else { return }
        state.issue = issue
        guard Self.isLive(current) else { return }
        publish()
    }

    // Preempt any in-flight waveform/progress update so the reply alert hits
    // ActivityKit immediately with top relevance and no clobbering follow-up.
    func requestReply(_ note: SessionNote, hidden: Bool = false) -> Bool {
        if !Self.isLive(current) {
            ensureActive()
        }
        guard let current, Self.isLive(current) else { return false }
        state.phase = .feedback(note)
        state.levels = [0, 0, 0, 0, 0]
        state.turns += 1
        let now = ProcessInfo.processInfo.systemUptime
        let plan = dispatch.enqueueReply(note, hidden: hidden, now: now)
        if plan.preemptNonAlert {
            pending?.cancel()
            pending = nil
        }
        if plan.startLoop {
            startPublishLoop(for: current, generation: plan.generation, urgent: true)
        }
        return true
    }

    func follow(_ audio: SkydiveAudio) {
        trackedAudio = audio
        waveform?.cancel()
        guard Self.isLive(current) else { return }
        waveform = Task { [weak self, weak audio] in
            var meter = VoiceMeter()
            var envelope = IslandEnvelope()
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(40), tolerance: .milliseconds(5), clock: .continuous) } catch { return }
                guard !Task.isCancelled, let self, let audio, Self.isLive(self.current) else { return }
                let now = ProcessInfo.processInfo.systemUptime
                guard self.dispatch.canPublishWaveform(
                    now: now,
                    feedback: self.state.feedbackNote,
                    sharingActive: self.state.sharingActive
                ) else {
                    if !self.state.sharingActive || self.state.feedbackNote?.needsAlert == true {
                        envelope = IslandEnvelope()
                    }
                    continue
                }
                guard let next = envelope.update(meter.sample(audio.waveformSnapshot)),
                      next != self.state.levels else { continue }
                self.state.levels = next
                self.publish()
            }
        }
    }

    func performedAction() {
        guard Self.isLive(current), state.sharingActive else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard dispatch.canPublishActionTurn(now: now, feedback: state.feedbackNote) else { return }
        state.turns += 1
        publish()
    }

    private func publish() {
        guard let current, Self.isLive(current) else { return }
        let plan = dispatch.scheduleNonAlert()
        guard plan.startLoop else { return }
        startPublishLoop(for: current, generation: plan.generation, urgent: false)
    }

    private func startPublishLoop(
        for current: Activity<SkydiveAttributes>,
        generation: UInt64,
        urgent: Bool
    ) {
        let priority: TaskPriority = urgent ? .userInitiated : .medium
        pending = Task(priority: priority) { [weak self] in
            guard let self else { return }
            while !Task.isCancelled, self.current === current, self.dispatch.generation == generation {
                let nextReply = self.dispatch.takeNextReply()
                let alert: AlertConfiguration?
                let sent: SkydiveAttributes.ContentState
                let score: Double
                if let nextReply {
                    var replyState = self.state
                    replyState.phase = .feedback(nextReply.note)
                    replyState.levels = [0, 0, 0, 0, 0]
                    if self.dispatch.pendingReply == nil {
                        self.state = replyState
                    }
                    sent = replyState
                    score = 100
                    alert = Self.alertConfiguration(for: nextReply.note, hidden: nextReply.hidden)
                } else {
                    sent = self.state
                    score = Self.relevanceScore(for: sent)
                    alert = nil
                }
                await current.update(
                    ActivityContent(state: sent, staleDate: nil, relevanceScore: score),
                    alertConfiguration: alert
                )
                guard !Task.isCancelled, self.current === current, self.dispatch.generation == generation else { return }
                if nextReply != nil {
                    self.dispatch.didFinishAlert(now: ProcessInfo.processInfo.systemUptime)
                }
                if self.dispatch.pendingReply == nil {
                    if self.state == sent { break }
                    if nextReply != nil && self.state.phase == sent.phase && self.state.issue == sent.issue {
                        break
                    }
                }
            }
            if self.current === current, self.dispatch.generation == generation {
                self.dispatch.finishLoop(generation: generation)
                self.pending = nil
            }
        }
    }

    func end(issue: ControlIssue? = nil) {
        sessionActive = false
        trackedAudio = nil
        startRetry?.cancel()
        startRetry = nil
        stateObserver?.cancel()
        stateObserver = nil
        waveform?.cancel()
        waveform = nil
        let wasAlert = dispatch.pendingIsAlert
        dispatch.resetSession()
        guard let current else {
            pending?.cancel()
            pending = nil
            return
        }
        self.current = nil
        let previous = pending
        pending = nil
        if !wasAlert { previous?.cancel() }
        Task {
            await previous?.value
            if let issue {
                var final = SkydiveAttributes.ContentState(phase: .paused)
                final.issue = issue
                await current.end(
                    ActivityContent(state: final, staleDate: nil, relevanceScore: 80),
                    dismissalPolicy: .after(Date().addingTimeInterval(15))
                )
            } else {
                await current.end(nil, dismissalPolicy: .immediate)
            }
        }
    }
}
