import CellUse
import CellUseRuntime
import PhoneProbeCore
import SwiftUI
import SafariServices
import UIKit
import UniformTypeIdentifiers

private struct ApprovalPage: Identifiable {
    let url: URL
    let id = UUID()
}

private struct ApprovalBrowser: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> SFSafariViewController {
        SFSafariViewController(url:url)
    }
    func updateUIViewController(_ controller:SFSafariViewController,context:Context) {}
}

struct GlideHome: View {
    @State private var model = ProbeModel()
    @State private var account = GlideAccount()
    @State private var live = GlideLive()
    @State private var mcp = SkydiveMCPServer()
    @State private var typedPrompt = ""
    @State private var sendingPrompt = false
    @AppStorage("glide.connectedOnce") private var returning = false
    @State private var reconnect: Task<Void,Never>?
    private var canStart: Bool { returning || model.phoneReady }
    @State private var login: Task<Void,Never>?
    @State private var settings = false
    @State private var setup = false
    @State private var authorize = false
    @State private var page: ApprovalPage?
    @State private var usingCode = false
    @State private var copied = false
    @AppStorage("skydive.shareConsent.v2") private var shareConsent = true
    @State private var share = false
    @State private var problem = ""
    @State private var showReply = false
    @State private var inbox = ReplyInbox.shared
    @State private var memory = SkydiveMemoryStore.shared
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var textSize
    @ScaledMetric private var orbSize = 164.0
    private let ink = Color(red:0.09,green:0.16,blue:0.26)
    private let blue = Color(red:0.14,green:0.35,blue:0.88)
    private var title: String {
        if reconnect != nil { return "Getting ready…" }
        if live.connected {
            if let issue = live.issue { return issue.title }
            if live.paused { return "Paused" }
            if live.quietInput { return "No sound detected" }
            if let note = live.note {
                switch note.kind {
                case .reply: return "Reply"
                case .done: return "Done"
                case .help: return "Needs help"
                case .progress: return "Working"
                }
            }
            return live.audioReady ? "Listening" : "Connecting…"
        }
        if live.active { return "Connecting…" }
        if account.busy { return account.code.isEmpty ? "Connecting…" : "Approve on OpenAI" }
        if !account.signedIn { return "Talk to your iPhone" }
        return canStart ? "Ready to dive?" : "Connect this iPhone"
    }
    private var subtitle: String {
        if reconnect != nil { return "Keep your iPhone upright while Skydive connects." }
        if let issue = live.issue { return issue.hint }
        if live.active { return live.quietInput || live.paused ? live.message : live.note?.text ?? live.message }
        if account.busy {
            if account.code.isEmpty { return "Finish signing in with OpenAI." }
            return copied ? "Paste the code on OpenAI’s page and approve. Tap Done to return." : "Copy the code and open OpenAI in one tap."
        }
        if !account.signedIn { return "Use your voice to navigate apps." }
        return canStart ? "Starting a session shares your screen and microphone with OpenAI." : "Set up screen sharing and touch control."
    }
    private var actionTitle: String {
        if reconnect != nil { return "Cancel" }
        if live.active { return "Stop session" }
        if account.busy { return "Cancel sign-in" }
        if !account.signedIn { return "Connect ChatGPT" }
        return canStart ? "Start session" : "Set up phone control"
    }

    private func handleShortcut() {
        guard phase == .active, SkydiveLaunch.shared.consume() else { return }
        guard !live.active, reconnect == nil, !account.busy, !setup, !authorize,
              !share, !inbox.presented, page == nil else { return }
        if settings {
            settings = false
            problem = "Settings closed. Tap Start session when you’re ready."
            return
        }
        account.restoreIfNeeded()
        beginSharing()
    }

    private func beginSharing() {
        if !account.signedIn { usingCode = false; authorize = true }
        else if !canStart { setup = true }
        else if shareConsent { startSession() }
        else { share = true }
    }

    private func startSession() {
        guard reconnect == nil, !live.active, account.signedIn else { return }
        problem = ""
        let tap = ProcessInfo.processInfo.systemUptime
        reconnect = Task { @MainActor in
            defer { reconnect = nil }
            do {
                guard !Task.isCancelled else { return }
                let meter = Task { await account.usage() }
                do { try await model.restorePhone() }
                catch { meter.cancel(); throw error }
                guard !Task.isCancelled, phase == .active, !model.backgrounded, account.signedIn else {
                    meter.cancel()
                    if !model.closing { await model.stop() }
                    return
                }
                live.start(model,account,meter:meter,tappedAt:tap)
            } catch {
                guard !Task.isCancelled else { return }
                switch error as? GlideReconnectError {
                case .pairing, .choose: setup = true
                case .tunnel: problem = "Skydive couldn’t start its local VPN. Check for another active VPN and try again."
                case .network: problem = "Check Wi-Fi and Skydive’s Local Network permission, then try again."
                case .busy: problem = "Phone control is busy. Try again in a moment."
                default:
                    switch model.lastFailure {
                    case .needsPairing, .corruptPairingRecord, .peerAuthenticationFailed:
                        problem = "Skydive couldn’t verify your pairing. Open Settings, then Phone control to pair again."
                    case .developerModeDisabled: problem = "Turn on Developer Mode in Settings under Privacy & Security."
                    case .deviceLocked: problem = "Unlock this iPhone and try again."
                    default: problem = "Skydive couldn’t reach this iPhone. Check your local VPN (e.g. Clash Mi / LocalDevVPN) or Wi-Fi and tap Start to retry."
                    }
                }
            }
        }
    }

    var body: some View {
        GeometryReader { geo in
            let compact = geo.size.height < 690 || textSize >= .xxLarge
            let content = VStack(spacing:0) {
                HStack(spacing:7) { Image("SkydiveMark").resizable().frame(width:23,height:23); Text("Skydive") }.font(.title2.bold()).padding(.top,compact ? 16 : 26)
                    .frame(maxWidth:.infinity)
                    .overlay(alignment:.topLeading) {
                        if account.signedIn {
                            Button { inbox.open() } label: {
                                Image(systemName:"bubble.left.and.text.bubble.right").font(.title3).padding(12)
                            }.accessibilityLabel("Replies").padding(.top,14).disabled(reconnect != nil)
                        }
                    }
                    .overlay(alignment:.topTrailing) {
                        Button { settings = true } label: {
                            Image(systemName:"gearshape").font(.title3).padding(12)
                        }.accessibilityLabel("Settings")
                        .padding(.top,14).disabled(live.active || account.busy || reconnect != nil)
                    }
                Spacer(minLength:compact ? 12 : 30)
                let d = min(orbSize,geo.size.width*0.46,geo.size.height*(compact ? 0.15 : 0.25))
                SkydiveBloom(size:d,listening:live.streaming,
                             visible:!setup && !settings && page == nil && !share && !authorize)
                    .scaleEffect(reduceMotion ? 1 : (live.streaming ? 1.055 : (live.active || reconnect != nil ? 0.96 : 1)))
                    .animation(reduceMotion ? nil : .spring(duration:0.45,bounce:0.19),value:live.streaming)
                    .animation(reduceMotion ? nil : .easeInOut(duration:0.22),value:live.active || reconnect != nil)
                Text(title).font(.system(size:30,weight:.bold)).tracking(-0.9).padding(.top,compact ? 16 : 40)
                    .contentTransition(.opacity)
                    .animation(reduceMotion ? nil : .easeInOut(duration:0.2),value:title)
                Text(verbatim:subtitle)
                    .lineLimit(live.note == nil ? nil : 3)
                    .privacySensitive(live.note != nil)
                    .contentTransition(.opacity)
                    .animation(reduceMotion ? nil : .easeInOut(duration:0.2),value:subtitle)
                    .font(.body).lineSpacing(3).foregroundStyle(ink.opacity(0.73))
                    .frame(maxWidth:320).fixedSize(horizontal:false,vertical:true).padding(.top,12)
                if account.signedIn && !live.active && reconnect == nil && memory.hasActiveMemory(forAccount:account.contextScopeKey) {
                    let recentCount = memory.visibleTurns(forAccount:account.contextScopeKey).count
                    Label {
                        if memory.continuityEnabled && recentCount > 0 {
                            Text("Memory active · \(recentCount) recent turns")
                        } else {
                            Text("Long-term memory active")
                        }
                    } icon: {
                        Image(systemName:"brain")
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.top,8)
                }
                if live.note != nil && !live.quietInput {
                    Button("Read full message") {
                        if let saved = inbox.items.first, saved.note == live.note { inbox.open(saved.id) }
                        else { showReply = true }
                    }
                        .font(.subheadline.weight(.medium)).padding(.top,8)
                }
                if !account.code.isEmpty {
                    Text(account.code).font(.title2.monospaced().bold()).privacySensitive().padding(.vertical,14)
                    Button {
                        UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier:account.code]],
                            options:[.localOnly:true,.expirationDate:Date().addingTimeInterval(120)])
                        copied = true
                        page = ApprovalPage(url:URL(string:"https://auth.openai.com/codex/device")!)
                    } label: {
                        Label("Copy code & open OpenAI",systemImage:"doc.on.doc")
                    }.buttonStyle(.borderedProminent)
                } else if account.busy {
                    ProgressView().padding(.top,16)
                }
                if live.connected {
                    HStack(spacing:12) {
                        Button {
                            if live.paused { live.resumeFromButton(model) } else { live.pause() }
                        } label: {
                            Label(live.needsUnmute ? "Unmute and resume" : live.paused ? "Resume" : "Pause",systemImage:live.paused ? "play.fill" : "pause.fill")
                                .font(.subheadline.weight(.semibold)).padding(.horizontal,18).frame(minHeight:44)
                                .background(.white.opacity(0.85),in:Capsule())
                        }.buttonStyle(.plain)
                        Button {
                            live.setMicMuted(!live.micMuted)
                        } label: {
                            Label(live.micMuted ? "Mic muted" : "Mute mic",systemImage:live.micMuted ? "mic.slash.fill" : "mic.fill")
                                .font(.subheadline.weight(.semibold)).padding(.horizontal,16).frame(minHeight:44)
                                .background((live.micMuted ? Color.orange.opacity(0.18) : Color.white.opacity(0.85)),in:Capsule())
                        }.buttonStyle(.plain)
                    }.padding(.top,18)
                    HStack(spacing:8) {
                        TextField("Send text prompt…",text:$typedPrompt)
                            .textFieldStyle(.plain)
                            .submitLabel(.send)
                            .onChange(of:typedPrompt) { _, newValue in
                                if !newValue.isEmpty { live.noteUserActivity(source:"keyboard") }
                            }
                            .onSubmit { submitTypedPrompt() }
                        Button {
                            submitTypedPrompt()
                        } label: {
                            Image(systemName:sendingPrompt ? "hourglass" : "arrow.up.circle.fill")
                                .font(.title2)
                        }
                        .disabled(sendingPrompt || typedPrompt.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty)
                    }
                    .padding(.horizontal,14).padding(.vertical,10)
                    .background(.white.opacity(0.9),in:RoundedRectangle(cornerRadius:16))
                    .frame(maxWidth:380)
                    .padding(.top,12)
                }
                if !live.active && !account.busy && reconnect == nil {
                    if !problem.isEmpty { Text(problem).foregroundStyle(.red).padding(.top,16) }
                    else if !live.message.isEmpty && account.signedIn {
                        Text(live.message).font(.subheadline).foregroundStyle(.secondary).padding(.top,14)
                    }
                }
                Spacer(minLength:compact ? 16 : 40)
                Button {
                    if let reconnect { reconnect.cancel() }
                    else if live.active { live.stop() }
                    else if account.busy { login?.cancel() }
                    else { beginSharing() }
                } label: {
                    HStack(spacing:10) {
                        if live.active { Image(systemName:"stop.fill") }
                        else if reconnect == nil && !account.busy && account.signedIn && canStart {
                            Image(systemName:"waveform").font(.title3.weight(.semibold))
                        }
                        Text(actionTitle).font(.headline)
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal,20).padding(.vertical,15)
                    .frame(maxWidth:.infinity,minHeight:60)
                    .background {
                        Capsule().fill(LinearGradient(colors:live.active
                            ? [Color(red:0.85,green:0.17,blue:0.23),Color(red:0.72,green:0.08,blue:0.17)]
                            : [Color(red:0.07,green:0.42,blue:0.92),blue,Color(red:0.18,green:0.23,blue:0.78)],
                            startPoint:.topLeading,endPoint:.bottomTrailing))
                            .overlay(Capsule().strokeBorder(.white.opacity(0.24),lineWidth:1))
                            .shadow(color:(live.active ? Color.red : blue).opacity(0.20),radius:14,y:7)
                    }
                    .contentShape(Capsule())
                }.buttonStyle(.plain).frame(maxWidth:380)
                    .animation(reduceMotion ? nil : .easeInOut(duration:0.24),value:live.active)
                if !account.busy && !account.signedIn {
                    Button("Sign in with a code instead") { usingCode = true; authorize = true }
                        .font(.subheadline).padding(.top,16)
                }
                if live.streaming {
                    Label("Sharing screen and microphone with OpenAI",systemImage:"dot.radiowaves.left.and.right")
                        .font(.footnote).foregroundStyle(ink.opacity(0.75)).padding(.top,18)
                } else if !live.active && account.signedIn && canStart && reconnect == nil {
                    Text("Pause or stop anytime").font(.footnote).foregroundStyle(ink.opacity(0.67))
                        .padding(.top,18)
                }
                Color.clear.frame(height:compact ? 12 : 30).accessibilityHidden(true)
            }.padding(.horizontal,24)
            if textSize.isAccessibilitySize {
                ScrollView { content.frame(minHeight:geo.size.height) }
                    .scrollBounceBehavior(.basedOnSize)
            } else {
                content.frame(maxWidth:.infinity,maxHeight:.infinity)
            }
        }
        .multilineTextAlignment(.center).foregroundStyle(ink).tint(blue)
        .background(LinearGradient(colors:[Color(red:0.88,green:0.94,blue:1),Color(red:0.98,green:0.99,blue:1)],startPoint:.top,endPoint:.bottom).ignoresSafeArea())
        .preferredColorScheme(.light)
        .sensoryFeedback(.impact(weight:.light,intensity:0.75),trigger:live.connected) { was, now in !was && now }
        .sensoryFeedback(.impact(weight:.medium,intensity:0.85),trigger:live.connected) { was, now in was && !now }
        .onChange(of:live.note) { _, note in if note == nil { showReply = false } }
        .onChange(of:account.signedIn) { _, signedIn in
            if !signedIn { inbox.presented = false; inbox.clear() }
        }
        .onChange(of:account.contextScopeKey) { _, scopeKey in
            if let scopeKey { memory.syncAccount(scopeKey) }
        }
        .sheet(isPresented:$inbox.presented) { ReplyHistory(live:live,inbox:inbox) }
        .sheet(isPresented:$showReply) {
            NavigationStack {
                ScrollView {
                    Text(verbatim:live.note?.text ?? "").privacySensitive()
                        .frame(maxWidth:.infinity,alignment:.leading).padding()
                }.navigationTitle("Skydive").navigationBarTitleDisplayMode(.inline)
                    .toolbar { Button("Done") { showReply = false } }
                    .safeAreaInset(edge:.bottom) {
                        Button("Stop session",role:.destructive) { live.stop() }.padding()
                    }
            }.presentationDetents([.medium,.large])
        }
        .sheet(isPresented:$settings) {
            SkydiveSettings(model:model,account:account,live:live,diagnostics:live.diagnostics,mcp:mcp,memory:memory)
                .onDisappear { if !account.signedIn { problem = "" } }
        }
        .sheet(isPresented:$setup) {
            NavigationStack {
                PhoneSetup(model:model)
            }
        }
        .onChange(of:account.browserURL) { _, url in
            page = url.map { ApprovalPage(url:$0) }
        }
        .onChange(of:account.busy) { _, busy in
            if !busy { page = nil }
        }
        .sheet(item:$page,onDismiss:{
            if account.browserURL != nil { login?.cancel() }
        }) { browser in
            ApprovalBrowser(url:browser.url).ignoresSafeArea()
        }
        .alert("Connect ChatGPT?",isPresented:$authorize) {
            Button("Continue") {
                problem = ""
                login = Task {
                    copied = false
                    do {
                        if usingCode { try await account.login() }
                        else { try await account.browserLogin() }
                    }
                    catch { if !Task.isCancelled { problem = error.localizedDescription } }
                }
            }
            Button("Cancel",role:.cancel) {}
        } message: {
            Text("Sign in on OpenAI’s page. You may see Codex access. This client is unofficial and saves your sign-in in this iPhone’s Keychain until you sign out. Your screen and microphone stay off during sign-in.")
        }
        .alert("Share screen and microphone?",isPresented:$share) {
            Button("Start listening") { shareConsent = true; startSession() }
            Button("Cancel",role:.cancel) {}
        } message: {
            Text("When you tap Start or run the Start Skydive shortcut, your screen and microphone, including visible notifications, will stream to OpenAI. Sharing continues when you return here until you tap Pause or Stop.")
        }
        .task {
            GlideAccount.onSignOut = { try SkydiveMCPClientStore.shared.handleSignOut() }
            memory.syncAccount(account.contextScopeKey)
            mcp.attach(model:model,account:account,live:live)
        }
        .onChange(of:SkydiveLaunch.shared.pending,initial:true) { _,_ in handleShortcut() }
        .onChange(of:phase) { _, phase in
            if phase == .background { reconnect?.cancel(); live.background(true) }
            if phase == .active { account.restoreIfNeeded(); memory.syncAccount(account.contextScopeKey); live.background(false) }
            model.sceneChanged(isBackground:phase == .background, streamingAudio:live.streaming)
            if phase == .active { handleShortcut() }
        }
    }

    private func submitTypedPrompt() {
        let text = typedPrompt.trimmingCharacters(in:.whitespacesAndNewlines)
        guard !text.isEmpty, !sendingPrompt, live.connected else { return }
        sendingPrompt = true
        typedPrompt = ""
        Task {
            defer { sendingPrompt = false }
            do {
                _ = try await live.sendTextPrompt(text)
            } catch {
                problem = error.localizedDescription
            }
        }
    }
}

private struct SkydiveSettings: View {
    let model: ProbeModel
    let account: GlideAccount
    let live: GlideLive
    let diagnostics: GlideDiagnostics
    let mcp: SkydiveMCPServer
    let memory: SkydiveMemoryStore
    @State private var remoteMCP = SkydiveMCPClientStore.shared
    @Environment(\.dismiss) private var dismiss
    @AppStorage("skydive.shareConsent.v2") private var consent = true
    @AppStorage("launch.disabled") private var launchDisabled = false
    @AppStorage("launch.alarmRoutine") private var alarmRoutine = true
    @AppStorage(GlideLive.idleSleepDefaultsKey) private var idleSleepSeconds = IdleSleepPolicy.defaultTimeoutSeconds
    @State private var checkingPhone = false
    @State private var screenCheck = ""
    @State private var confirmSignOut = false

    private func runPhoneCheck() async {
        defer { checkingPhone = false }
        screenCheck = "Checking screen capture…"
        do {
            try await model.restorePhone()
            try Task.checkCancellation()
            screenCheck = "Screen capture is working."
        } catch {
            screenCheck = "Couldn’t connect. Check Phone control and try again."
        }
        if !model.closing && (model.hasSession || model.connecting) { await model.stop() }
    }
    @State private var logoutError = false
    @State private var logoutErrorMessage = ""
    @State private var destination: Destination?
    private enum Destination: String, Identifiable {
        case phone, usage
        var id: String { rawValue }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button { destination = .phone } label: {
                        Label("Phone control",systemImage:"iphone")
                    }
                    NavigationLink { SkydiveKeyboardSetup() } label: {
                        Label("Skydive Keyboard",systemImage:"keyboard")
                    }
                    NavigationLink { SkydiveMemorySettings(memory:memory,accountKey:account.contextScopeKey) } label: {
                        HStack {
                            Label("Memory & context",systemImage:"brain")
                            Spacer()
                            Text(memory.hasActiveMemory(forAccount:account.contextScopeKey) ? "Active" : (memory.continuityEnabled ? "On" : "Off"))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    NavigationLink { SkydiveMCPSettings(mcp:mcp) } label: {
                        HStack {
                            Label("MCP Server",systemImage:"network.badge.shield.half.filled")
                            Spacer()
                            Text(mcp.running ? "Running" : (mcp.enabled ? "Error" : "Off"))
                                .font(.caption).foregroundStyle(mcp.running ? .green : .secondary)
                        }
                    }
                    NavigationLink { RemoteMCPSettingsView(store:remoteMCP) } label: {
                        HStack {
                            Label("EveryInfra / MCP",systemImage:"network")
                            Spacer()
                            Group {
                                if remoteMCP.enabled {
                                    if remoteMCP.hasAPIKey {
                                        Text("On · \(remoteMCP.availableTools.count) tools")
                                    } else {
                                        Text("Needs key")
                                    }
                                } else {
                                    Text("Off")
                                }
                            }.font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    NavigationLink {
                        Form {
                            Section("Set up the Action Button") {
                                Text("1. Open iPhone Settings and choose Action Button.")
                                Text("2. Swipe to Shortcut, then tap Choose a Shortcut.")
                                Text("3. Search for Start Skydive and select it.")
                            }
                            Section {
                                Text("Press and hold the Action Button to open Skydive. Unlock your iPhone if asked.")
                                Text("Once set up, this starts sharing your screen and microphone with OpenAI. Your sharing confirmation setting still applies.")
                            }
                        }.navigationTitle("Action Button")
                    } label: {
                        Label("Action Button",systemImage:"button.vertical.left.press")
                    }
                    NavigationLink { MicrophoneCheck() } label: {
                        Label("Test microphone",systemImage:"mic")
                    }
                    Button { destination = .usage } label: {
                        Label("Usage & history",systemImage:"chart.bar")
                    }
                }
                Section {
                    Picker("Idle timeout",selection:$idleSleepSeconds) {
                        Text("Off").tag(0.0)
                        Text("3 minutes").tag(180.0)
                        Text("5 minutes (Default)").tag(300.0)
                        Text("10 minutes").tag(600.0)
                        Text("15 minutes").tag(900.0)
                        Text("30 minutes").tag(1800.0)
                    }
                    .onChange(of:idleSleepSeconds) { _, newValue in
                        live.idleSleepSeconds = newValue
                    }
                } header: {
                    Text("Auto-Sleep")
                } footer: {
                    Text("Automatically stops the live session, microphone, and phone control when there is no voice, MCP, or keyboard input for the chosen time. If MCP Server is enabled, a new MCP prompt wakes it again.")
                }
                Section {
                    Toggle("Open apps directly",isOn:Binding(get:{ !launchDisabled },set:{ launchDisabled = !$0 }))
                    if !launchDisabled { Toggle("Use my alarm shortcut",isOn:$alarmRoutine) }
                } footer: {
                    if alarmRoutine && !launchDisabled {
                        Text("Say “Run my alarm shortcut” to run your saved Skydive Alarms shortcut once per session. Only enable this if you trust its actions.")
                    } else if !launchDisabled {
                        Text("Any installed app (by alias or bundle ID), Shortcuts and URLs can open directly without Search.")
                    }
                }
                ReplyPreferences()
                Section {
                    Button { checkingPhone = true } label: {
                        HStack {
                            Label("Test phone control",systemImage:"checkmark.circle")
                            Spacer()
                            if checkingPhone { ProgressView() }
                        }
                    }
                    if !screenCheck.isEmpty {
                        Label(screenCheck,systemImage:"iphone").font(.subheadline)
                    }
                } footer: {
                    Text("Tests screen capture on this iPhone using the local VPN. No ChatGPT session starts.")
                }
                if account.signedIn {
                    if consent {
                        Section {
                            Button("Ask before sharing next time") { consent = false }
                        } footer: {
                            Text("Start session shares your screen and microphone with OpenAI until you pause or stop.")
                        }
                    }
                    Section {
                        Button("Sign out",role:.destructive) { confirmSignOut = true }
                    }
                }
                Section {
                    let version = Bundle.main.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String ?? "—"
                    let build = Bundle.main.object(forInfoDictionaryKey:"CFBundleVersion") as? String ?? "—"
                    LabeledContent("Skydive",value:"\(version) (build \(build))")
                } footer: {
                    Text("An unofficial client for personal use.")
                }
            }
            .disabled(checkingPhone)
            .interactiveDismissDisabled(checkingPhone)
            .task(id:checkingPhone) { if checkingPhone { await runPhoneCheck() } }
            .navigationTitle("Settings")
            .toolbar { Button("Done") { dismiss() }.disabled(checkingPhone) }
            .sheet(item:$destination) { item in
                switch item {
                case .phone: NavigationStack { PhoneSetup(model:model) }
                case .usage: RunDetails(diagnostics:diagnostics,account:account)
                }
            }
            .confirmationDialog("Sign out of Skydive?",isPresented:$confirmSignOut,titleVisibility:.visible) {
                Button("Sign out",role:.destructive) {
                    // Only block sign-out when loaded recent turns exist and cannot be cleared on disk;
                    // corrupt/unreadable storage or empty turns must never trap sign-out.
                    memory.load()
                    if memory.isLoaded && (!memory.turns.isEmpty || memory.hasUnsavedChanges) {
                        guard memory.clearRecentContext() else {
                            logoutErrorMessage = "Couldn’t clear recent context. Unlock your iPhone and try again."
                            logoutError = true
                            return
                        }
                    } else if memory.isLoaded {
                        _ = memory.clearRecentContext()
                    }
                    do {
                        try account.logout { try SkydiveMCPClientStore.shared.handleSignOut() }
                        live.stop()
                        consent = false
                        dismiss()
                    } catch {
                        logoutErrorMessage = (error as? GlideError)?.message ?? "Unlock your iPhone and try again."
                        logoutError = true
                    }
                }
            } message: {
                Text("Recent context and the saved remote MCP key will be cleared. Long-term preferences will stay on this iPhone.")
            }
            .alert("Couldn’t sign out",isPresented:$logoutError) {
                Button("OK",role:.cancel) {}
            } message: { Text(logoutErrorMessage) }
        }
        .multilineTextAlignment(.leading)
    }
}

private struct SkydiveMemorySettings: View {
    let memory: SkydiveMemoryStore
    let accountKey: String?
    @State private var instructionsDraft: String
    @State private var quickNote = ""
    @State private var confirmClearRecent = false
    @State private var confirmClearPreferences = false
    @State private var confirmResetStorage = false
    @FocusState private var editorFocused: Bool

    init(memory: SkydiveMemoryStore, accountKey: String? = nil) {
        self.memory = memory
        self.accountKey = accountKey
        _instructionsDraft = State(initialValue:memory.customInstructions)
    }

    private var visibleTurns: [SkydiveMemoryTurn] {
        memory.visibleTurns(forAccount:accountKey)
    }

    private var canEditRecentContext: Bool {
        memory.canAccessRecentTurns(forAccount:accountKey)
    }

    private var canAddNote: Bool {
        canEditRecentContext && !SkydiveMemoryFormatter.sanitize(quickNote,maxChars:SkydiveMemoryFormatter.maxTurnChars).isEmpty
    }

    private func addNote() {
        if canAddNote, memory.addManualNote(quickNote,accountKey:accountKey) { quickNote = "" }
    }

    var body: some View {
        Form {
            Section {
                Toggle("Continue previous context",isOn:Binding(
                    get:{ memory.continuityEnabled },set:memory.setContinuityEnabled
                ))
                if !canEditRecentContext && memory.isLoaded {
                    Text("Sign in to view or edit account session context.").foregroundStyle(.secondary)
                } else if visibleTurns.isEmpty {
                    Text("No recent context").foregroundStyle(.secondary)
                }
                ForEach(visibleTurns) { turn in
                    VStack(alignment:.leading,spacing:6) {
                        HStack {
                            Text(turn.role == .user ? "User" : "Assistant")
                                .fontWeight(.semibold)
                                .padding(.horizontal,7).padding(.vertical,2)
                                .background(.quaternary,in:Capsule())
                            Spacer()
                            Text(turn.timestamp,format:.dateTime.month(.abbreviated).day().hour().minute())
                                .foregroundStyle(.secondary)
                        }.font(.caption)
                        Text(verbatim:turn.text).font(.subheadline).privacySensitive()
                            .fixedSize(horizontal:false,vertical:true)
                    }
                }.onDelete { offsets in
                    memory.removeTurns(at:offsets,accountKey:accountKey)
                }
                if !visibleTurns.isEmpty {
                    Button("Clear recent context",role:.destructive) { confirmClearRecent = true }
                }
            } header: {
                Text("Session continuity")
            } footer: {
                Text("When enabled, Skydive saves recent prompts and replies on this iPhone and shares them with OpenAI as background for new sessions, even after a restart. Turning it off pauses recording and sharing without deleting saved turns.")
            }
            Section {
                ZStack(alignment:.topLeading) {
                    TextEditor(text:Binding(get:{ instructionsDraft },set:{ value in
                        instructionsDraft = String(value.prefix(SkydiveMemoryFormatter.maxCustomInstructionsChars))
                        memory.setCustomInstructions(instructionsDraft)
                    }))
                        .focused($editorFocused)
                        .frame(minHeight:140)
                        .accessibilityLabel("Standing preferences")
                        .privacySensitive()
                    if instructionsDraft.isEmpty {
                        Text("E.g. Reply in English and keep summaries brief.")
                            .foregroundStyle(.secondary)
                            .padding(.horizontal,5).padding(.top,8)
                            .allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
                Text("\(instructionsDraft.count) / \(SkydiveMemoryFormatter.maxCustomInstructionsChars)")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    .frame(maxWidth:.infinity,alignment:.trailing)
                if !memory.customInstructions.isEmpty {
                    Button("Clear long-term memory",role:.destructive) { confirmClearPreferences = true }
                }
            } header: {
                Text("Long-term memory")
            } footer: {
                Text("Skydive shares these standing preferences with OpenAI when a session starts. They stay on this iPhone when you sign out.")
            }
            Section {
                HStack {
                    TextField("Add a context note for next session…",text:$quickNote)
                        .submitLabel(.done)
                        .onSubmit { addNote() }
                        .disabled(!canEditRecentContext)
                        .privacySensitive()
                    Button("Add") { addNote() }
                        .buttonStyle(.borderless)
                        .disabled(!canAddNote)
                }
            } header: {
                Text("Quick note")
            } footer: {
                if !canEditRecentContext && memory.isLoaded {
                    Text("Sign in to add session context notes without mixing accounts.")
                } else if !memory.continuityEnabled {
                    Text("Turn on session continuity to include your note in a new session.")
                }
            }
            if memory.storageError {
                Section {
                    Label("Couldn’t read or save memory. Unlock your iPhone and try again, or reset unreadable memory storage.",systemImage:"exclamationmark.triangle")
                        .font(.footnote).foregroundStyle(.secondary)
                    Button("Reset memory storage",role:.destructive) { confirmResetStorage = true }
                }
            }
        }
        .navigationTitle("Memory & context")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            memory.syncAccount(accountKey)
            if !editorFocused { instructionsDraft = memory.customInstructions }
        }
        .toolbar {
            ToolbarItemGroup(placement:.keyboard) {
                if editorFocused {
                    Spacer()
                    Button("Done") { editorFocused = false }
                }
            }
        }
        .confirmationDialog("Clear recent context?",isPresented:$confirmClearRecent,titleVisibility:.visible) {
            Button("Clear recent context",role:.destructive) { memory.clearRecentContext() }
        }
        .confirmationDialog("Clear long-term memory?",isPresented:$confirmClearPreferences,titleVisibility:.visible) {
            Button("Clear long-term memory",role:.destructive) {
                memory.clearLongTermMemory()
                instructionsDraft = memory.customInstructions
            }
        }
        .confirmationDialog("Reset memory storage?",isPresented:$confirmResetStorage,titleVisibility:.visible) {
            Button("Reset memory storage",role:.destructive) {
                if memory.clearAll() { instructionsDraft = memory.customInstructions }
            }
        } message: {
            Text("Deletes the local memory file on this iPhone so memory and context can start fresh.")
        }
    }
}

private struct RunDetails: View {
    let diagnostics: GlideDiagnostics
    let account: GlideAccount
    @State private var usage: AccountUsage?
    @State private var loading = true
    @State private var measuring = true
    @State private var history: [GlideReport] = []
    @State private var selected = 0
    @State private var confirmDelete = false

    private func label(_ index: Int) -> String {
        let stamp = history[index].startedAt?.formatted(date:.abbreviated,time:.standard) ?? "Earlier run"
        return index == 0 ? "Latest · " + stamp : stamp
    }
    @Environment(\.dismiss) private var dismiss
    @State private var failed = false

    var body: some View {
        NavigationStack {
            List {
                if account.signedIn || !account.lastUsageError.isEmpty {
                    Section("Account usage") {
                        if let usage {
                            ForEach(usage.windows.indices,id:\.self) { i in
                                let window = usage.windows[i]
                                VStack(alignment:.leading,spacing:5) {
                                    LabeledContent(window.label,value:window.remaining + " left")
                                    ProgressView(value:100-window.used_percent,total:100)
                                    Text("Resets " + Date(timeIntervalSince1970:Double(window.reset_at)).formatted(date:.abbreviated,time:.shortened))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        } else if loading { ProgressView() }
                        else {
                            VStack(alignment:.leading,spacing:5) {
                                Text("Account limits unavailable. Pull down to retry.")
                                if !account.lastUsageError.isEmpty {
                                    Text(account.lastUsageError).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
                if history.indices.contains(selected) {
                    let run = history[selected]
                    Section("Session history") {
                        Picker("Run",selection:$selected) {
                            ForEach(history.indices,id:\.self) { i in Text(label(i)).tag(i) }
                        }.pickerStyle(.navigationLink)
                        if let build = run.build { LabeledContent("Build",value:build) }
                        LabeledContent("Actions delivered",value:String(run.accepted))
                        LabeledContent("Commands declined",value:String(run.declined))
                        let helps = run.actions.filter { $0.notice == .help }
                        if let last = helps.last {
                            let resumed = run.actions.contains { $0.atMs > last.atMs && $0.result == .accepted }
                            LabeledContent("Help shown",value:String(helps.count))
                            LabeledContent("Input after last Help",value:resumed ? "Yes" : "None")
                        }
                        if let last = run.performance?.lastInputMs {
                            LabeledContent("Time after last input",value:String(format:"%.1f s",Double(max(0,run.durationMs-last))/1000))
                        }
                        if let timeouts = run.performance?.navigationTimeouts {
                            LabeledContent("Screen update timeouts",value:String(timeouts))
                        }
                    }

                    Section {
                        LabeledContent("Time sharing",value:"\(run.sharingMs/1000) s")
                        if let changes = run.usageChange, !changes.isEmpty {
                            ForEach(changes.indices,id:\.self) { i in
                                let change = changes[i]
                                let label = change.seconds == 604800 ? "Weekly" : "\(change.seconds/3600) hour"
                                LabeledContent(label,value:change.points == 0 ? "No visible change" : String(format:"%.2f%% used",change.points))
                            }
                        } else if measuring && selected == 0 { Text("Checking account change…").foregroundStyle(.secondary) }
                        else { Text("No comparable usage readings yet.").foregroundStyle(.secondary) }
                    } header: { Text("Estimated usage") }
                    footer: { Text("Based on account changes during the run. Other sessions, rounding and delayed updates can affect this estimate.") }

                    if let perf = run.performance {
                        Section {
                            if let span = perf.inputSpanMs {
                                LabeledContent("First to last input",value:String(format:"%.2f s",Double(span)/1000))
                            }
                            if let frames = perf.navigationFrames, frames > 0 {
                                LabeledContent("Screen update after navigation",value:"\((perf.navigationDelayMs ?? 0)/frames) ms avg")
                            }
                            if let packets = perf.audioPackets {
                                LabeledContent("Audio packets sent",value:String(packets))
                                LabeledContent("Video packets sent",value:String(perf.videoPackets ?? 0))
                                if let signal = perf.signalDetected {
                                    LabeledContent("WebRTC signal",value:signal ? "Detected" : "Silent")
                                }
                                if let signal = perf.microphoneSignal {
                                    LabeledContent("Microphone signal",value:signal ? "Detected" : "Silent")
                                }
                                if let count = perf.audioRestarts {
                                    LabeledContent("Microphone retries",value:String(count))
                                }
                            }
                            if let taps = perf.tapFrames, taps > 0 {
                                LabeledContent("Screen update after tap",value:"\((perf.tapDelayMs ?? 0)/taps) ms avg")
                            }
                            if let moving = perf.movingFrames {
                                LabeledContent("Moving frames held back",value:String(moving))
                            }
                            if let hits = perf.settleLimitHits {
                                LabeledContent("Scroll waits reaching 2 seconds",value:String(hits))
                            }
                            LabeledContent("Stale commands blocked",value:String(run.actions.filter { $0.result == .oldView }.count))
                            LabeledContent("Command batches",value:String(perf.batches))
                            LabeledContent("Waiting for frames",value:"\(perf.frameWaitMs) ms")
                            LabeledContent("Wait commands",value:String(format:"%.2f s",Double(perf.sleepMs)/1000))
                            LabeledContent("Average frame processing",value:"\(perf.renderMs/max(1,perf.rendered)) ms")
                            LabeledContent("Duplicate frames skipped",value:String(perf.skipped))
                        } header: { Text("Performance") }
                        footer: { Text("Frame processing includes resizing and duplicate checks. Input timing excludes startup and the final voice reply.") }
                    }
                    Section("Session") {
                        LabeledContent("End reason",value:run.end?.rawValue ?? "Incomplete report")
                        if let status = run.httpStatus { LabeledContent("HTTP status",value:String(status)) }
                        if let detail = run.failureDetail, !detail.isEmpty {
                            LabeledContent("Failure detail",value:detail)
                        }
                        if let code = run.serviceCode {
                            LabeledContent("Service error",value:code)
                            if let matched = run.errorReferencesLastReply {
                                LabeledContent("Error references last reply",value:matched ? "Yes" : "No")
                            }
                            if let ms = run.errorAfterReplyMs {
                                LabeledContent(ms < 0 ? "Error before reply" : "Error after reply",value:"\(abs(ms)) ms")
                            }
                            if let ms = run.errorQueueMs { LabeledContent("Error queued",value:"\(ms) ms") }
                        }
                        LabeledContent("Duration",value:"\(run.durationMs/1000) s")
                        if let ms = run.phoneSetupMs { LabeledContent("Phone setup",value:"\(ms) ms") }
                        if let ms = run.firstSoundMs { LabeledContent("Start to first sound",value:"\(ms) ms") }
                        if let ms = run.connectionMs { LabeledContent("Live connection",value:"\(ms) ms") }
                        LabeledContent("Audio interruptions",value:String(run.interruptions))
                        LabeledContent("Screen frames per second",value:String(format:"%.1f",run.fps))
                        LabeledContent("Average frame age",value:"\(run.meanFrameAgeMs) ms")
                        LabeledContent("Control stalls",value:String(run.stalls))
                    }
                    Section("Timeline · newest first") {
                        if run.omitted > 0 { Text("\(run.omitted) earlier events omitted") }
                        ForEach(run.actions.indices.reversed(),id:\.self) { i in
                            let action = run.actions[i]
                            RunEventRow(action:action)
                        }
                    }
                    Section {
                        Button("Delete history",role:.destructive) { confirmDelete = true }
                            .confirmationDialog("Delete all local session reports?",isPresented:$confirmDelete,titleVisibility:.visible) {
                                Button("Delete all reports",role:.destructive) {
                                    do { try diagnostics.delete(); dismiss() } catch { failed = true }
                                }
                            }
                        if failed { Text("Couldn’t delete the report.") }
                    } footer: {
                        Text("The last 20 runs stay on this iPhone. Reports contain timing, action categories, and sanitized connection errors, never screenshots, audio, typed text or replies.")
                    }
                } else {
                    Text("No report yet. Your next live session will save a report here.")
                }
            }
            .navigationTitle("Usage & history")
            .task {
                history = diagnostics.history()
                usage = await account.usage()
                loading = false
                await diagnostics.waitForUsage()
                history = diagnostics.history()
                measuring = false
            }
            .refreshable { usage = await account.usage() }
            .toolbar { Button("Done") { dismiss() } }
        }
    }
}

private struct RunEventRow: View {
    let action: GlideReport.Action
    var body: some View {
        VStack(alignment:.leading,spacing:4) {
            HStack {
                Text(action.notice?.rawValue.capitalized ?? action.kind.rawValue.capitalized)
                    .font(.subheadline.weight(.medium))
                if let scroll = action.scroll { Text(scroll.rawValue).font(.caption) }
                Spacer()
                Text(String(format:"%.2f s",Double(action.atMs)/1000)).monospacedDigit()
            }
            if action.notice == nil {
                Text("\(action.result.rawValue) · \(action.durationMs) ms")
                if let link = action.link { Text(link.label) }
                if let pickup = action.pickupMs, let service = action.serviceMs {
                    Text("Pickup \(pickup) ms · App service \(service) ms")
                }
                if let ms = action.screenMs { Text("Screen updated in \(ms) ms") }
                if action.timedOut == true { Text("Screen update timed out").foregroundStyle(.orange) }
                if let delay = action.queueMs, delay > 0 { Text("Queued for \(delay) ms") }
            }
        }.font(.caption).foregroundStyle(.secondary)
    }
}

private struct SkydiveKeyboardSetup: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var sample = ""
    @State private var status = ""
    @State private var bridgeDiagnostics: SkydiveKeyboardBridge.Diagnostics?
    @State private var appleKeyboards: (count: Int, status: String)?

    var body: some View {
        let connected = bridgeDiagnostics?.isConnected == true
        Form {
            Section("Status") {
                HStack {
                    Image(systemName: connected ? "checkmark.circle.fill" : "circle.dashed")
                        .foregroundStyle(connected ? .green : .secondary)
                    Text(connected ? "Skydive Keyboard connected (127.0.0.1)" : "Waiting for Skydive Keyboard")
                }
                if let bridgeDiagnostics {
                    LabeledContent("Listener port",value:bridgeDiagnostics.boundPort == 0 ? "Not bound" : String(bridgeDiagnostics.boundPort))
                        .font(.caption)
                    LabeledContent("Last switch",value:bridgeDiagnostics.lastSwitchOutcome.isEmpty ? "Not attempted" : bridgeDiagnostics.lastSwitchOutcome)
                        .font(.caption)
                }
                if let appleKeyboards {
                    let kbSummary: String = switch appleKeyboards.status {
                    case "found": "\(appleKeyboards.count) · Skydive found"
                    case "not_found": "\(appleKeyboards.count) · Skydive not found"
                    default: "Unknown (not reported by iOS)"
                    }
                    LabeledContent("iOS keyboards",value:kbSummary)
                        .font(.caption)
                }
                if !status.isEmpty {
                    Text(status).font(.caption).foregroundStyle(.secondary)
                }
            }
            Section("Enable in iOS Settings") {
                Text("1. Open Settings → General → Keyboard → Keyboards.")
                Text("2. Tap Add New Keyboard… and choose Skydive.")
                Text("3. Tap Skydive and turn on Allow Full Access (required for local 127.0.0.1 loopback).")
                Text("4. Skydive switches keyboards to type during a session and returns to your usual keyboard when it ends.")
            }
            Section("Local Test") {
                TextField("Tap here and switch to Skydive keyboard", text: $sample, axis: .vertical)
                    .lineLimit(1...4)
                Button("Insert test text (你好世界 Hello 123)") {
                    status = "Sending…"
                    Task {
                        do {
                            try await SkydiveKeyboardBridge.shared.insertText("你好世界 Hello 123")
                            status = "Inserted directly via Skydive Keyboard."
                        } catch {
                            status = "Keyboard not active yet. Tap the text field above, switch to Skydive keyboard (🌐), and retry."
                        }
                    }
                }
                .disabled(!connected)
                Button("Open iOS Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
            }
        }
        .navigationTitle("Skydive Keyboard")
        .task(id:scenePhase) {
            guard scenePhase == .active else { return }
            SkydiveKeyboardBridge.shared.setTestMode(true)
            defer { SkydiveKeyboardBridge.shared.setTestMode(false) }
            appleKeyboards = CellUseRuntime.appleKeyboardsInfo()
            while !Task.isCancelled {
                let snapshot = SkydiveKeyboardBridge.shared.diagnostics()
                if bridgeDiagnostics != snapshot { bridgeDiagnostics = snapshot }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        .onDisappear { SkydiveKeyboardBridge.shared.setTestMode(false) }
    }
}

private struct RemoteMCPSettingsView: View {
    @Bindable var store: SkydiveMCPClientStore
    @State private var endpoint = ""
    @State private var key = ""
    @State private var query = ""
    @State private var accountResult: RemoteMCPCallResult?
    @State private var searchResult: RemoteMCPCallResult?
    @State private var testing: Test?
    @State private var confirmEndpoint = false
    @State private var endpointChange = ""

    private enum Test { case account, search }

    private var busy: Bool { store.refreshingTools || testing != nil }
    private var hasEndpointEdit: Bool { endpoint != store.endpointURLString }
    private var canTest: Bool { !busy && !hasEndpointEdit && store.isReadyForLiveCalls }
    private var queryText: String { query.trimmingCharacters(in:.whitespacesAndNewlines) }

    var body: some View {
        Form {
            Section("Connection") {
                Toggle("Enable EveryInfra / MCP tools",isOn:$store.enabled)
                TextField("Endpoint URL",text:$endpoint)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onSubmit { changeEndpoint(endpoint) }
                Button("Save Endpoint") { changeEndpoint(endpoint) }
                    .disabled(!hasEndpointEdit)
                Button("Reset to EveryInfra") { changeEndpoint(RemoteMCPConfigValidator.defaultEveryInfraURL) }
                    .disabled(endpoint == RemoteMCPConfigValidator.defaultEveryInfraURL && !hasEndpointEdit)
            }.disabled(busy)
            Section("API Key") {
                SecureField("API key",text:$key)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .privacySensitive()
                HStack {
                    Button("Save") {
                        if store.saveAPIKey(key) {
                            key = ""
                            clearTestResults()
                        }
                    }
                    .buttonStyle(.borderless)
                    .disabled(key.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty || hasEndpointEdit)
                    Spacer()
                    Button("Clear",role:.destructive) {
                        store.clearAPIKey()
                        key = ""
                        clearTestResults()
                    }
                    .buttonStyle(.borderless)
                    .disabled(!store.hasAPIKey && !store.apiKeyRemovalPending)
                }
                if store.apiKeyRemovalPending {
                    Label("Key blocked pending removal",systemImage:"exclamationmark.lock")
                        .font(.caption).foregroundStyle(.red)
                } else if let hint = store.apiKeyHint {
                    Label("Keychain: \(hint)",systemImage:"lock.fill")
                        .font(.caption).foregroundStyle(.secondary).privacySensitive()
                } else {
                    Label("No key saved in Keychain",systemImage:"lock")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }.disabled(busy)
            Section("Tools") {
                Button("Test & Refresh Tools") { Task { await store.refreshTools() } }
                    .disabled(!canTest)
                if store.refreshingTools { ProgressView("Refreshing tools…") }
                if !store.lastError.isEmpty {
                    Label(store.lastError,systemImage:"exclamationmark.circle").foregroundStyle(.red)
                } else if !store.statusMessage.isEmpty {
                    Label(store.statusMessage,systemImage:"info.circle").foregroundStyle(.secondary)
                }
                DisclosureGroup("\(store.serverName) · \(store.availableTools.count) tools") {
                    if store.availableTools.isEmpty {
                        Text("No tools listed. Test & Refresh Tools to load the server catalog.")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(store.availableTools) { tool in
                            VStack(alignment:.leading,spacing:4) {
                                Text(verbatim:tool.name).font(.footnote.monospaced())
                                if !tool.description.isEmpty {
                                    Text(verbatim:tool.description).font(.caption).foregroundStyle(.secondary)
                                }
                                if !tool.requiredParams.isEmpty {
                                    Text("Required: \(tool.requiredParams.joined(separator:", "))")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                if !tool.optionalParams.isEmpty {
                                    Text("Optional: \(tool.optionalParams.joined(separator:", "))")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }
            Section("EveryInfra Account") {
                Button("Check EveryInfra Account") { runTest(.account) }
                    .disabled(!canTest)
                if testing == .account { ProgressView("Checking account…") }
                if let accountResult {
                    resultText(accountResult,text:Self.preview(accountResult.text, search:false))
                }
            }
            Section {
                TextField("Web search query",text:$query)
                    .submitLabel(.search)
                    .onSubmit { runTest(.search) }
                    .disabled(busy)
                Button("Search") { runTest(.search) }
                    .disabled(!canTest || queryText.isEmpty)
                if testing == .search { ProgressView("Searching…") }
                if let searchResult {
                    resultText(searchResult,text:Self.preview(searchResult.text, search:true))
                }
            } header: {
                Text("Quick Search Test")
            } footer: {
                Text("EveryInfra may charge for web searches.")
            }
            Section("Recent Tool Calls") {
                if store.recentCalls.isEmpty {
                    Text("No recent calls.").foregroundStyle(.secondary)
                } else {
                    ForEach(store.recentCalls) { call in
                        VStack(alignment:.leading,spacing:4) {
                            HStack {
                                Text(verbatim:call.toolName).font(.footnote.monospaced())
                                Spacer()
                                Text(call.date,style:.time).font(.caption).foregroundStyle(.secondary)
                            }
                            Label(call.isError ? "Error" : "Success",systemImage:call.isError ? "exclamationmark.circle" : "checkmark.circle")
                                .font(.caption).foregroundStyle(call.isError ? .red : .secondary)
                            Text(verbatim:call.preview).font(.caption).foregroundStyle(.secondary)
                                .lineLimit(3).privacySensitive()
                        }
                    }
                    Button("Clear Recent Calls",role:.destructive) { store.clearRecentCalls() }
                }
            }
            Section("Privacy") {
                Text("Tool queries go to the configured MCP server. During a live session, tool outputs are sent to OpenAI as temporary session input; Skydive does not save them to conversation memory.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .navigationTitle("EveryInfra / MCP")
        .onAppear { endpoint = store.endpointURLString }
        .confirmationDialog("Change MCP endpoint?",isPresented:$confirmEndpoint,titleVisibility:.visible) {
            Button("Use This Endpoint") { applyEndpoint(endpointChange) }
        } message: {
            Text("Future MCP requests will send the saved API key to \(endpointChange). Only continue if you trust this endpoint.")
        }
    }

    private func changeEndpoint(_ raw: String) {
        if let url = store.validatedEndpoint(raw),
           url.absoluteString != store.endpointURLString, store.hasAPIKey {
            endpointChange = url.absoluteString
            confirmEndpoint = true
        } else {
            applyEndpoint(raw)
        }
    }

    private func applyEndpoint(_ raw: String) {
        if store.setEndpointURL(raw) {
            endpoint = store.endpointURLString
            clearTestResults()
        }
    }

    private func clearTestResults() {
        accountResult = nil
        searchResult = nil
    }

    private func runTest(_ test: Test) {
        let query = queryText
        guard canTest, test == .account || !query.isEmpty else { return }
        testing = test
        switch test {
        case .account: accountResult = nil
        case .search: searchResult = nil
        }
        Task {
            defer { testing = nil }
            let result: RemoteMCPCallResult
            do {
                let args: Data
                let name: String
                switch test {
                case .account:
                    name = "everyinfra_get_account"
                    args = Data("{}".utf8)
                case .search:
                    name = "everyinfra_search"
                    args = try JSONSerialization.data(withJSONObject:["tool":"web","params":["q":query,"num":3]])
                }
                result = try await store.callTool(name:name,argumentsJSON:args)
            } catch {
                result = RemoteMCPCallResult(text:SkydiveMCPClientStore.safeMessage(for:error),isError:true)
            }
            switch test {
            case .account: accountResult = result
            case .search: searchResult = result
            }
        }
    }

    private func resultText(_ result: RemoteMCPCallResult, text: String) -> some View {
        Text(verbatim:text)
            .font(.footnote).foregroundStyle(result.isError ? .red : .secondary)
            .textSelection(.enabled).privacySensitive()
    }

    private static func preview(_ text: String, search: Bool) -> String {
        var display = text.isEmpty ? "No text returned." : text
        if let object = (try? JSONSerialization.jsonObject(with:Data(text.utf8))) as? [String:Any] {
            let data = object["data"] as? [String:Any]
            let results = (object["results"] ?? data?["results"] ?? object["data"]) as? [[String:Any]]
            if search, let first = results?.first {
                let title = first["title"] as? String
                let snippet = (first["snippet"] ?? first["text"] ?? first["description"]) as? String
                display = [title,snippet].compactMap { $0 }.joined(separator:"\n")
                if display.isEmpty { display = text }
            } else if let pretty = try? JSONSerialization.data(withJSONObject:object,options:[.prettyPrinted,.sortedKeys,.withoutEscapingSlashes]) {
                display = String(decoding:pretty,as:UTF8.self)
            }
        }
        let limit = search ? 900 : 1800
        guard let end = display.index(display.startIndex,offsetBy:limit,limitedBy:display.endIndex), end != display.endIndex else { return display }
        return String(display[..<display.index(before:end)]) + "…"
    }
}

private struct SkydiveMCPSettings: View {
    @Bindable var mcp: SkydiveMCPServer
    @State private var copiedNotice = ""
    @State private var portText = ""
    @State private var passwordInput = ""
    @State private var confirmRotate = false

    var body: some View {
        Form {
            Section {
                Text("Safety notice: Any authorized MCP client on the reachable network can send prompts to control this iPhone, read replies, and capture screen frames. Keep Loopback Only (USB) enabled unless you trust your Wi-Fi / Tailscale network.")
                    .font(.caption).foregroundStyle(.orange)
            }
            Section("Server") {
                Toggle("Enable MCP Server",isOn:$mcp.enabled)
                Toggle("Allow LAN / Wi-Fi connections",isOn:$mcp.allowLAN)
                HStack {
                    Text("Port")
                    Spacer()
                    TextField("47892",text:$portText)
                        .keyboardType(.numberPad)
                        .multilineTextAlignment(.trailing)
                        .frame(width:90)
                        .onSubmit { applyPort() }
                    Button("Apply") { applyPort() }
                        .buttonStyle(.bordered).controlSize(.small)
                }
                HStack {
                    Image(systemName:mcp.running ? "checkmark.circle.fill" : "circle.dashed")
                        .foregroundStyle(mcp.running ? .green : .secondary)
                    Text(mcp.running ? "Listening on \(mcp.endpointURL)" : (mcp.enabled ? "Not listening" : "Disabled"))
                        .font(.subheadline)
                }
                LabeledContent("Endpoint",value:mcp.endpointURL)
                    .font(.footnote.monospaced())
                HStack {
                    LabeledContent("Wi-Fi IP",value:mcp.detectedLANIP ?? "Not connected")
                        .font(.footnote.monospaced())
                    Button {
                        mcp.refreshNetworkInfo()
                    } label: {
                        Image(systemName:"arrow.clockwise")
                    }
                    .buttonStyle(.borderless)
                }
                Button {
                    UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier:mcp.endpointURL]],
                        options:[.localOnly:true,.expirationDate:Date().addingTimeInterval(120)])
                    copiedNotice = "Copied \(mcp.endpointURL)"
                } label: {
                    Label("Copy endpoint URL",systemImage:"link")
                }
                if !mcp.lastError.isEmpty {
                    Text(mcp.lastError).font(.caption).foregroundStyle(.red)
                }
                LabeledContent("Requests handled",value:"\(mcp.requestCount)")
                if !mcp.activePromptSummary.isEmpty {
                    LabeledContent("Active prompt",value:mcp.activePromptSummary)
                }
            }
            Section {
                Toggle("Require password on USB (127.0.0.1)",isOn:$mcp.requireUSBAuth)
                HStack {
                    SecureField("Set custom password",text:$passwordInput)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("Save") {
                        if mcp.setPassword(passwordInput) {
                            passwordInput = ""
                            copiedNotice = "MCP password updated in Keychain."
                        } else {
                            copiedNotice = "Enter a non-empty password first."
                        }
                    }
                    .buttonStyle(.bordered).controlSize(.small)
                }
                LabeledContent("Saved secret",value:mcp.maskedToken).font(.footnote.monospaced())
                Button {
                    UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier:mcp.token]],
                        options:[.localOnly:true,.expirationDate:Date().addingTimeInterval(120)])
                    copiedNotice = "Copied password/token (expires from clipboard in 2 min)."
                } label: {
                    Label("Copy password / token",systemImage:"key")
                }
                Button {
                    UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier:mcp.clientConfigJSON()]],
                        options:[.localOnly:true,.expirationDate:Date().addingTimeInterval(120)])
                    copiedNotice = "Copied Streamable HTTP MCP config JSON."
                } label: {
                    Label("Copy MCP client config JSON",systemImage:"doc.on.doc")
                }
                Button("Generate random password",role:.destructive) { confirmRotate = true }
                if !copiedNotice.isEmpty {
                    Text(copiedNotice).font(.caption).foregroundStyle(.secondary)
                }
            } header: {
                Text("Authentication (USB Direct / Password)")
            } footer: {
                Text("Off = WDA-style plug-and-play over paired USB cable (127.0.0.1 only). Turn on to require your password over USB; LAN / Wi-Fi mode always requires your password.")
            }
            Section("Available MCP Tools") {
                Text("skydive_set_switch · Turn Skydive live switch ON / OFF directly")
                Text("skydive_set_settings · Toggle mic mute & Auto-Sleep idle timeout")
                Text("skydive_send_prompt · Send Chinese/English prompt & wait for replies")
                Text("skydive_status · Inspect live session, phone & keyboard state")
                Text("skydive_start_session / skydive_stop_session · Manage WebRTC session")
                Text("skydive_pause / skydive_resume · Pause or resume streaming")
                Text("skydive_get_replies · Read ReplyInbox history")
                Text("skydive_screenshot · Capture current portrait JPEG")
            }
            .font(.caption)
        }
        .navigationTitle("MCP Server")
        .onAppear {
            portText = "\(mcp.port)"
            mcp.refreshNetworkInfo()
        }
        .confirmationDialog("Rotate MCP Bearer token?",isPresented:$confirmRotate,titleVisibility:.visible) {
            Button("Rotate token",role:.destructive) {
                mcp.rotateToken()
                copiedNotice = "Token rotated. Update your MCP clients."
            }
        } message: {
            Text("Existing MCP clients using the previous token will receive HTTP 401 immediately.")
        }
    }

    private func applyPort() {
        if let parsed = UInt16(portText.trimmingCharacters(in:.whitespaces)), parsed >= 1024 {
            mcp.port = parsed
            copiedNotice = "Port updated to \(parsed)."
        } else {
            portText = "\(mcp.port)"
        }
    }
}
