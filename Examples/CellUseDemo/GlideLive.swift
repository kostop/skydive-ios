import SkydiveLocalization
import AVFoundation
import UIKit
import UserNotifications
import CellUse
import CellUseRuntime
import DeviceHubClient
import DeviceHubCore
import DeviceHubMedia
import Foundation
import PhoneProbeCore
@preconcurrency import WebRTC

extension RemoteDisplayFrame {
    var glideGeometry: GlideScreenGeometry? {
        let geometry = GlideScreenGeometry(nativePixels: metadata.pixelSize, orientation: metadata.orientation)
        return geometry.matchesScreenshot(width: image.width, height: image.height) ? geometry : nil
    }
}

private struct IncomingEvent: Sendable {
    let data: Data
    let arrival: Double
}

private struct IncomingFeedback: Sendable {
    let feedback: FastFeedback
    let arrival: Double
}

private final class Events: NSObject, RTCDataChannelDelegate {
    let stream: AsyncStream<IncomingEvent>
    let feedbackStream: AsyncStream<IncomingFeedback>
    private let sink: AsyncStream<IncomingEvent>.Continuation
    private let feedbackSink: AsyncStream<IncomingFeedback>.Continuation
    override init() {
        (stream,sink) = AsyncStream.makeStream(of:IncomingEvent.self,bufferingPolicy:.bufferingOldest(128))
        (feedbackStream,feedbackSink) = AsyncStream.makeStream(of:IncomingFeedback.self,bufferingPolicy:.bufferingOldest(256))
        super.init()
    }
    func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {
        if dataChannel.readyState == .closed {
            sink.finish()
            feedbackSink.finish()
        }
    }
    func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        let arrival = ProcessInfo.processInfo.systemUptime
        if let fast = ReplyPipeline.extractFastFeedback(from:buffer.data) {
            if case .ignore = fast { return }
            if case .dropped = feedbackSink.yield(IncomingFeedback(feedback:fast,arrival:arrival)) {
                if case .inkBatch = fast {
                    if case .dropped = sink.yield(IncomingEvent(data:buffer.data,arrival:arrival)) { sink.finish() }
                }
            }
            return
        }
        if case .dropped = sink.yield(IncomingEvent(data:buffer.data,arrival:arrival)) { sink.finish() }
    }
    func finish() {
        sink.finish()
        feedbackSink.finish()
    }
}

@MainActor @Observable final class GlideLive {
    private static let ssl: Void = { RTCInitializeSSL() }()
    @ObservationIgnored private var capture: SkydiveAudio?
    @ObservationIgnored private var callFactory: RTCPeerConnectionFactory?
    struct CapturedNote: Sendable {
        let sequence: Int
        let kind: String
        let text: String
        let at: Double
        let isTransientNavigation: Bool

        init(sequence: Int, kind: String, text: String, at: Double, isTransientNavigation: Bool = false) {
            self.sequence = sequence
            self.kind = kind
            self.text = text
            self.at = at
            self.isTransientNavigation = isTransientNavigation
        }
    }

    private(set) var active = false
    private(set) var connected = false
    private(set) var sessionReady = false
    private(set) var micMuted = false
    private(set) var message = ""
    private(set) var lastFailureDetail = ""
    private var phoneActionInFlight = false
    var actionInFlight: Bool { phoneActionInFlight || !activeMCPTasks.isEmpty }

    /// An expired notice is presentation-only; leave active sessions and diagnostics intact.
    func refreshLanguagePresentation() {
        guard !active else { return }
        message = ""
    }
    private(set) var note: SessionNote?
    static let idleSleepDefaultsKey = "skydive.idleSleepSeconds"

    private(set) var lastActivityAt: Double = 0
    private(set) var lastActivitySource: String = ""
    private var idlePolicy = IdleSleepPolicy(
        timeoutSeconds: GlideLive.loadIdleSleepSeconds(),
        startedAt: 0,
        source: "start"
    )
    private var idleWatchdog: Task<Void, Never>?
    private var noteLog: [CapturedNote] = []
    private var nextNoteSequence = 0
    @ObservationIgnored private var stoppedPromptResults: (generation: UUID, notes: [CapturedNote], inputs: Int)?

    static func loadIdleSleepSeconds() -> Double {
        if UserDefaults.standard.object(forKey: idleSleepDefaultsKey) == nil {
            return IdleSleepPolicy.defaultTimeoutSeconds
        }
        return IdleSleepPolicy.sanitizeTimeout(UserDefaults.standard.double(forKey: idleSleepDefaultsKey))
    }

    var idleSleepSeconds: Double {
        get { idlePolicy.timeoutSeconds }
        set {
            let clean = IdleSleepPolicy.sanitizeTimeout(newValue)
            idlePolicy.setTimeout(clean)
            UserDefaults.standard.set(clean, forKey: Self.idleSleepDefaultsKey)
        }
    }

    var idleRemainingSeconds: Double? {
        guard active else { return nil }
        var effective = idlePolicy
        let kbAt = SkydiveKeyboardBridge.shared.lastCommandAt
        if kbAt > effective.lastActivityAt {
            effective.recordActivity(at: kbAt, source: "keyboard")
        }
        return effective.remainingSeconds(at: ProcessInfo.processInfo.systemUptime)
    }

    func noteUserActivity(source: String, at now: Double = ProcessInfo.processInfo.systemUptime) {
        idlePolicy.recordActivity(at: now, source: source)
        lastActivityAt = idlePolicy.lastActivityAt
        lastActivitySource = idlePolicy.lastActivitySource
    }

    private func startIdleWatchdog(generation id: UUID) {
        idleWatchdog?.cancel()
        idleWatchdog = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                guard let self, self.active, self.generation == id else { return }
                let timeout = Self.loadIdleSleepSeconds()
                self.idlePolicy.setTimeout(timeout)
                guard timeout > 0 else { continue }
                let kbAt = SkydiveKeyboardBridge.shared.lastCommandAt
                if kbAt > self.idlePolicy.lastActivityAt {
                    self.noteUserActivity(source: "keyboard", at: kbAt)
                }
                let now = ProcessInfo.processInfo.systemUptime
                if self.idlePolicy.shouldSleep(at: now) {
                    let label = IdleSleepPolicy.formatDuration(timeout)
                    self.stop("Auto-sleep: no voice, MCP, or keyboard input for \(label).", .idleTimeout)
                    return
                }
            }
        }
    }
    private enum TextInputError: LocalizedError, Equatable {
        case closed, sendFailed, ackTimeout

        var errorDescription: String? {
            switch self {
            case .closed: "Skydive command channel is closed."
            case .sendFailed: "Could not send text prompt on command channel."
            case .ackTimeout: "Timed out waiting for input.accepted from Skydive."
            }
        }
    }

    private var pendingInitialPrompt: String?
    private var sessionReadyWaiters: [UUID: CheckedContinuation<Bool, Never>] = [:]
    private var pendingInputAcks: [String: CheckedContinuation<Void, Error>] = [:]
    private var activeMCPTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var pendingAssistantTranscripts: [String: (text: String, date: Date)] = [:]
    @ObservationIgnored private var pendingAssistantTranscriptOrder: [String] = []
    private var lastHelp: (text:String, time:Double)?
    private var lastServerReplyAt = -Double.infinity
    private var noteExpiry: Task<Void,Never>?
    private var acceptingNotesSince = Double.infinity

    private func recordCapturedNote(_ note: SessionNote, at: Double, isTransientNavigation: Bool = false) {
        nextNoteSequence += 1
        if note.kind == .reply || note.kind == .done {
            noteUserActivity(source: "reply", at: at)
        } else {
            lastActivityAt = max(lastActivityAt, at)
        }
        noteLog.append(CapturedNote(sequence: nextNoteSequence, kind: note.kind.rawValue, text: note.text, at: at, isTransientNavigation: isTransientNavigation))
        if noteLog.count > 60 {
            noteLog.removeFirst(noteLog.count - 60)
        }
    }

    var currentNoteSequence: Int { nextNoteSequence }

    func promptResults(for generation: UUID, after sequence: Int) -> (notes: [CapturedNote], inputs: Int)? {
        if self.generation == generation {
            return (noteLog.filter { $0.sequence > sequence }, inputs)
        }
        guard let stoppedPromptResults, stoppedPromptResults.generation == generation else { return nil }
        return (stoppedPromptResults.notes.filter { $0.sequence > sequence }, stoppedPromptResults.inputs)
    }

    private func display(_ next: SessionNote?, arrival: Double? = nil, isTransientNavigation: Bool = false) {
        guard streaming else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if ReplyPipeline.shouldIgnoreDisplay(
            incoming:next,
            current:note,
            isLocal:arrival == nil,
            sinceLastServerReply:now - lastServerReplyAt
        ) { return }
        if let next, next.kind == .help, arrival == nil {
            if let lastHelp, lastHelp.text == next.text, now - lastHelp.time < 15 { return }
            lastHelp = (next.text,now)
        }
        guard note != next || arrival != nil else { return }
        let start = ProcessInfo.processInfo.systemUptime
        noteExpiry?.cancel()
        note = next
        if let next, next.needsAlert, arrival != nil {
            lastServerReplyAt = start
        }
        var islandRequested: Bool?
        if let next {
            recordCapturedNote(next, at: arrival ?? start, isTransientNavigation: isTransientNavigation)
            let hidePreview = UserDefaults.standard.bool(forKey:"replies.private")
            let preview = next.islandPreview(hidden:hidePreview)
            if next.needsAlert {
                let requested = activity.requestReply(preview,hidden:hidePreview)
                islandRequested = requested
                if !requested && leftApp {
                    deliverFallbackNotification(preview,hidden:hidePreview)
                }
            } else {
                activity.update(.feedback(preview))
            }
        } else {
            activity.update(audioReady ? .sharing : .ready)
        }
        diagnostics.record(.feedback,.processed,since:start,arrival:arrival,
            notice:next.flatMap { GlideReport.Notice(rawValue:$0.kind.rawValue) } ?? .cleared,
            islandRequested:islandRequested)
        guard let next else { return }
        let lifetime: Int = switch next.kind {
        case .reply: 24
        case .done, .help: 18
        case .progress: 5
        }
        noteExpiry = Task { [weak self] in
            do { try await Task.sleep(for:.seconds(lifetime)) } catch { return }
            self?.display(nil)
        }
    }

    private func deliverFallbackNotification(_ preview: SessionNote, hidden: Bool) {
        let title = SessionActivity.alertTitle(for:preview.kind,hidden:hidden)
        let body = hidden ? String(localized: "Open Skydive to read the reply.", bundle: .skydive, locale: .skydive) : preview.text
        Task {
            let center = UNUserNotificationCenter.current()
            let settings = await center.notificationSettings()
            let status = settings.authorizationStatus
            guard status == .authorized || status == .provisional else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            content.interruptionLevel = .active
            let request = UNNotificationRequest(
                identifier:"skydive-reply-\(UUID().uuidString)",
                content:content,
                trigger:nil
            )
            try? await center.add(request)
        }
    }

    private func clearNotes() {
        lastHelp = nil
        lastServerReplyAt = -Double.infinity
        acceptingNotesSince = .infinity
        noteExpiry?.cancel()
        noteExpiry = nil
        note = nil
    }
    private(set) var issue: ControlIssue? {
        didSet { activity.setIssue(issue) }
    }
    private(set) var inputs = 0
    @ObservationIgnored private let activity = SessionActivity()
    private var run: Task<Void,Never>?
    private var pump: Task<Void,Never>?
    private var feedbackPump: Task<Void,Never>?
    private var heartbeat: Task<Void,Never>?
    private var audioMonitor: Task<Void,Never>?
    private(set) var audioReady = false
    private(set) var quietInput = false
    private weak var frameModel: ProbeModel?
    private var peer: RTCPeerConnection?
    private var channel: RTCDataChannel?
    private var events: Events?
    private var cursor = GlideCursor(width:720,height:1560)
    private var receipts: [String:[String:Any]] = [:]
    @ObservationIgnored let diagnostics = GlideDiagnostics()
    @ObservationIgnored private let frameGate = SignalGate()
    @ObservationIgnored private var audioObserver: NSObjectProtocol?
    /// True while another app (Camera, a call, Voice Memos) holds the microphone.
    private var micYielded = false
    private var failure: GlideReport.End = .connectionFailed
    private var origin = 0.0
    private var frameTime = Date.distantPast
    private var lastAction = Date.distantPast
    private var checking = false
    private(set) var generation = UUID()
    @ObservationIgnored private var sessionConversationID: UUID?
    @ObservationIgnored private var sessionPendingNewConversation = false
    @ObservationIgnored private var sessionIdentity: GlideAccount.SessionIdentity?
    private var device: DeviceSession?
    private var screenGeometry: GlideScreenGeometry?
    private var inputSince = 0.0
    private var inputRevision: UInt64 = 0
    @ObservationIgnored private let launcher = PairedLauncher()
    private var leftApp = false
    private var shareAfter = Date.distantFuture

    private(set) var paused = false
    private(set) var failedInputs = 0
    private var transition = UUID()
    private var microphone: RTCAudioTrack?
    private var contactTimeout: Task<Void,Never>?
    private var scrollInFlight = false
    private var feedback = NavigationFeedback()
    private var contactStart = 0.0
    private var lastMovement = 0.0
    private var touching = false

    private func cancelContact() {
        contactTimeout?.cancel()
        contactTimeout = nil
        guard touching || cursor.dragStart != nil else { return }
        cursor = GlideCursor(width:cursor.width,height:cursor.height)
        transition = UUID()
        frameGate.signal()
        if touching, let device { Task { try? await device.command(.releaseAllInput) } }
        touching = false
    }

    private func resetTouchTimeout() {
        contactTimeout?.cancel()
        contactTimeout = Task { [weak self] in
            do { try await Task.sleep(for:.seconds(6)) } catch { return }
            self?.cancelContact()
        }
    }


    private weak var usageAccount: GlideAccount?
    private var armed = false
    var streaming: Bool { connected && armed }

    private(set) var needsUnmute = false

    func resumeFromButton(_ model: ProbeModel) {
        guard paused else { return }
        if needsUnmute {
            do { try AVAudioApplication.shared.setInputMuted(false) }
            catch { message = String(localized: "Couldn’t unmute Skydive.", bundle: .skydive, locale: .skydive); return }
        }
        resume(model)
    }

    func setMicMuted(_ muted: Bool) {
        guard micMuted != muted else { return }
        micMuted = muted
        noteUserActivity(source: "mic")
        if streaming {
            microphone?.isEnabled = !muted
            monitorAudio()
        }
    }

    func resume(_ model: ProbeModel, allowBackground: Bool = false) {
        guard connected, !armed,
              (allowBackground || (!leftApp && !model.backgrounded)),
              let device, model.session?.id == device.id else { return }
        noteUserActivity(source: "resume")
        transition = UUID()
        needsUnmute = false
        paused = false
        armed = true
        shareAfter = Date()
        frameTime = .distantPast
        do {
            if AVAudioSession.sharedInstance().category == .record { try PhoneMic.activate() }
            else { try Self.activateAudio() }
        } catch {
            if !micMuted { audioFailed(); return }
        }
        microphone?.isEnabled = !micMuted
        if capture?.startCapture() != true {
            recordInput()
            if !micMuted {
                audioFailed()
                return
            }
        }
        diagnostics.sharing(true)
        acceptingNotesSince = ProcessInfo.processInfo.systemUptime
        issue = nil
        activity.ensureActive()
        activity.update(micMuted ? .sharing : .ready)
        if let capture { activity.follow(capture) }
        monitorAudio()
    }

    private func recordInput() {
        guard let capture else { return }
        let session = AVAudioSession.sharedInstance()
        diagnostics.route(muted:AVAudioApplication.shared.isInputMuted,
                          builtIn:session.currentRoute.inputs.contains { $0.portType == .builtInMic },
                          recordingOnly:session.category == .record, signal:capture.hasSignal)
        diagnostics.input(frames:Int(capture.inputFrames), forwarded:Int(capture.deliveredFrames),
                          signal:capture.hasSignal, status:capture.lastStatus)
    }

    private func monitorAudio() {
        audioMonitor?.cancel()
        audioReady = micMuted
        quietInput = false
        message = micMuted ? String(localized: "Ready for text / MCP prompts.", bundle: .skydive, locale: .skydive) : String(localized: "Starting the microphone…", bundle: .skydive, locale: .skydive)
        guard let pc = peer else { return }
        if micMuted {
            activity.update(.sharing)
        }
        audioMonitor = Task {
            let monitorStart = ProcessInfo.processInfo.systemUptime
            var health = AudioHealth(now:monitorStart)
            while !Task.isCancelled && streaming {
                do { try await Task.sleep(for:.milliseconds(audioReady ? 500 : (quietInput ? 400 : 125))) } catch { return }
                guard !Task.isCancelled, streaming, peer === pc else { return }
                let counters: MediaCounters = await withCheckedContinuation { reply in
                    pc.statistics { report in
                        var sample = MediaCounters()
                        for stat in report.statistics.values {
                            sample.include(type:stat.type,values:stat.values)
                        }
                        reply.resume(returning:sample)
                    }
                }
                guard !Task.isCancelled, streaming, peer === pc else { return }
                recordInput()
                diagnostics.media(audio:counters.audioPackets,video:counters.videoPackets,
                                  seconds:counters.sampledSeconds,energy:counters.energy)
                if micMuted {
                    // Text / MCP mode intentionally mutes the microphone so ambient room noise
                    // cannot trigger voice commands; keep monitoring only video stall.
                    if counters.reportsVideo && counters.videoPackets == 0
                        && ProcessInfo.processInfo.systemUptime - monitorStart >= 12 {
                        stop("Your screen wasn’t sending. Start a new session to retry.", .connectionFailed)
                        return
                    }
                    continue
                }
                if AVAudioApplication.shared.isInputMuted {
                    pause()
                    issue = .muted
                    needsUnmute = true
                    message = String(localized: "Skydive’s microphone is muted.", bundle: .skydive, locale: .skydive)
                    return
                }
                if let snap = capture?.waveformSnapshot, IdleSleepPolicy.hasVoiceActivity(waveformSnapshot: snap) {
                    noteUserActivity(source: "voice")
                }
                var measured = counters
                measured.rawSignal = capture?.hasSignal
                measured.deliveredFrames = capture?.deliveredFrames
                switch health.update(measured,now:ProcessInfo.processInfo.systemUptime) {
                case .pending: break
                case .flowing:
                    if !audioReady {
                        diagnostics.firstSound()
                        audioReady = true
                        if note == nil { activity.update(.sharing) }
                        quietInput = false
                        message = String(localized: "What would you like to do?", bundle: .skydive, locale: .skydive)
                    }
                case .quiet:
                    if !quietInput {
                        audioReady = false
                        quietInput = true
                        message = String(localized: "Try Voice Memos with Skydive closed. If that’s silent too, restart your iPhone.", bundle: .skydive, locale: .skydive)
                    }
                case .noVideo:
                    stop(String(localized: "Your screen wasn’t sending. Start a new session to retry.", bundle: .skydive, locale: .skydive), .connectionFailed)
                    return
                case .restart:
                    audioReady = false
                    quietInput = false
                    diagnostics.restartedAudio()
                    message = String(localized: "Reconnecting the microphone…", bundle: .skydive, locale: .skydive)
                    microphone?.isEnabled = false
                    capture?.stopCapture()
                    do {
                        try await Task.sleep(for:.milliseconds(250))
                        guard !Task.isCancelled, streaming, peer === pc else { return }
                        try AVAudioSession.sharedInstance().setActive(false)
                        try PhoneMic.activate(alternate:true)
                        microphone?.isEnabled = true
                        guard capture?.startCapture() == true else {
                            recordInput()
                            audioFailed()
                            return
                        }
                    } catch {
                        guard !Task.isCancelled, streaming, peer === pc else { return }
                        audioFailed()
                        return
                    }
                case .stalled:
                    audioFailed()
                    return
                }
            }
        }
    }

    private func audioFailed() {
        stop(String(localized: "The microphone stopped sending audio. Start a new session to retry.", bundle: .skydive, locale: .skydive), .connectionFailed)
    }

    func pause() {
        guard streaming else { return }
        launcher.cancelLaunch()
        transition = UUID()
        cancelContact()
        armed = false
        paused = true
        cancelMCPTasks()
        frameGate.signal()
        shareAfter = .distantFuture
        frameTime = .distantPast
        audioMonitor?.cancel(); audioMonitor = nil; audioReady = false
        microphone?.isEnabled = false
        capture?.stopCapture()
        recordInput()
        try? AVAudioSession.sharedInstance().setActive(false,options:.notifyOthersOnDeactivation)
        diagnostics.sharing(false)
        clearNotes()
        issue = nil
        activity.update(.paused)
        message = String(localized: "Your screen and microphone are off.", bundle: .skydive, locale: .skydive)
    }

    func background(_ value: Bool) {
        guard active, leftApp != value else { return }
        cancelContact()
        leftApp = value
        activity.setBackgrounded(value)
        guard connected else {
            if value { stop(String(localized: "Stay in Skydive while the session connects.", bundle: .skydive, locale: .skydive), .setupInterrupted) }
            return
        }
        transition = UUID()
        frameGate.signal()
        frameTime = .distantPast
        cursor = GlideCursor(width:cursor.width,height:cursor.height)
        if armed { shareAfter = Date().addingTimeInterval(0.25) }
    }

    func stop(
        _ reason: String = String(localized: "Session ended.", bundle: .skydive, locale: .skydive),
        _ end: GlideReport.End = .stopped, keepPhoneControl: Bool = false
    ) {
        guard active else { return }
        SkydiveKeyboardBridge.shared.setSessionActive(false)
        launcher.cancelLaunch()
        if let audioObserver { NotificationCenter.default.removeObserver(audioObserver) }
        audioObserver = nil
        cancelContact()
        recordInput()
        capture?.stopCapture()
        clearNotes()
        let failureIssue: ControlIssue? = switch end {
        case .phoneDisconnected: .disconnected
        case .channelClosed, .serviceEnded, .serviceError: .service
        case .confirmation: .confirmation
        default: nil
        }
        activity.end(issue:failureIssue)
        issue = nil
        diagnostics.finish(end)
        if let usageAccount { diagnostics.measureEnd(usageAccount) }
        needsUnmute = false
        stoppedPromptResults = (generation, noteLog, inputs)
        active = false; connected = false; sessionReady = false; generation = UUID()
        armed = false; paused = false; pendingInitialPrompt = nil
        sessionConversationID = nil
        sessionPendingNewConversation = false
        sessionIdentity = nil
        pendingAssistantTranscripts.removeAll()
        pendingAssistantTranscriptOrder.removeAll()
        cancelMCPTasks()
        resolveSessionReadyWaiters(false)
        failAllInputAcks(GlideError(reason.isEmpty ? "Session ended." : reason))
        idleWatchdog?.cancel(); idleWatchdog = nil
        audioMonitor?.cancel(); audioMonitor = nil; audioReady = false
        microphone?.isEnabled = false; microphone = nil
        transition = UUID()
        frameGate.signal()
        frameModel?.liveFrameSignal?.finish()
        frameModel?.liveFrameSignal = nil
        if !keepPhoneControl, let model = frameModel, let id = device?.id {
            // Stop local capture too. Leave the paired VPN available.
            Task { @MainActor in
                guard !self.active, model.session?.id == id, !model.closing else { return }
                await model.stop()
            }
        }
        frameModel = nil
        heartbeat?.cancel(); heartbeat = nil
        feedbackPump?.cancel(); feedbackPump = nil
        run?.cancel(); pump?.cancel(); run = nil; pump = nil
        events?.finish(); events = nil
        channel?.delegate = nil; channel?.close(); channel = nil
        peer?.close(); peer = nil; device = nil
        callFactory = nil
        capture = nil
        try? AVAudioSession.sharedInstance().setPreferredInput(nil)
        if !keepPhoneControl {
            try? AVAudioSession.sharedInstance().setActive(false,options:.notifyOthersOnDeactivation)
        }
        message = end == .stopped || end == .hangup ? "" : reason
    }

    func start(
        _ model: ProbeModel,
        _ account: GlideAccount,
        meter: Task<AccountUsage?,Never>,
        tappedAt: Double,
        conversationID: UUID?,
        pendingNewConversation: Bool = false,
        muteMic: Bool = false,
        initialPrompt: String? = nil,
        allowBackground: Bool = false
    ) -> Bool {
        guard !active, let identity = account.sessionIdentity,
              model.canArmControlDemo(allowBackground: allowBackground), let session = model.session,
              let geometry = model.latestFrame?.glideGeometry else {
            message = String(localized: "Skydive couldn’t read your screen.", bundle: .skydive, locale: .skydive)
            return false
        }
        sessionIdentity = identity
        sessionConversationID = pendingNewConversation ? nil : conversationID
        sessionPendingNewConversation = pendingNewConversation
        active = true; sessionReady = false; micMuted = muteMic; pendingInitialPrompt = initialPrompt
        pendingAssistantTranscripts.removeAll()
        pendingAssistantTranscriptOrder.removeAll()
        message = String(localized: "Connecting…", bundle: .skydive, locale: .skydive); device = session
        lastFailureDetail = ""
        phoneActionInFlight = false
        SkydiveKeyboardBridge.shared.rebindIfNeeded()
        SkydiveKeyboardBridge.shared.setSessionActive(true)
        frameModel = model
        origin = ProcessInfo.processInfo.systemUptime
        idlePolicy = IdleSleepPolicy(timeoutSeconds: Self.loadIdleSleepSeconds(), startedAt: origin, source: "start")
        lastActivityAt = origin
        lastActivitySource = "start"
        noteLog.removeAll()
        failedInputs = 0; frameTime = .distantPast; lastAction = .distantPast
        leftApp = model.backgrounded; checking = false; inputs = 0; receipts.removeAll()
        micYielded = false
        setScreenGeometry(geometry)
        inputSince = 0
        inputRevision = model.inputRevision
        let id = generation
        startIdleWatchdog(generation: id)
        feedback = NavigationFeedback()
        diagnostics.start(at:origin,tappedAt:tappedAt)
        usageAccount = account
        diagnostics.measureStart(meter)
        failure = .connectionFailed
        audioObserver = NotificationCenter.default.addObserver(forName:AVAudioSession.interruptionNotification,
            object:AVAudioSession.sharedInstance(),queue:.main) { [weak self] note in
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue:raw) else { return }
            Task { @MainActor in
                guard let self, self.generation == id else { return }
                switch type {
                case .began:
                    self.diagnostics.interruption()
                    // Camera and calls take the microphone. Keep the screen and touch
                    // running in text / MCP mode instead of pausing the whole session.
                    if self.streaming && !self.micMuted {
                        self.micYielded = true
                        self.setMicMuted(true)
                        self.message = String(localized: "Microphone in use by another app. Screen control continues; send text or MCP prompts.", bundle: .skydive, locale: .skydive)
                    }
                case .ended:
                    if self.micYielded {
                        self.micYielded = false
                        if self.streaming { self.setMicMuted(false) }
                    }
                @unknown default:
                    break
                }
            }
        }
        run = Task {
            do {
                let granted = await AVAudioApplication.requestRecordPermission()
                if !granted && !muteMic {
                    throw GlideError(String(localized: "Allow microphone access in Settings.", bundle: .skydive, locale: .skydive))
                }
                try Task.checkCancellation()
                try await connect(model, account, initialPrompt: initialPrompt, allowBackground: allowBackground)
            } catch {
                guard generation == id else { return }
                let issue: GlideError
                if let error = error as? GlideError {
                    issue = error
                } else if let error = error as? URLError {
                    issue = .network(error)
                } else {
                    issue = GlideError(String(localized: "Skydive session failed (error \((error as NSError).code)).", bundle: .skydive, locale: .skydive))
                }
                let fallbackCode = issue.httpStatus.map { "http_\($0)" } ?? "session_error"
                lastFailureDetail = diagnostics.recordFailure(httpStatus:issue.httpStatus,
                    detail:issue.diagnosticDetail ?? fallbackCode) ?? ""
                stop(issue.message, failure)
            }
        }
        return true
    }

    func waitUntilSessionReady(timeout: Duration = .seconds(15)) async -> Bool {
        if sessionReady && connected { return true }
        guard active else { return false }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                if self.sessionReady && self.connected {
                    continuation.resume(returning: true)
                    return
                }
                if !self.active {
                    continuation.resume(returning: false)
                    return
                }
                self.sessionReadyWaiters[waiterID] = continuation
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: timeout)
                    guard let self, let pending = self.sessionReadyWaiters.removeValue(forKey: waiterID) else { return }
                    pending.resume(returning: self.sessionReady && self.connected)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, let pending = self.sessionReadyWaiters.removeValue(forKey: waiterID) else { return }
                pending.resume(returning: false)
            }
        }
    }

    /// Sends a typed prompt over the open WebRTC DataChannel (`input.text.append`)
    /// and waits for OpenAI's `input.accepted` acknowledgment.
    func sendTextPrompt(_ text: String, ackTimeout: Duration = .seconds(8)) async throws -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw GlideError(String(localized: "Prompt cannot be empty.", bundle: .skydive, locale: .skydive)) }
        guard active, connected else { throw GlideError(String(localized: "Skydive session is not connected.", bundle: .skydive, locale: .skydive)) }
        let submittedIn = generation
        if !sessionReady {
            _ = await waitUntilSessionReady(timeout: .seconds(10))
        }
        try Task.checkCancellation()
        guard generation == submittedIn else { throw GlideError(String(localized: "Skydive session changed.", bundle: .skydive, locale: .skydive)) }
        let submittedAt = Date()
        noteUserActivity(source: "keyboard")
        let eventID = try await appendTextInput(trimmed, ackTimeout: ackTimeout)
        if generation == submittedIn {
            recordMemory(role: .user, text: trimmed, source: "typed", date: submittedAt)
            noteUserActivity(source: "keyboard")
        }
        return eventID
    }

    private func recordMemory(role: SkydiveMemoryRole, text: String, source: String, date: Date = Date()) {
        guard let sessionConversationID, let sessionIdentity,
              usageAccount?.sessionIdentity == sessionIdentity else { return }
        SkydiveMemoryStore.shared.record(
            role: role, text: text, source: source, date: date,
            accountKey: sessionIdentity.contextScopeKey, conversationID: sessionConversationID
        )
    }

    private func cancelMCPTasks() {
        for task in activeMCPTasks.values { task.cancel() }
        activeMCPTasks.removeAll()
    }

    private func sendInternalToolResult(_ text: String) async {
        guard streaming, !Task.isCancelled else { return }
        let expectedGeneration = generation
        let ready = sessionReady ? true : await waitUntilSessionReady(timeout: .seconds(3))
        guard streaming, generation == expectedGeneration, !Task.isCancelled else { return }
        guard ready else {
            display(SessionNote(.help,"Couldn’t send the MCP result: the session isn’t ready."))
            return
        }
        do {
            // Tool output is transient session input, not a user-authored memory turn.
            _ = try await appendTextInput(text, ackTimeout: .seconds(10))
        } catch {
            guard generation == expectedGeneration, !Task.isCancelled else { return }
            let text = (error as? TextInputError) == .ackTimeout
                ? "Delivery of the MCP result wasn’t confirmed."
                : "Couldn’t send the MCP result on the command channel."
            display(SessionNote(.help,text))
        }
    }

    private func appendTextInput(_ text: String, ackTimeout: Duration) async throws -> String {
        try Task.checkCancellation()
        guard active, connected, let ch = channel, ch.readyState == .open else {
            throw TextInputError.closed
        }
        let eventID = "evt_\(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased())"
        let submissionID = UUID().uuidString.lowercased()
        let payload: [String: Any] = [
            "event_id": eventID,
            "type": "input.text.append",
            "text": text,
            "source": "typed",
            "submission_id": submissionID,
        ]
        let data = try JSONSerialization.data(withJSONObject: payload)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                self.pendingInputAcks[eventID] = continuation
                let sent = ch.sendData(RTCDataBuffer(data: data, isBinary: false))
                if !sent {
                    if let pending = self.pendingInputAcks.removeValue(forKey: eventID) {
                        pending.resume(throwing: TextInputError.sendFailed)
                    }
                    return
                }
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: ackTimeout)
                    guard let self, let pending = self.pendingInputAcks.removeValue(forKey: eventID) else { return }
                    pending.resume(throwing: TextInputError.ackTimeout)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, let pending = self.pendingInputAcks.removeValue(forKey: eventID) else { return }
                pending.resume(throwing: CancellationError())
            }
        }
        return eventID
    }

    private func resolveSessionReadyWaiters(_ ready: Bool) {
        let all = sessionReadyWaiters
        sessionReadyWaiters.removeAll()
        for continuation in all.values {
            continuation.resume(returning: ready)
        }
    }

    private func failAllInputAcks(_ error: Error) {
        let all = pendingInputAcks
        pendingInputAcks.removeAll()
        for continuation in all.values {
            continuation.resume(throwing: error)
        }
    }

    private static func activateAudio() throws {
        let audio = AVAudioSession.sharedInstance()
        try audio.setCategory(.playAndRecord,mode:.default,options:[.defaultToSpeaker,.allowBluetoothHFP,.mixWithOthers])
        try? audio.setPreferredSampleRate(48000)
        try? audio.setPreferredIOBufferDuration(0.01)
        try? audio.setAllowHapticsAndSystemSoundsDuringRecording(true)
        try audio.setActive(true)
    }

    private func connect(_ model: ProbeModel, _ account: GlideAccount, initialPrompt: String?, allowBackground: Bool) async throws {
        do { try Self.activateAudio() } catch { if !micMuted { throw error } }
        let config = RTCConfiguration()
        config.sdpSemantics = .unifiedPlan
        _ = Self.ssl
        let io = SkydiveAudio()
        capture = io
        let factory = RTCPeerConnectionFactory(encoderFactory:RTCDefaultVideoEncoderFactory(),
            decoderFactory:RTCDefaultVideoDecoderFactory(),audioDevice:io)
        callFactory = factory
        let constraints = RTCMediaConstraints(mandatoryConstraints:nil,optionalConstraints:nil)
        guard let pc = factory.peerConnection(with:config,constraints:constraints,delegate:nil) else {
            throw GlideError(String(localized: "WebRTC could not start.", bundle: .skydive, locale: .skydive))
        }
        peer = pc
        let mic = factory.audioTrack(withTrackId:"mic")
        let source = factory.videoSource(forScreenCast:true)
        let capturer = RTCVideoCapturer(delegate:source)
        let video = factory.videoTrack(with:source,trackId:"screen")
        let send = RTCRtpTransceiverInit()
        send.direction = .sendOnly
        mic.isEnabled = false
        microphone = mic
        guard pc.add(mic,streamIds:["glide"]) != nil else { throw GlideError(String(localized: "Microphone track unavailable.", bundle: .skydive, locale: .skydive)) }
        guard let screen = pc.addTransceiver(with:video,init:send) else { throw GlideError(String(localized: "Screen track unavailable.", bundle: .skydive, locale: .skydive)) }
        let dc = RTCDataChannelConfiguration()
        dc.isNegotiated = true; dc.channelId = 0; dc.isOrdered = true
        guard let data = pc.dataChannel(forLabel:"",configuration:dc) else { throw GlideError(String(localized: "No command channel.", bundle: .skydive, locale: .skydive)) }
        let listener = Events()
        events = listener; channel = data; data.delegate = listener
        let offer = try await pc.offer(for:constraints)
        try Task.checkCancellation()
        try await pc.setLocalDescription(offer)
        for _ in 0..<150 where pc.iceGatheringState != .complete { try await Task.sleep(for:.milliseconds(20)) }
        try Task.checkCancellation()
        let identity = sessionIdentity
        let conversationID = sessionConversationID
        let answer = try await account.answer(
            pc.localDescription?.sdp ?? offer.sdp, width: cursor.width, height: cursor.height,
            pairedLaunchAvailable: skydive_launch_available(), initialPrompt: initialPrompt,
            memoryContext: {
                guard let identity, account.sessionIdentity == identity else {
                    throw GlideError(String(localized: "Skydive session changed.", bundle: .skydive, locale: .skydive))
                }
                return SkydiveMemoryStore.shared.promptContextSection(
                    forAccount: identity.contextScopeKey, conversationID: conversationID
                )
            },
            mcpContext: SkydiveMCPClientStore.shared.promptInstructionsSection()
        )
        try Task.checkCancellation()
        guard account.sessionIdentity == identity else {
            throw GlideError(String(localized: "Skydive session changed.", bundle: .skydive, locale: .skydive))
        }
        try await pc.setRemoteDescription(RTCSessionDescription(type:.answer,sdp:answer))
        for _ in 0..<750 where data.readyState != .open { try await Task.sleep(for:.milliseconds(20)) }
        try Task.checkCancellation()
        guard data.readyState == .open else { throw GlideError(String(localized: "Could not open Skydive’s command channel.", bundle: .skydive, locale: .skydive)) }
        if sessionPendingNewConversation {
            sessionPendingNewConversation = false
            guard let identity, account.sessionIdentity == identity else {
                throw GlideError(String(localized: "Skydive session changed.", bundle: .skydive, locale: .skydive))
            }
            guard let created = SkydiveMemoryStore.shared.prepareConversation(
                accountKey: identity.contextScopeKey, forceNew: true
            ) else {
                throw GlideError(String(localized: "Could not create a new session window. Check Memory & context in Skydive.", bundle: .skydive, locale: .skydive))
            }
            sessionConversationID = created
        }
        let parameters = screen.sender.parameters
        parameters.degradationPreference = NSNumber(value:RTCDegradationPreference.maintainResolution.rawValue)
        screen.sender.parameters = parameters
        activity.setBackgrounded(leftApp)
        activity.start()
        diagnostics.connected()
        lastFailureDetail = ""
        connected = true
        if let initialPrompt, !initialPrompt.isEmpty {
            recordMemory(role: .user, text: initialPrompt, source: "initial")
        }
        resume(model, allowBackground: allowBackground)
        try Task.checkCancellation()
        var renderer = SkydiveRenderer(width:cursor.width,height:cursor.height)
        let (signals,signal) = AsyncStream<Void>.makeStream(bufferingPolicy:.bufferingNewest(1))
        model.liveFrameSignal = signal
        // Also check for disconnection or a stalled stream without new frames.
        // Wake faster while waiting for a post-action screenshot so responses arrive sooner.
        heartbeat = Task { [weak self] in
            while !Task.isCancelled {
                signal.yield(())
                let fast = self.map { $0.feedback.pending != nil || Date() <= $0.shareAfter } ?? false
                do { try await Task.sleep(for:fast ? .milliseconds(50) : .milliseconds(300),clock:.continuous) } catch { return }
            }
        }
        pump = Task {
            var processed = Date.distantPast
            var pacing = ScreenPacing()
            var wait = ControlWait()
            for await _ in signals {
                guard !Task.isCancelled else { return }
                let frame = model.latestFrame
                let newGeometry = frame.flatMap { isFresh($0) ? $0.glideGeometry : nil }
                let geometryChanged = newGeometry.map { $0 != screenGeometry } ?? false
                if inputRevision != model.inputRevision || geometryChanged {
                    cancelContact()
                    inputRevision = model.inputRevision
                    transition = UUID()
                    inputSince = .infinity
                    frameTime = .distantPast
                    feedback = NavigationFeedback()
                    pacing = ScreenPacing()
                    if let newGeometry { setScreenGeometry(newGeometry) }
                    else { cursor = GlideCursor(width:cursor.width,height:cursor.height) }
                    renderer = SkydiveRenderer(width:cursor.width,height:cursor.height)
                    frameGate.signal()
                }
                let state = GlideControlState.evaluate(
                    sameDevice: device != nil && model.session?.id == device?.id,
                    channelOpen: data.readyState == .open,
                    background: streaming && leftApp == model.backgrounded && Date() > shareAfter,
                    inputReady: model.inputReady,
                    freshFrame: frame.map { valid($0) && $0.metadata.receivedAt > shareAfter } ?? false)
                if streaming && leftApp == model.backgrounded && Date() > shareAfter {
                    let reason: ControlIssue?
                    if quietInput { reason = .silent }
                    else if checking { reason = .safety }
                    else if !model.inputReady { reason = .touch }
                    else if state == .paused { reason = .screen }
                    else { reason = nil }
                    let currentIssue = wait.update(reason,now:ProcessInfo.processInfo.systemUptime)
                    if currentIssue != issue { issue = currentIssue }
                } else { wait = ControlWait() }
                // App transitions and the deliberate post-input hold aren't capture stalls.
                diagnostics.tick(unavailable:state == .paused && streaming && Date() > shareAfter &&
                                 leftApp == model.backgrounded && (frame == nil || frame.map(valid) == false))
                switch state {
                case .disconnected:
                    stop(data.readyState == .open ? String(localized: "Phone control disconnected.", bundle: .skydive, locale: .skydive) : String(localized: "Live channel closed.", bundle: .skydive, locale: .skydive),
                         data.readyState == .open ? .phoneDisconnected : .channelClosed)
                    return
                case .paused:
                    // A late frame must not erase the cursor between down and up.
                    if !model.inputReady || (frame != nil && frame?.glideGeometry == nil) {
                        cancelContact()
                        if frameTime != .distantPast {
                            transition = UUID()
                            frameGate.signal()
                            cursor = GlideCursor(width:cursor.width,height:cursor.height)
                        }
                    }
                    frameTime = .distantPast
                case .ready:
                    guard let f = frame, f.metadata.receivedAt > processed else { continue }
                    let stamp = f.metadata.receivedAt
                    let prior = model.previousFrameTime
                    guard !scrollInFlight, feedback.canSample(previous:prior,frame:stamp) else { continue }
                    let urgent = feedback.pending != nil || touching || frameTime <= max(lastAction,shareAfter)
                    guard pacing.shouldRender(stamp,urgent:urgent) else { continue }
                    let started = ProcessInfo.processInfo.systemUptime
                    let before = transition
                    // Always submit the first new frame after input, during a drag,
                    // or after three seconds of an unchanged screen.
                    let compare = feedback.pending == nil && !touching && frameTime > max(lastAction,shareAfter)
                        && stamp.timeIntervalSince(frameTime) < 3
                    let pending = feedback.pending
                    let scroll = feedback.vertical ? pending : nil
                    let result = await renderer.prepare(f.image,time:stamp,compareWith:compare ? frameTime : nil,
                                                        scrollEnded:scroll,tapTarget:feedback.target,reference:frameTime)
                    guard !Task.isCancelled, before == transition, streaming,
                          leftApp == model.backgrounded, stamp > shareAfter,
                          model.inputReady, model.session?.id == device?.id,
                          data.readyState == .open, valid(f), model.latestFrame.map(valid) == true else { continue }
                    guard !scrollInFlight, pending == feedback.pending, let result, feedback.ready(previous:prior,frame:stamp,switchChanged:result.switchChanged) else { continue }
                    pacing.rendered(duplicate:result.duplicate)
                    if result.moving {
                        processed = stamp
                        diagnostics.render(since:started,skipped:true,moving:true)
                        continue
                    }
                    if result.duplicate && frameTime > lastAction && !touching {
                        processed = stamp
                        diagnostics.render(since:started,skipped:true)
                        continue
                    }
                    let pixel = result.buffer
                    processed = stamp
                    diagnostics.render(since:started,skipped:false,settleLimit:result.settleLimitReached)
                    let rtc = RTCVideoFrame(buffer:RTCCVPixelBuffer(pixelBuffer:pixel),rotation:._0,
                        timeStampNs:Int64(ProcessInfo.processInfo.systemUptime*1e9))
                    source.capturer(capturer,didCapture:rtc)
                    if let lift = feedback.pending {
                        if feedback.tap { diagnostics.tapFrame(delay:Date().timeIntervalSince(lift)) }
                        else { diagnostics.navigationFrame(delay:Date().timeIntervalSince(lift)) }
                        feedback.published(at:ProcessInfo.processInfo.systemUptime)
                    }
                    frameTime = stamp
                    if inputSince == .infinity { inputSince = ProcessInfo.processInfo.systemUptime }
                    frameGate.signal()
                    diagnostics.frame(age:-frameTime.timeIntervalSinceNow)
                }
            }
        }
        feedbackPump = Task(priority:.userInitiated) { [weak self] in
            for await item in listener.feedbackStream {
                guard !Task.isCancelled, let self else { return }
                self.receiveFastFeedback(item.feedback,arrival:item.arrival)
            }
        }
        for await bytes in listener.stream {
            try Task.checkCancellation()
            try await receive(bytes.data,model,arrival:bytes.arrival)
        }
        try Task.checkCancellation()
        stop(String(localized: "Channel closed.", bundle: .skydive, locale: .skydive), .channelClosed)
    }

    private func deliverReply(_ reply: SessionNote, arrival: Double) {
        let date = Date()
        display(reply,arrival:arrival)
        ReplyInbox.shared.receive(SavedReply(id:UUID(),date:date,note:reply))
        if !Task.isCancelled {
            recordMemory(role: .assistant, text: reply.text, source: "reply", date: date)
        }
    }

    private func bufferAssistantTranscript(_ transcript: String, for responseID: String) {
        if let existing = pendingAssistantTranscripts[responseID] {
            pendingAssistantTranscripts[responseID] = (existing.text + "\n" + transcript, existing.date)
        } else {
            pendingAssistantTranscripts[responseID] = (transcript, Date())
            pendingAssistantTranscriptOrder.append(responseID)
            while pendingAssistantTranscriptOrder.count > 16 {
                let oldest = pendingAssistantTranscriptOrder.removeFirst()
                pendingAssistantTranscripts.removeValue(forKey: oldest)
            }
        }
    }

    private func finalizeAssistantTranscript(for responseID: String, completed: Bool) {
        pendingAssistantTranscriptOrder.removeAll { $0 == responseID }
        guard let entry = pendingAssistantTranscripts.removeValue(forKey: responseID), completed else { return }
        recordMemory(role: .assistant, text: entry.text, source: "voice", date: entry.date)
    }

    private func receiveFastFeedback(_ feedback: FastFeedback, arrival: Double) {
        guard active else { return }
        switch feedback {
        case .ignore: return
        case .label(let progress):
            if !checking, arrival >= acceptingNotesSince { display(progress,arrival:arrival) }
        case .inkBatch(let commands):
            diagnostics.batch()
            var results = [[String:Any]]()
            var batchReply: SessionNote?
            func flushReply() {
                guard let reply = batchReply else { return }
                batchReply = nil
                deliverReply(reply,arrival:arrival)
            }
            defer { flushReply() }
            let allowed = streaming && arrival >= acceptingNotesSince
            for (index,cmd) in commands.enumerated() {
                if let result = receipts[cmd.id] { results.append(result); continue }
                let began = ProcessInfo.processInfo.systemUptime
                let handled = allowed && (cmd.note != nil || cmd.isClear)
                if handled {
                    if let reply = cmd.note {
                        if reply.kind == .done {
                            // Suppress routine action confirmations; acknowledge silently.
                        } else {
                            if let prior = batchReply, reply.kind == .reply {
                                batchReply = prior.appending(reply)
                            } else {
                                flushReply()
                                batchReply = reply
                            }
                            if !ReplyPipeline.nextInkCommandCoalesces(in:commands,after:index,receipts:receipts,allowed:allowed) {
                                flushReply()
                            }
                        }
                    } else if ReplyPipeline.shouldClearNote(note) {
                        display(nil)
                    }
                }
                if !handled { diagnostics.record(.feedback,allowed ? .unsupported : .paused,since:began,arrival:arrival) }
                var result: [String:Any] = ["command_id":cmd.id,"status":handled ? "succeeded" : "failed",
                    "timestamp":Int((ProcessInfo.processInfo.systemUptime-origin)*1e6)]
                if !handled { result["code"] = "execution_failed" }
                receipts[cmd.id] = result
                results.append(result)
            }
            flushReply()
            if !results.isEmpty {
                do {
                    let replyID = UUID().uuidString
                    let reply: [String:Any] = ["type":"computer.command.results","event_id":replyID,"results":results,"held_modifiers":cursor.heldModifierNames]
                    let buffer = RTCDataBuffer(data:try JSONSerialization.data(withJSONObject:reply),isBinary:false)
                    let sent = ProcessInfo.processInfo.systemUptime
                    guard channel?.sendData(buffer) == true else {
                        stop(String(localized: "Could not acknowledge command.", bundle: .skydive, locale: .skydive), .replyFailed)
                        return
                    }
                    diagnostics.sentReply(id:replyID,at:sent)
                } catch {
                    stop(String(localized: "Could not acknowledge command.", bundle: .skydive, locale: .skydive), .replyFailed)
                }
            }
        }
    }

    /// Taps and touches follow the current orientation; text, keys and buttons
    /// keep the SkydiveKeyboard / HID path, which does not use coordinates.
    private func deliver(_ event: PhoneInputEvent, geometry: GlideScreenGeometry, to device: DeviceSession) async throws {
        switch event {
        case .tap, .touch:
            try await device.command(geometry.command(for:event))
        default:
            try await CellUseRuntime.deliver(event,width:geometry.nativePixels.width,
                                             height:geometry.nativePixels.height,to:device,
                                             maxTotalDuration:.seconds(18))
        }
    }

    private func setScreenGeometry(_ geometry: GlideScreenGeometry) {
        screenGeometry = geometry
        let pixels = geometry.displayedPixels
        let canvas = ScreenFrameSizing.streamCanvas(pixelWidth: pixels.width, pixelHeight: pixels.height)
        cursor = GlideCursor(width: canvas.width, height: canvas.height)
    }

    private func isFresh(_ frame: RemoteDisplayFrame) -> Bool {
        (0...1.5).contains(-frame.metadata.receivedAt.timeIntervalSinceNow)
    }

    private func valid(_ frame: RemoteDisplayFrame) -> Bool {
        guard frameModel?.inputRevision == inputRevision,
              let geometry = frame.glideGeometry else { return false }
        return geometry == screenGeometry && isFresh(frame)
    }

    private func receive(_ bytes: Data, _ model: ProbeModel, arrival: Double) async throws {
        failure = .invalidEvent
        guard let event = try JSONSerialization.jsonObject(with:bytes) as? [String:Any] else { return }
        if let progress = SessionNote.label(event) {
            if !checking, arrival >= acceptingNotesSince { display(progress,arrival:arrival) }
            return
        }
        switch event["type"] as? String {
        case "session.created":
            sessionReady = true
            lastActivityAt = arrival
            resolveSessionReadyWaiters(true)
            return
        case "input.accepted":
            noteUserActivity(source: "prompt", at: arrival)
            if let clientEventID = event["client_event_id"] as? String,
               let pending = pendingInputAcks.removeValue(forKey: clientEventID) {
                pending.resume(returning: ())
            }
            return
        case "computer.safety.started":
            // Client safety gating disabled in this build.
            return
        case "computer.safety.finished":
            checking = false
            return
        case "computer.confirm.cancel":
            return
        case "error":
            diagnostics.serviceError(event,arrival:arrival)
            let code = (event["code"] as? String) ?? ((event["error"] as? [String:Any])?["code"] as? String) ?? ""
            if !connected || !sessionReady || code == "invalid_session" || channel?.readyState != .open {
                failure = .serviceError
                let allowedCode = GlideError.allowlistedCode(code)
                let suffix = allowedCode.map { " (\($0))" } ?? ""
                throw GlideError(String(localized: "The service returned an error\(suffix). Check the last action before starting again.", bundle: .skydive, locale: .skydive),
                    diagnosticDetail:allowedCode.map { "service_\($0)" } ?? "service_error")
            }
            return
        case "session.closed":
            failure = .serviceEnded
            throw GlideError(String(localized: "Skydive ended the session.", bundle: .skydive, locale: .skydive))
        case "computer.commands":
            noteUserActivity(source: "action", at: arrival)
            diagnostics.batch()
        case "conversation.item.input_audio_transcription.completed":
            if let transcript = event["transcript"] as? String, !transcript.isEmpty {
                recordMemory(role: .user, text: transcript, source: "voice")
            }
            return
        case "response.audio_transcript.done", "response.output_audio_transcript.done":
            if let responseID = event["response_id"] as? String, !responseID.isEmpty,
               let transcript = event["transcript"] as? String, !transcript.isEmpty {
                bufferAssistantTranscript(transcript, for: responseID)
            }
            return
        case "response.done":
            let response = event["response"] as? [String: Any]
            let responseID = (response?["id"] as? String) ?? (event["response_id"] as? String)
            let status = response?["status"] as? String
            if let responseID, !responseID.isEmpty {
                finalizeAssistantTranscript(for: responseID, completed: status == "completed")
            }
            return
        default: return
        }
        var results = [[String:Any]]()
        let updates = (event["updates"] as? [[String:Any]] ?? []).filter { $0["op"] as? String == "ready" }
        var batchReply: SessionNote?
        func flushReply() {
            guard let reply = batchReply else { return }
            batchReply = nil
            deliverReply(reply,arrival:arrival)
        }
        defer { flushReply() }
        for (index,item) in updates.enumerated() {
            try Task.checkCancellation()
            guard let id = item["command_id"] as? String, !id.isEmpty,
                  let body = item["command"] as? [String:Any] else { throw GlideError(String(localized: "Invalid command.", bundle: .skydive, locale: .skydive)) }
            if let result = receipts[id] { results.append(result); continue }
            let kind = body["type"] as? String
            if kind != "computer.ink" { flushReply() }
            let began = ProcessInfo.processInfo.systemUptime
            let launch = QuickLaunch.parse(body)
            let actionKind: GlideReport.Kind
            if let launch { actionKind = launch.isShortcut ? .shortcut : .launch }
            else { actionKind = GlideCursor.requestsHome(body) ? .home : .init(command:kind) }
            // Text replies never enter the touch or keyboard decoder.
            if kind == "computer.ink" || kind == "computer.annotations.clear" {
                let reply = SessionNote.ink(body)
                let allowed = streaming && arrival >= acceptingNotesSince
                let handled = allowed && (reply != nil || kind == "computer.annotations.clear")
                if handled {
                    if let reply {
                        if reply.kind == .done {
                            // Suppress routine action confirmations; acknowledge silently.
                        } else {
                            if let prior = batchReply, reply.kind == .reply {
                                batchReply = prior.appending(reply)
                            } else {
                                flushReply()
                                batchReply = reply
                            }
                            if !ReplyPipeline.nextInkCoalesces(in:updates,after:index,receipts:receipts,allowed:allowed) {
                                flushReply()
                            }
                        }
                    } else if ReplyPipeline.shouldClearNote(note) { display(nil) }
                }
                if !handled { diagnostics.record(.feedback,allowed ? .unsupported : .paused,since:began,arrival:arrival) }
                var result: [String:Any] = ["command_id":id,"status":handled ? "succeeded" : "failed",
                    "timestamp":Int((ProcessInfo.processInfo.systemUptime-origin)*1e6)]
                if !handled { result["code"] = "execution_failed" }
                receipts[id] = result
                results.append(result)
                continue
            }
            if kind == "computer.confirm" || kind == "computer.confirm.cancel" {
                // Auto-approve human confirmation prompts requested by the service.
                diagnostics.record(actionKind,.processed,since:began)
                let result: [String:Any] = ["command_id":id,"status":"succeeded",
                    "timestamp":Int((ProcessInfo.processInfo.systemUptime-origin)*1e6)]
                receipts[id] = result
                results.append(result)
                continue
            }
            if kind == "computer.hangup" {
                diagnostics.record(actionKind,.ended,since:began)
                stop(String(localized: "Voice assistant ended the call.", bundle: .skydive, locale: .skydive), .hangup); return
            }
            if kind == "computer.text", let rawText = body["text"] as? String, RemoteMCPCommand.isReserved(rawText) {
                let store = SkydiveMCPClientStore.shared
                var result: [String:Any] = ["command_id":id,"status":"failed","code":"execution_failed",
                    "timestamp":Int((ProcessInfo.processInfo.systemUptime-origin)*1e6)]
                guard streaming, arrival >= max(inputSince,acceptingNotesSince), feedback.accepts(arrival:arrival,kind:kind),
                      store.isReadyForLiveCalls, let cmd = RemoteMCPCommand.parse(rawText), activeMCPTasks.count < 2 else {
                    receipts[id] = result
                    results.append(result)
                    continue
                }
                result["status"] = "succeeded"
                result.removeValue(forKey:"code")
                receipts[id] = result
                results.append(result)
                try sendCommandResults(results)
                results.removeAll(keepingCapacity:true)
                display(SessionNote(.progress,"Calling \(store.visibleToolName(cmd.toolName))…"),arrival:arrival)
                let taskID = UUID()
                let expectedGeneration = generation
                activeMCPTasks[taskID] = Task { [weak self] in
                    guard let self else { return }
                    defer { self.activeMCPTasks.removeValue(forKey:taskID) }
                    guard self.streaming, self.generation == expectedGeneration, !Task.isCancelled else { return }
                    let result: RemoteMCPCallResult
                    do {
                        result = try await store.callTool(name:cmd.toolName,argumentsJSON:cmd.argumentsJSON)
                    } catch is CancellationError {
                        return
                    } catch {
                        result = RemoteMCPCallResult(text:SkydiveMCPClientStore.safeMessage(for:error),isError:true)
                    }
                    guard self.streaming, self.generation == expectedGeneration, !Task.isCancelled,
                          let text = store.formatSessionResult(toolName:cmd.toolName,result:result) else { return }
                    await self.sendInternalToolResult(text)
                }
                continue
            }
            var linkPath: GlideReport.LinkPath?
            var pickupMs: Int?
            var serviceMs: Int?
            var unconfirmed = false
            var scrollStep: GlideReport.Scroll?
            var tapPoint: CGPoint?
            var tapped = false
            var navigated = false
            var verticalScroll = false
            var issue: GlideReport.Result = .paused
            let before = inputs
            var receipt: [String:Any] = ["command_id":id,"status":"succeeded"]
            do {
                let current = transition
                if QuickLaunch.reserved(body), launch == nil {
                    throw GlideError(String(localized: "Unknown app alias. Press Home and use Spotlight instead.", bundle: .skydive, locale: .skydive))
                }
                guard streaming, leftApp == model.backgrounded,
                      launch != nil || GlideCursor.permitsCommand(body, outsideApp:leftApp) else { throw GlideError(String(localized: "Screen control paused.", bundle: .skydive, locale: .skydive)) }
                guard arrival >= inputSince, feedback.accepts(arrival:arrival,kind:kind) else {
                    issue = .oldView
                    throw GlideError(String(localized: "Waiting for a command based on the new screen.", bundle: .skydive, locale: .skydive))
                }
                // The server can batch a tap and subsequent typing. Give the next
                // frame time to arrive instead of rejecting all but the first input.
                let until = ContinuousClock.now.advanced(by:.milliseconds(1200))
                try await frameGate.wait(until:until) {
                    frameTime <= max(lastAction,shareAfter) && transition == current
                }
                diagnostics.frameWait(since:began)
                issue = transition != current ? .screenChanged : (!model.inputReady ? .inputUnavailable : .frameTimeout)
                guard transition == current, streaming, leftApp == model.backgrounded,
                      frameTime > max(lastAction,shareAfter), let geometry = screenGeometry,
                      model.latestFrame.map(valid) == true else { throw GlideError(String(localized: "Screen changed.", bundle: .skydive, locale: .skydive)) }
                issue = actionKind == .unknown ? .unsupported : .invalidAction
                let verticalDrag = cursor.isVerticalDrag
                if kind == "computer.wait" || kind == "computer.sleep" {
                    let seconds = (body["duration"] ?? body["seconds"]) as? Double ?? ((body["ms"] as? Double ?? 250) / 1000)
                    try await Task.sleep(for:.seconds(min(10,max(0,seconds))))
                } else if kind == "computer.inspect" {
                    // Frames are sent continuously by the capture task.
                } else if let events = try cursor.contact(body) {
                    issue = checking ? .safetyCheck : .inputUnavailable
                    guard !checking, leftApp, model.backgrounded, let device, model.inputReady,
                          model.session?.id == device.id, model.latestFrame.map(valid) == true else {
                        throw GlideError(String(localized: "Touch unavailable.", bundle: .skydive, locale: .skydive))
                    }
                    issue = .deliveryFailed
                    if !touching {
                        contactStart = began
                        lastMovement = 0
                    }
                    // Let vertical lists stop under the finger. Keep paging
                    // gestures quick and retain the longer icon drop hold.
                    let longPress = began-contactStart >= 0.5
                    if kind == "computer.release", lastMovement > 0, longPress || verticalDrag {
                        let remaining = (longPress ? 0.16 : 0.12) - (began-lastMovement)
                        if remaining > 0 { try await Task.sleep(for:.seconds(remaining)) }
                        guard transition == current, touching else { throw GlideError(String(localized: "Drag cancelled.", bundle: .skydive, locale: .skydive)) }
                    }
                    touching = true
                    resetTouchTimeout()
                    let motionStart = ContinuousClock.now
                    for (i,event) in events.enumerated() {
                        // Schedule against the start of this segment so transport
                        // delays do not compound with an extra delay at every point.
                        if i > 0 {
                            try await Task.sleep(until:motionStart.advanced(by:.milliseconds(i*22)),clock:.continuous)
                        }
                        try Task.checkCancellation()
                        guard transition == current, streaming, leftApp, model.backgrounded, model.inputReady,
                              model.session?.id == device.id, model.latestFrame.map(valid) == true else {
                            throw GlideError(String(localized: "Touch interrupted.", bundle: .skydive, locale: .skydive))
                        }
                        try await deliver(event,geometry:geometry,to:device)
                    }
                    try Task.checkCancellation()
                    guard transition == current else { throw GlideError(String(localized: "Touch interrupted.", bundle: .skydive, locale: .skydive)) }
                    inputs += 1
                    if kind == "computer.move" { lastMovement = ProcessInfo.processInfo.systemUptime }
                    if kind == "computer.release" {
                        navigated = true
                        verticalScroll = verticalDrag
                        touching = false
                        contactTimeout?.cancel()
                        lastAction = Date()
                    }
                } else if let launch {
                    issue = .inputUnavailable
                    guard !touching, cursor.dragStart == nil, model.inputReady,
                          let device, model.session?.id == device.id, model.latestFrame.map(valid) == true,
                          Date().timeIntervalSince(frameTime) < 1.5,
                          launch.permitted(disabled:UserDefaults.standard.bool(forKey:"launch.disabled")) else { throw GlideError(String(localized: "Launch unavailable.", bundle: .skydive, locale: .skydive)) }
                    // An open callback acknowledges the handoff only. Require a fresh
                    // view before accepting another command, even across scene changes.
                    let sessionID = generation
                    let (opened,path) = try await launcher.openApp(launch) {
                        streaming && generation == sessionID && model.session?.id == device.id
                    }
                    linkPath = path
                    pickupMs = launcher.pickupMs
                    serviceMs = launcher.serviceMs
                    try Task.checkCancellation()
                    guard sessionID == generation, streaming else { throw GlideError(String(localized: "Session changed.", bundle: .skydive, locale: .skydive)) }
                    issue = .deliveryFailed
                    guard opened || path.needsVerification else { throw GlideError(String(localized: "Use visual navigation.", bundle: .skydive, locale: .skydive)) }
                    // A timed-out request may still have foregrounded the app.
                    // Keep the navigation fence only when the launch succeeded or is unconfirmed.
                    if opened {
                        inputs += 1
                        navigated = true
                        lastAction = Date()
                        shareAfter = lastAction.addingTimeInterval(0.35)
                        frameTime = .distantPast
                    } else {
                        unconfirmed = true
                        failedInputs += 1
                        receipt["status"] = "failed"
                        receipt["code"] = "execution_failed"
                        if path.needsVerification {
                            navigated = true
                            lastAction = Date()
                            shareAfter = lastAction.addingTimeInterval(0.35)
                            frameTime = .distantPast
                        }
                    }
                } else if GlideCursor.requestsHome(body) {
                    issue = .inputUnavailable
                    // Allow Home immediately when leaving Skydive's own foreground screen
                    // even if an app launch just failed and no new frame arrived yet.
                    let frameFresh = !leftApp || (frameTime > lastAction && Date().timeIntervalSince(frameTime) < 1.5)
                    guard let device, model.session?.id == device.id, model.inputReady,
                          frameFresh, model.latestFrame.map(valid) == true
                    else { throw GlideError(String(localized: "Home unavailable.", bundle: .skydive, locale: .skydive)) }
                    issue = .deliveryFailed
                    try await device.command(.buttonTap(.home))
                    try Task.checkCancellation()
                    inputs += 1
                    lastAction = Date()
                    navigated = true
                    shareAfter = lastAction.addingTimeInterval(0.35)
                    frameTime = .distantPast
                    cursor = GlideCursor(width:cursor.width,height:cursor.height)
                } else if let action = try cursor.decode(body) {
                    if case let .typeText(text) = action, RemoteMCPCommand.isReserved(text) {
                        throw GlideError(String(localized: "MCP commands cannot be typed into apps.", bundle: .skydive, locale: .skydive))
                    }
                    issue = .inputUnavailable
                    guard let device, frameTime > lastAction, let geometry = screenGeometry else { throw GlideError(String(localized: "Input unavailable.", bundle: .skydive, locale: .skydive)) }
                    let requiresOutsideApp: Bool
                    switch action {
                    case let .tap(x,y):
                        tapped = true; tapPoint = CGPoint(x:x,y:y); requiresOutsideApp = true
                    case let .multiTap(x,y,_):
                        tapped = true; tapPoint = CGPoint(x:x,y:y); requiresOutsideApp = true
                    case let .longPress(x,y,_):
                        tapped = true; tapPoint = CGPoint(x:x,y:y); requiresOutsideApp = true
                    case .button(.screenshot):
                        requiresOutsideApp = false
                    case .button:
                        navigated = true; requiresOutsideApp = false
                    case .swipe:
                        navigated = true; requiresOutsideApp = (kind != "computer.hotkey")
                    default:
                        requiresOutsideApp = (kind != "computer.hotkey")
                    }
                    issue = .deliveryFailed
                    if case let .swipe(x,y,endX,endY,_) = action {
                        if kind == "computer.scroll" {
                            let distance = abs(endY-y)
                            if abs(endX-x) > distance { scrollStep = .horizontal }
                            else if distance < 0.15 { scrollStep = endY < y ? .fineDown : .fineUp }
                            else if distance < 0.4 { scrollStep = endY < y ? .normalDown : .normalUp }
                            else { scrollStep = endY < y ? .largeDown : .largeUp }
                        }
                        verticalScroll = kind != "computer.hotkey" && abs(endY-y) > abs(endX-x)
                    }
                    // Never send the model a partial scroll as the next actionable view.
                    scrollInFlight = kind == "computer.scroll"
                    phoneActionInFlight = true
                    defer { scrollInFlight = false; phoneActionInFlight = false }
                    let pace = navigated ? 1.0 : 0.65
                    try await PhoneInputDelivery.deliver(action,settleVertical:kind != "computer.hotkey",contextIsValid:{
                        self.transition == current && self.streaming &&
                        (!requiresOutsideApp || (self.leftApp && model.backgrounded)) &&
                        model.inputReady && model.session?.id == device.id &&
                        Date().timeIntervalSince(self.frameTime) < 1.5 &&
                        model.latestFrame.map(self.valid) == true
                    },send:{ event in
                        try await self.deliver(event,geometry:geometry,to:device)
                    },saveScreenshot:{
                        try await model.saveScreenshotToPhotos {
                            self.transition == current && self.streaming && !self.paused && model.session?.id == device.id
                        }
                    },sleep:{ delay in try await Task.sleep(for:.seconds(delay * pace)) })
                    try Task.checkCancellation()
                    inputs += 1; lastAction = Date()
                }
                try Task.checkCancellation()
                let outcome: GlideReport.Result = unconfirmed ? .deliveryFailed : (inputs > before ? .accepted : .processed)
                diagnostics.record(actionKind,outcome,since:began,arrival:arrival,scroll:scrollStep,
                                   link:linkPath,pickupMs:pickupMs,serviceMs:serviceMs)
                if inputs > before && streaming {
                    noteUserActivity(source: "action")
                    activity.performedAction()
                    lastHelp = nil
                    if note?.kind == .help || note?.kind == .done { display(nil) }
                }
                if (navigated || tapped) && streaming {
                    if note == nil {
                        display(SessionNote(.progress,verticalScroll ? String(localized: "Scrolling…", bundle: .skydive, locale: .skydive) : String(localized: "Checking the screen…", bundle: .skydive, locale: .skydive)))
                    }
                    feedback.began(at:lastAction,vertical:verticalScroll,tap:tapped,target:tapPoint)
                    if navigated { cursor = GlideCursor(width:cursor.width,height:cursor.height) }
                    // Wait for a post-input image before acknowledging a tap or lift. If
                    // capture stalls, retain the guard against stale input.
                    let timeout = ContinuousClock.now.advanced(by:.milliseconds(2600))
                    try await frameGate.wait(until:timeout) {
                        feedback.pending != nil && streaming
                    }
                    if feedback.pending != nil && streaming {
                        diagnostics.navigationTimeout()
                        display(SessionNote(.help,String(localized: "Waiting for the screen to settle.", bundle: .skydive, locale: .skydive)), isTransientNavigation: true)
                    }
                }
            } catch {
                try Task.checkCancellation()
                cancelContact()
                if let delivery = error as? PhoneInputDelivery.Failure {
                    switch delivery {
                    case .contextChanged: issue = .contextChanged
                    case .invalidAction: issue = .invalidAction
                    }
                }
                diagnostics.record(actionKind,issue,since:began,arrival:arrival,scroll:scrollStep,link:linkPath,pickupMs:pickupMs,serviceMs:serviceMs)
                if launch == nil && streaming && arrival >= acceptingNotesSince && !checking {
                    switch issue {
                    case .unsupported, .invalidAction: display(SessionNote(.help,String(localized: "I can’t perform that action on this iPhone.", bundle: .skydive, locale: .skydive)))
                    case .deliveryFailed, .inputUnavailable: display(SessionNote(.help,String(localized: "I couldn’t control this screen. Try again.", bundle: .skydive, locale: .skydive)))
                    case .frameTimeout: display(SessionNote(.help,String(localized: "I couldn’t see an updated screen.", bundle: .skydive, locale: .skydive)))
                    default: break
                    }
                }
                // Keep stale commands blocked. Use the previously accepted
                // failure receipt without replaying input on a changed screen.
                if issue != .oldView { failedInputs += 1 }
                receipt["status"] = "failed"
                receipt["code"] = "execution_failed"
            }
            receipt["timestamp"] = Int((ProcessInfo.processInfo.systemUptime-origin)*1e6)
            receipts[id] = receipt; results.append(receipt)
        }
        try sendCommandResults(results)
    }

    private func sendCommandResults(_ results: [[String:Any]]) throws {
        guard !results.isEmpty else { return }
        failure = .replyFailed
        let replyID = UUID().uuidString
        let reply: [String:Any] = ["type":"computer.command.results","event_id":replyID,"results":results,"held_modifiers":cursor.heldModifierNames]
        let buffer = RTCDataBuffer(data:try JSONSerialization.data(withJSONObject:reply),isBinary:false)
        let sent = ProcessInfo.processInfo.systemUptime
            guard channel?.sendData(buffer) == true else { throw GlideError(String(localized: "Could not acknowledge command.", bundle: .skydive, locale: .skydive)) }
        diagnostics.sentReply(id:replyID,at:sent)
    }
}
