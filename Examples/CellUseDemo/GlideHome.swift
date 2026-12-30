import CellUse
import CellUseRuntime
import PhoneProbeCore
import SwiftUI
import SkydiveLocalization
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
    @Binding private var language: SkydiveLanguage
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
    @State private var cellularSetup = false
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
    @State private var showingConversations = false
    @State private var confirmNewConversation = false
    @State private var conversationError = false
    @Environment(\.scenePhase) private var phase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var textSize
    @ScaledMetric private var orbSize = 164.0
    private let ink = Color(red:0.09,green:0.16,blue:0.26)
    private let blue = Color(red:0.14,green:0.35,blue:0.88)
    init(language: Binding<SkydiveLanguage>) {
        self._language = language
    }

    private var title: String {
        if reconnect != nil { return String(localized:"Getting ready…", bundle: language.bundle(in: .main), locale: language.locale) }
        if live.connected {
            if let issue = live.issue { return issue.title }
            if live.paused { return String(localized:"Paused", bundle: language.bundle(in: .main), locale: language.locale) }
            if live.quietInput { return String(localized:"No sound detected", bundle: language.bundle(in: .main), locale: language.locale) }
            if let note = live.note {
                switch note.kind {
                case .reply: return String(localized:"Reply", bundle: language.bundle(in: .main), locale: language.locale)
                case .done: return String(localized:"Done", bundle: language.bundle(in: .main), locale: language.locale)
                case .help: return String(localized:"Needs help", bundle: language.bundle(in: .main), locale: language.locale)
                case .progress: return String(localized:"Working", bundle: language.bundle(in: .main), locale: language.locale)
                }
            }
            return live.audioReady ? String(localized:"Listening", bundle: language.bundle(in: .main), locale: language.locale) : String(localized:"Connecting…", bundle: language.bundle(in: .main), locale: language.locale)
        }
        if live.active { return String(localized:"Connecting…", bundle: language.bundle(in: .main), locale: language.locale) }
        if account.busy { return account.code.isEmpty ? String(localized:"Connecting…", bundle: language.bundle(in: .main), locale: language.locale) : String(localized:"Approve on OpenAI", bundle: language.bundle(in: .main), locale: language.locale) }
        if !account.signedIn { return String(localized:"Talk to your iPhone", bundle: language.bundle(in: .main), locale: language.locale) }
        return canStart ? String(localized:"Ready to dive?", bundle: language.bundle(in: .main), locale: language.locale) : String(localized:"Connect this iPhone", bundle: language.bundle(in: .main), locale: language.locale)
    }
    private var subtitle: String {
        if reconnect != nil { return String(localized:"Keep your iPhone upright while Skydive connects.", bundle: language.bundle(in: .main), locale: language.locale) }
        if let issue = live.issue { return issue.hint }
        if live.active { return live.quietInput || live.paused ? live.message : live.note?.text ?? live.message }
        if account.busy {
            if account.code.isEmpty { return String(localized:"Finish signing in with OpenAI.", bundle: language.bundle(in: .main), locale: language.locale) }
            return copied ? String(localized:"Paste the code on OpenAI’s page and approve. Tap Done to return.", bundle: language.bundle(in: .main), locale: language.locale) : String(localized:"Copy the code and open OpenAI in one tap.", bundle: language.bundle(in: .main), locale: language.locale)
        }
        if !account.signedIn { return String(localized:"Use your voice to navigate apps.", bundle: language.bundle(in: .main), locale: language.locale) }
        return canStart ? String(localized:"Starting a session shares your screen and microphone with OpenAI.", bundle: language.bundle(in: .main), locale: language.locale) : String(localized:"Set up screen sharing and touch control.", bundle: language.bundle(in: .main), locale: language.locale)
    }
    private var actionTitle: String {
        if reconnect != nil { return String(localized:"Cancel", bundle: language.bundle(in: .main), locale: language.locale) }
        if live.active { return String(localized:"Stop session", bundle: language.bundle(in: .main), locale: language.locale) }
        if account.busy { return String(localized:"Cancel sign-in", bundle: language.bundle(in: .main), locale: language.locale) }
        if !account.signedIn { return String(localized:"Connect ChatGPT", bundle: language.bundle(in: .main), locale: language.locale) }
        return canStart ? String(localized:"Start session", bundle: language.bundle(in: .main), locale: language.locale) : String(localized:"Set up phone control", bundle: language.bundle(in: .main), locale: language.locale)
    }

    private func handleShortcut() {
        guard phase == .active, SkydiveLaunch.shared.consume() else { return }
        guard !live.active, reconnect == nil, !account.busy, !setup, !cellularSetup, !authorize,
              !share, !inbox.presented, !showingConversations, page == nil else { return }
        if settings {
            settings = false
            problem = String(localized:"Settings closed. Tap Start session when you’re ready.", bundle: language.bundle(in: .main), locale: language.locale)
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

    // The local connection may only be opened while offline. Do not run the normal
    // reconnect path again after the user has restored cellular data.
    private func startPreparedSession() -> Bool {
        guard phase == .active, !live.active, reconnect == nil, !account.busy,
              let identity = account.sessionIdentity, model.readyToStream else { return false }
        memory.syncAccount(identity.contextScopeKey)
        let conversationID = memory.prepareConversation(accountKey:identity.contextScopeKey)
        let meter = Task { await account.usage() }
        guard live.start(model,account,meter:meter,tappedAt:ProcessInfo.processInfo.systemUptime,
                         conversationID:conversationID) else {
            meter.cancel()
            return false
        }
        problem = ""
        return true
    }

    private func startSession() {
        guard reconnect == nil, !live.active, let accountIdentity = account.sessionIdentity else { return }
        problem = ""
        let tap = ProcessInfo.processInfo.systemUptime
        let accountKey = accountIdentity.contextScopeKey
        memory.syncAccount(accountKey)
        let initialConversationID = memory.activeConversationID
        let initialDeviceSessionID = model.deviceSessionID
        reconnect = Task { @MainActor in
            defer { reconnect = nil }
            do {
                guard !Task.isCancelled else { return }
                let meter = Task { await account.usage() }
                do { try await model.restorePhone() }
                catch { meter.cancel(); throw error }
                let acquiredDeviceSession = model.deviceSessionID != nil && model.deviceSessionID != initialDeviceSessionID
                guard !Task.isCancelled, phase == .active, !model.backgrounded,
                      account.sessionIdentity == accountIdentity, !live.active,
                      memory.activeConversationID == initialConversationID else {
                    meter.cancel()
                    if acquiredDeviceSession && !live.active && !model.closing { await model.stop() }
                    return
                }
                let conversationID = memory.prepareConversation(accountKey:accountKey)
                if !live.start(model,account,meter:meter,tappedAt:tap,conversationID:conversationID) {
                    meter.cancel()
                    if acquiredDeviceSession && !model.closing { await model.stop() }
                }
            } catch {
                guard !Task.isCancelled else { return }
                switch error as? GlideReconnectError {
                case .pairing, .choose: setup = true
                case .tunnel: problem = String(localized:"Skydive couldn’t start its local VPN. Check for another active VPN and try again.", bundle: language.bundle(in: .main), locale: language.locale)
                case .network: problem = String(localized:"Check Wi-Fi and Skydive’s Local Network permission, then try again.", bundle: language.bundle(in: .main), locale: language.locale)
                case .busy: problem = String(localized:"Phone control is busy. Try again in a moment.", bundle: language.bundle(in: .main), locale: language.locale)
                default:
                    switch model.lastFailure {
                    case .needsPairing, .corruptPairingRecord, .peerAuthenticationFailed:
                        problem = String(localized:"Skydive couldn’t verify your pairing. Open Settings, then Phone control to pair again.", bundle: language.bundle(in: .main), locale: language.locale)
                    case .developerModeDisabled: problem = String(localized:"Turn on Developer Mode in Settings under Privacy & Security.", bundle: language.bundle(in: .main), locale: language.locale)
                    case .deviceLocked: problem = String(localized:"Unlock this iPhone and try again.", bundle: language.bundle(in: .main), locale: language.locale)
                    default: problem = String(localized:"Check the local VPN. On cellular, choose Start without Wi-Fi.", bundle: .skydive, locale: .skydive)
                    }
                }
            }
        }
    }

    var body: some View {
        GeometryReader { geo in
            let compact = geo.size.height < 690 || textSize >= .xxLarge
            let content = VStack(spacing:0) {
                HStack(spacing:7) { Image("SkydiveMark").resizable().frame(width:23,height:23); Text(String(localized:"Skydive", bundle: language.bundle(in: .main), locale: language.locale)) }.font(.title2.bold()).padding(.top,compact ? 16 : 26)
                    .frame(maxWidth:.infinity)
                    .overlay(alignment:.topLeading) {
                        if account.signedIn {
                            Button { inbox.open() } label: {
                                Image(systemName:"bubble.left.and.text.bubble.right").font(.title3).padding(12)
                            }.accessibilityLabel(String(localized:"Replies", bundle: language.bundle(in: .main), locale: language.locale)).padding(.top,14).disabled(reconnect != nil)
                        }
                    }
                    .overlay(alignment:.topTrailing) {
                        Button { settings = true } label: {
                            Image(systemName:"gearshape").font(.title3)
                                .frame(width:44,height:44)
                                .contentShape(Rectangle())
                        }.accessibilityLabel(String(localized:"Settings", bundle: language.bundle(in: .main), locale: language.locale))
                        .padding(.top,14).disabled(account.busy || reconnect != nil)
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
                if account.signedIn {
                    conversationBar.padding(.top,8)
                }
                if live.note != nil && !live.quietInput {
                    Button(String(localized:"Read full message", bundle: language.bundle(in: .main), locale: language.locale)) {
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
                        Label(String(localized:"Copy code & open OpenAI", bundle: language.bundle(in: .main), locale: language.locale),systemImage:"doc.on.doc")
                    }.buttonStyle(.borderedProminent)
                } else if account.busy {
                    ProgressView().padding(.top,16)
                }
                if live.connected {
                    HStack(spacing:12) {
                        Button {
                            if live.paused { live.resumeFromButton(model) } else { live.pause() }
                        } label: {
                            Label(live.needsUnmute ? String(localized:"Unmute and resume", bundle: language.bundle(in: .main), locale: language.locale) : live.paused ? String(localized:"Resume", bundle: language.bundle(in: .main), locale: language.locale) : String(localized:"Pause", bundle: language.bundle(in: .main), locale: language.locale),systemImage:live.paused ? "play.fill" : "pause.fill")
                                .font(.subheadline.weight(.semibold)).padding(.horizontal,18).frame(minHeight:44)
                                .background(.white.opacity(0.85),in:Capsule())
                        }.buttonStyle(.plain)
                        Button {
                            live.setMicMuted(!live.micMuted)
                        } label: {
                            Label(live.micMuted ? String(localized:"Mic muted", bundle: language.bundle(in: .main), locale: language.locale) : String(localized:"Mute mic", bundle: language.bundle(in: .main), locale: language.locale),systemImage:live.micMuted ? "mic.slash.fill" : "mic.fill")
                                .font(.subheadline.weight(.semibold)).padding(.horizontal,16).frame(minHeight:44)
                                .background((live.micMuted ? Color.orange.opacity(0.18) : Color.white.opacity(0.85)),in:Capsule())
                        }.buttonStyle(.plain)
                    }.padding(.top,18)
                    HStack(spacing:8) {
                        TextField(String(localized:"Send text prompt…", bundle: language.bundle(in: .main), locale: language.locale),text:$typedPrompt)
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
                    Button(String(localized:"Sign in with a code instead", bundle: language.bundle(in: .main), locale: language.locale)) { usingCode = true; authorize = true }
                        .font(.subheadline).padding(.top,16)
                }
                if live.streaming {
                    Label(String(localized:"Sharing screen and microphone with OpenAI", bundle: language.bundle(in: .main), locale: language.locale),systemImage:"dot.radiowaves.left.and.right")
                        .font(.footnote).foregroundStyle(ink.opacity(0.75)).padding(.top,18)
                } else if !live.active && account.signedIn && canStart && reconnect == nil {
                    Button {
                        if mcp.beginLocalSetup() {
                            problem = ""
                            cellularSetup = true
                        } else {
                            problem = String(localized:"Phone control is busy. Try again in a moment.", bundle: language.bundle(in: .main), locale: language.locale)
                        }
                    } label: {
                        Label(String(localized:"Start without Wi-Fi", bundle: .skydive, locale: .skydive),
                              systemImage:"antenna.radiowaves.left.and.right")
                            .font(.subheadline.weight(.medium)).frame(minHeight:44)
                    }.foregroundStyle(blue)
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
        .onChange(of:language) { _,_ in
            problem = ""
            live.refreshLanguagePresentation()
            model.refreshLanguagePresentation()
        }
        .onChange(of:live.note) { _, note in if note == nil { showReply = false } }
        .onChange(of:account.signedIn) { _, signedIn in
            if !signedIn {
                inbox.presented = false
                inbox.clear()
                showingConversations = false
            }
        }
        .onChange(of:account.contextScopeKey) { _, scopeKey in
            if let scopeKey { memory.syncAccount(scopeKey) }
        }
        .onChange(of:memory.activeConversationID) { _,_ in typedPrompt = "" }
        .sheet(isPresented:$showingConversations) {
            SkydiveConversationsSheet(memory:memory,account:account,live:live)
                .environment(\.locale, language.locale)
        }
        .confirmationDialog("Start a new session window?",isPresented:$confirmNewConversation,titleVisibility:.visible) {
            Button("New Session") { createConversation() }
        } message: {
            Text("This will stop the current live session and open a fresh conversation context.")
        }
        .alert("Couldn’t update sessions",isPresented:$conversationError) {
            Button("OK",role:.cancel) {}
        } message: {
            Text("Check Memory & context in Settings and try again.")
        }
        .sheet(isPresented:$inbox.presented) { ReplyHistory(live:live,inbox:inbox) }
        .sheet(isPresented:$showReply) {
            NavigationStack {
                ScrollView {
                    Text(verbatim:live.note?.text ?? "").privacySensitive()
                        .frame(maxWidth:.infinity,alignment:.leading).padding()
                }.navigationTitle(String(localized:"Skydive", bundle: language.bundle(in: .main), locale: language.locale)).navigationBarTitleDisplayMode(.inline)
                    .toolbar { Button(String(localized:"Done", bundle: language.bundle(in: .main), locale: language.locale)) { showReply = false } }
                    .safeAreaInset(edge:.bottom) {
                        Button(String(localized:"Stop session", bundle: language.bundle(in: .main), locale: language.locale),role:.destructive) { live.stop() }.padding()
                    }
            }.presentationDetents([.medium,.large])
        }
        .sheet(isPresented:$settings) {
            SkydiveSettings(model:model,account:account,live:live,mcp:mcp,memory:memory,language:$language)
                .environment(\.locale, language.locale)
                .onDisappear { if !account.signedIn { problem = "" } }
        }
        .sheet(isPresented:$cellularSetup) {
            CellularStart(model:model,mcp:mcp,startLive:startPreparedSession)
                .interactiveDismissDisabled()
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
        .alert(String(localized:"Connect ChatGPT?", bundle: language.bundle(in: .main), locale: language.locale),isPresented:$authorize) {
            Button(String(localized:"Continue", bundle: language.bundle(in: .main), locale: language.locale)) {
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
            Button(String(localized:"Cancel", bundle: language.bundle(in: .main), locale: language.locale),role:.cancel) {}
        } message: {
            Text(String(localized:"Sign in on OpenAI’s page. You may see Codex access. This client is unofficial and saves your sign-in in this iPhone’s Keychain until you sign out. Your screen and microphone stay off during sign-in.", bundle: language.bundle(in: .main), locale: language.locale))
        }
        .alert(String(localized:"Share screen and microphone?", bundle: language.bundle(in: .main), locale: language.locale),isPresented:$share) {
            Button(String(localized:"Start listening", bundle: language.bundle(in: .main), locale: language.locale)) { shareConsent = true; startSession() }
            Button(String(localized:"Cancel", bundle: language.bundle(in: .main), locale: language.locale),role:.cancel) {}
        } message: {
            Text(String(localized:"When you tap Start or run the Start Skydive shortcut, your screen and microphone, including visible notifications, will stream to OpenAI. Sharing continues when you return here until you tap Pause or Stop.", bundle: language.bundle(in: .main), locale: language.locale))
        }
        .task {
            GlideAccount.onSignOut = {
                guard SkydiveMemoryStore.shared.clearAllConversations() else {
                    throw GlideError(String(localized:"Couldn’t clear recent context. Unlock your iPhone and try again.", bundle: .skydive, locale: .skydive))
                }
                try SkydiveMCPClientStore.shared.handleSignOut()
            }
            memory.syncAccount(account.contextScopeKey)
            mcp.attach(model:model,account:account,live:live)
        }
        .onChange(of:SkydiveLaunch.shared.pending,initial:true) { _,_ in handleShortcut() }
        .onChange(of:phase) { _, phase in
            if phase == .background { reconnect?.cancel(); live.background(true) }
            if phase == .active { account.restoreIfNeeded(); memory.syncAccount(account.contextScopeKey); live.background(false) }
            model.sceneChanged(isBackground:phase == .background, streamingAudio:live.streaming || mcp.directControlActive)
            if phase == .active { handleShortcut() }
        }
    }

    private var conversationBar: some View {
        let conversation = memory.canAccessRecentTurns(forAccount:account.contextScopeKey) ? memory.activeConversation : nil
        let title = conversation.map { SkydiveMemoryFormatter.displayTitle(for:$0) } ?? ""
        let count = conversation?.turns.count ?? 0
        return HStack(spacing:8) {
            Button {
                showingConversations = true
            } label: {
                HStack(spacing:7) {
                    Image(systemName:"bubble.left.and.bubble.right")
                    if title.isEmpty { Text("New Session") }
                    else { Text(verbatim:title).lineLimit(1).privacySensitive() }
                    if count > 0 {
                        Text("· \(count)").monospacedDigit().foregroundStyle(.secondary)
                    }
                    Image(systemName:"chevron.up.chevron.down").font(.caption2)
                }
                .padding(.horizontal,12).frame(minHeight:44)
                .background(.white.opacity(0.85),in:Capsule())
            }
            .accessibilityHint("Manage sessions")
            Button {
                if live.active { confirmNewConversation = true }
                else { createConversation() }
            } label: {
                Label("New",systemImage:"square.and.pencil")
                    .padding(.horizontal,12).frame(minHeight:44)
                    .background(blue.opacity(0.10),in:Capsule())
            }
            .accessibilityLabel("New Session")
        }
        .font(.footnote.weight(.semibold))
        .buttonStyle(.plain)
        .foregroundStyle(blue)
        .disabled(reconnect != nil)
    }

    private func createConversation() {
        guard account.signedIn, reconnect == nil else { return }
        let accountKey = account.contextScopeKey
        memory.syncAccount(accountKey)
        guard memory.createNewConversation(accountKey:accountKey) != nil else {
            conversationError = true
            return
        }
        live.stop()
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
    let mcp: SkydiveMCPServer
    let memory: SkydiveMemoryStore
    @State private var remoteMCP = SkydiveMCPClientStore.shared
    @Environment(\.dismiss) private var dismiss
    @Binding var language: SkydiveLanguage
    @AppStorage("skydive.shareConsent.v2") private var consent = true
    @AppStorage("launch.disabled") private var launchDisabled = false
    @AppStorage("launch.alarmRoutine") private var alarmRoutine = true
    @AppStorage(GlideLive.idleSleepDefaultsKey) private var idleSleepSeconds = IdleSleepPolicy.defaultTimeoutSeconds
    @State private var checkingPhone = false
    @State private var screenCheck = ""
    @State private var confirmSignOut = false

    private func runPhoneCheck() async {
        defer { checkingPhone = false }
        screenCheck = String(localized:"Checking screen capture…", bundle: language.bundle(in: .main), locale: language.locale)
        do {
            try await model.restorePhone()
            try Task.checkCancellation()
            screenCheck = String(localized:"Screen capture is working.", bundle: language.bundle(in: .main), locale: language.locale)
        } catch {
            screenCheck = String(localized:"Couldn’t connect. Check Phone control and try again.", bundle: language.bundle(in: .main), locale: language.locale)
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
                if live.streaming {
                    Section {
                        Label(
                            live.micMuted
                                ? String(localized:"Sharing screen with OpenAI", bundle: language.bundle(in: .main), locale: language.locale)
                                : String(localized:"Sharing screen and microphone with OpenAI", bundle: language.bundle(in: .main), locale: language.locale),
                            systemImage:live.micMuted ? "rectangle.inset.filled.and.person.filled" : "dot.radiowaves.left.and.right"
                        )
                    }
                }
                Section {
                    NavigationLink {
                        LanguageSettings(language: $language)
                            .environment(\.locale, language.locale)
                    } label: {
                        LabeledContent {
                            Text(verbatim: LanguageSettings.name(for: language, in: language))
                        } label: {
                            Label(String(localized: "Language", bundle: language.bundle(in: .main), locale: language.locale), systemImage: "globe")
                        }
                    }
                    .disabled(checkingPhone)
                } footer: {
                    Text(String(localized:"System permission prompts and Siri may use your iPhone’s language.", bundle: language.bundle(in: .main), locale: language.locale))
                }
                Section {
                    Button { destination = .phone } label: {
                        Label(String(localized:"Phone control", bundle: language.bundle(in: .main), locale: language.locale),systemImage:"iphone")
                    }.disabled(live.active)
                    NavigationLink { SkydiveKeyboardSetup(sessionActive:live.active) } label: {
                        Label(String(localized:"Skydive Keyboard", bundle: language.bundle(in: .main), locale: language.locale),systemImage:"keyboard")
                    }
                    NavigationLink { SkydiveMemorySettings(memory:memory,account:account,live:live) } label: {
                        HStack {
                            Label(String(localized:"Memory & context", bundle: language.bundle(in: .main), locale: language.locale),systemImage:"brain")
                            Spacer()
                            Text(memory.hasActiveMemory(forAccount:account.contextScopeKey) ? String(localized:"Active", bundle: language.bundle(in: .main), locale: language.locale) : (memory.continuityEnabled ? String(localized:"On", bundle: language.bundle(in: .main), locale: language.locale) : String(localized:"Off", bundle: language.bundle(in: .main), locale: language.locale)))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    NavigationLink { SkydiveMCPSettings(mcp:mcp) } label: {
                        HStack {
                            Label(String(localized:"MCP Server", bundle: language.bundle(in: .main), locale: language.locale),systemImage:"network.badge.shield.half.filled")
                            Spacer()
                            Text(mcp.running ? String(localized:"Running", bundle: language.bundle(in: .main), locale: language.locale) : (mcp.enabled ? String(localized:"Error", bundle: language.bundle(in: .main), locale: language.locale) : String(localized:"Off", bundle: language.bundle(in: .main), locale: language.locale)))
                                .font(.caption).foregroundStyle(mcp.running ? .green : .secondary)
                        }
                    }
                    NavigationLink { RemoteMCPSettingsView(store:remoteMCP) } label: {
                        HStack {
                            Label(String(localized:"EveryInfra / MCP", bundle: language.bundle(in: .main), locale: language.locale),systemImage:"network")
                            Spacer()
                            Group {
                                if remoteMCP.enabled {
                                    if remoteMCP.hasAPIKey {
                                        Text(String(localized:"On · \(remoteMCP.availableTools.count) tools", bundle: language.bundle(in: .main), locale: language.locale))
                                    } else {
                                        Text(String(localized:"Needs key", bundle: language.bundle(in: .main), locale: language.locale))
                                    }
                                } else {
                                    Text(String(localized:"Off", bundle: language.bundle(in: .main), locale: language.locale))
                                }
                            }.font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    NavigationLink {
                        Form {
                            Section(String(localized:"Set up the Action Button", bundle: language.bundle(in: .main), locale: language.locale)) {
                                Text(String(localized:"1. Open iPhone Settings and choose Action Button.", bundle: language.bundle(in: .main), locale: language.locale))
                                Text(String(localized:"2. Swipe to Shortcut, then tap Choose a Shortcut.", bundle: language.bundle(in: .main), locale: language.locale))
                                Text(String(localized:"3. Search for Start Skydive and select it.", bundle: language.bundle(in: .main), locale: language.locale))
                            }
                            Section {
                                Text(String(localized:"Press and hold the Action Button to open Skydive. Unlock your iPhone if asked.", bundle: language.bundle(in: .main), locale: language.locale))
                                Text(String(localized:"Once set up, this starts sharing your screen and microphone with OpenAI. Your sharing confirmation setting still applies.", bundle: language.bundle(in: .main), locale: language.locale))
                            }
                        }.navigationTitle(String(localized:"Action Button", bundle: language.bundle(in: .main), locale: language.locale))
                    } label: {
                        Label(String(localized:"Action Button", bundle: language.bundle(in: .main), locale: language.locale),systemImage:"button.vertical.left.press")
                    }
                    NavigationLink { MicrophoneCheck() } label: {
                        Label(String(localized:"Test microphone", bundle: language.bundle(in: .main), locale: language.locale),systemImage:"mic")
                    }.disabled(live.active)
                    Button { destination = .usage } label: {
                        Label(String(localized:"Usage & history", bundle: language.bundle(in: .main), locale: language.locale),systemImage:"chart.bar")
                    }
                } footer: {
                    if live.active {
                        Text(String(localized:"Stop the session to use phone control, run device tests, or sign out.", bundle: language.bundle(in: .main), locale: language.locale))
                    }
                }
                Section {
                    Picker(String(localized:"Idle timeout", bundle: language.bundle(in: .main), locale: language.locale),selection:$idleSleepSeconds) {
                        Text(String(localized:"Off", bundle: language.bundle(in: .main), locale: language.locale)).tag(0.0)
                        Text(String(localized:"3 minutes", bundle: language.bundle(in: .main), locale: language.locale)).tag(180.0)
                        Text(String(localized:"5 minutes (Default)", bundle: language.bundle(in: .main), locale: language.locale)).tag(300.0)
                        Text(String(localized:"10 minutes", bundle: language.bundle(in: .main), locale: language.locale)).tag(600.0)
                        Text(String(localized:"15 minutes", bundle: language.bundle(in: .main), locale: language.locale)).tag(900.0)
                        Text(String(localized:"30 minutes", bundle: language.bundle(in: .main), locale: language.locale)).tag(1800.0)
                    }
                    .onChange(of:idleSleepSeconds) { _, newValue in
                        live.idleSleepSeconds = newValue
                    }
                } header: {
                    Text(String(localized:"Auto-Sleep", bundle: language.bundle(in: .main), locale: language.locale))
                } footer: {
                    Text(String(localized:"Automatically stops the live session, microphone, and phone control when there is no voice, MCP, or keyboard input for the chosen time. If MCP Server is enabled, a new MCP prompt wakes it again.", bundle: language.bundle(in: .main), locale: language.locale))
                }
                Section {
                    Toggle(String(localized:"Open apps directly", bundle: language.bundle(in: .main), locale: language.locale),isOn:Binding(get:{ !launchDisabled },set:{ launchDisabled = !$0 }))
                    if !launchDisabled { Toggle(String(localized:"Use my alarm shortcut", bundle: language.bundle(in: .main), locale: language.locale),isOn:$alarmRoutine) }
                } footer: {
                    if alarmRoutine && !launchDisabled {
                        Text(String(localized:"Say “Run my alarm shortcut” to run your saved Skydive Alarms shortcut once per session. Only enable this if you trust its actions.", bundle: language.bundle(in: .main), locale: language.locale))
                    } else if !launchDisabled {
                        Text(String(localized:"Any installed app (by alias or bundle ID), Shortcuts and URLs can open directly without Search.", bundle: language.bundle(in: .main), locale: language.locale))
                    }
                }
                ReplyPreferences()
                Section {
                    Button { checkingPhone = true } label: {
                        HStack {
                            Label(String(localized:"Test phone control", bundle: language.bundle(in: .main), locale: language.locale),systemImage:"checkmark.circle")
                            Spacer()
                            if checkingPhone { ProgressView() }
                        }
                    }.disabled(live.active)
                    if !screenCheck.isEmpty {
                        Label(screenCheck,systemImage:"iphone").font(.subheadline)
                    }
                } footer: {
                    Text(String(localized:"Tests screen capture on this iPhone using the local VPN. No ChatGPT session starts.", bundle: language.bundle(in: .main), locale: language.locale))
                }
                if account.signedIn {
                    if consent {
                        Section {
                            Button(String(localized:"Ask before sharing next time", bundle: language.bundle(in: .main), locale: language.locale)) { consent = false }
                        } footer: {
                            Text(String(localized:"Start session shares your screen and microphone with OpenAI until you pause or stop.", bundle: language.bundle(in: .main), locale: language.locale))
                        }
                    }
                    Section {
                        Button(String(localized:"Sign out", bundle: language.bundle(in: .main), locale: language.locale),role:.destructive) { confirmSignOut = true }
                            .disabled(live.active)
                    }
                }
                Section {
                    let version = Bundle.main.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String ?? "—"
                    let build = Bundle.main.object(forInfoDictionaryKey:"CFBundleVersion") as? String ?? "—"
                    LabeledContent(String(localized:"Skydive", bundle: language.bundle(in: .main), locale: language.locale),value:String(localized:"\(version) (build \(build))", bundle: language.bundle(in: .main), locale: language.locale))
                } footer: {
                    Text(String(localized:"An unofficial client for personal use.", bundle: language.bundle(in: .main), locale: language.locale))
                }
            }
            .disabled(checkingPhone)
            .interactiveDismissDisabled(checkingPhone)
            .onChange(of:language) { _,_ in screenCheck = "" }
            .task(id:checkingPhone) { if checkingPhone { await runPhoneCheck() } }
            .navigationTitle(String(localized:"Settings", bundle: language.bundle(in: .main), locale: language.locale))
            .toolbar { Button(String(localized:"Done", bundle: language.bundle(in: .main), locale: language.locale)) { dismiss() }.disabled(checkingPhone) }
            .sheet(item:$destination) { item in
                switch item {
                case .phone: NavigationStack { PhoneSetup(model:model) }
                case .usage: RunDetails(diagnostics:live.diagnostics,account:account,sessionActive:live.active)
                }
            }
            .confirmationDialog(String(localized:"Sign out of Skydive?", bundle: language.bundle(in: .main), locale: language.locale),isPresented:$confirmSignOut,titleVisibility:.visible) {
                Button(String(localized:"Sign out", bundle: language.bundle(in: .main), locale: language.locale),role:.destructive) {
                    do {
                        try account.logout()
                        live.stop()
                        consent = false
                        dismiss()
                    } catch {
                        logoutErrorMessage = (error as? GlideError)?.message ?? String(localized:"Unlock your iPhone and try again.", bundle: language.bundle(in: .main), locale: language.locale)
                        logoutError = true
                    }
                }
            } message: {
                Text(String(localized:"Recent context and the saved remote MCP key will be cleared. Long-term preferences will stay on this iPhone.", bundle: language.bundle(in: .main), locale: language.locale))
            }
            .alert(String(localized:"Couldn’t sign out", bundle: language.bundle(in: .main), locale: language.locale),isPresented:$logoutError) {
                Button(String(localized:"OK", bundle: language.bundle(in: .main), locale: language.locale),role:.cancel) {}
            } message: { Text(logoutErrorMessage) }
        }
        .multilineTextAlignment(.leading)
    }
}

private struct SkydiveConversationsSheet: View {
    private enum Change {
        case create, select(UUID), delete(UUID)
    }

    let memory: SkydiveMemoryStore
    let account: GlideAccount
    let live: GlideLive
    @Environment(\.dismiss) private var dismiss
    @State private var change: Change?
    @State private var confirmChange = false
    @State private var renaming: UUID?
    @State private var titleDraft = ""
    @State private var showRename = false
    @State private var updateFailed = false

    private var conversations: [SkydiveConversation] {
        guard account.signedIn else { return [] }
        return memory.visibleConversations(forAccount:account.contextScopeKey).sorted { $0.updatedAt > $1.updatedAt }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if conversations.isEmpty {
                        Text("No sessions yet").foregroundStyle(.secondary)
                    }
                    ForEach(conversations) { conversation in
                        Button { request(.select(conversation.id)) } label: {
                            row(conversation)
                        }
                        .buttonStyle(.plain)
                        .swipeActions(allowsFullSwipe:false) {
                            Button(role:.destructive) { request(.delete(conversation.id)) } label: {
                                Label("Delete",systemImage:"trash")
                            }
                            Button { beginRename(conversation) } label: {
                                Label("Rename",systemImage:"pencil")
                            }.tint(.blue)
                        }
                        .contextMenu {
                            Button { beginRename(conversation) } label: { Label("Rename",systemImage:"pencil") }
                            Button(role:.destructive) { request(.delete(conversation.id)) } label: {
                                Label("Delete",systemImage:"trash")
                            }
                        }
                    }
                } footer: {
                    Text("Long-term preferences in Settings → Memory & context are shared across all session windows. Each window keeps its own recent conversation history.")
                }
            }
            .navigationTitle("Sessions")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.cancellationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement:.primaryAction) {
                    Button { request(.create) } label: { Label("New Session",systemImage:"plus") }
                        .labelStyle(.iconOnly)
                        .disabled(!account.signedIn)
                }
            }
            .confirmationDialog(changeTitle,isPresented:$confirmChange,titleVisibility:.visible) {
                switch change {
                case .create:
                    Button("New Session") { apply(.create) }
                case .select(let id):
                    Button("Switch") { apply(.select(id)) }
                case .delete(let id):
                    Button("Delete",role:.destructive) { apply(.delete(id)) }
                case nil:
                    EmptyView()
                }
            } message: {
                switch change {
                case .create:
                    Text("This will stop the current live session and open a fresh conversation context.")
                case .select:
                    Text("This will stop the current live session and switch to the selected conversation.")
                case .delete(let id):
                    if live.active && id == memory.activeConversationID {
                        Text("This will stop the current live session and permanently delete this conversation’s history.")
                    } else {
                        Text("This permanently deletes this conversation’s history.")
                    }
                case nil:
                    EmptyView()
                }
            }
            .alert("Rename Session",isPresented:$showRename) {
                TextField("Session name",text:$titleDraft)
                Button("Cancel",role:.cancel) {}
                Button("Save") {
                    guard account.signedIn, let renaming else { return }
                    updateFailed = !memory.renameConversation(renaming,title:titleDraft,accountKey:account.contextScopeKey)
                }
            }
            .alert("Couldn’t update sessions",isPresented:$updateFailed) {
                Button("OK",role:.cancel) {}
            } message: {
                Text("Check Memory & context in Settings and try again.")
            }
            .task { memory.syncAccount(account.contextScopeKey) }
            .onChange(of:account.signedIn) { _, signedIn in if !signedIn { dismiss() } }
        }
    }

    private var changeTitle: LocalizedStringKey {
        switch change {
        case .create: "Start a new session window?"
        case .select: "Switch session windows?"
        case .delete: "Delete this session window?"
        case nil: ""
        }
    }

    private func row(_ conversation: SkydiveConversation) -> some View {
        let title = SkydiveMemoryFormatter.displayTitle(for:conversation,maxChars:SkydiveMemoryFormatter.maxConversationTitleChars)
        let selected = conversation.id == memory.activeConversationID
        let preview = conversation.turns.last?.text.split(whereSeparator:\.isWhitespace).joined(separator:" ")
        return HStack(spacing:12) {
            Image(systemName:selected ? "checkmark.circle.fill" : "bubble.left.and.bubble.right")
                .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                .frame(width:22)
                .accessibilityHidden(true)
            VStack(alignment:.leading,spacing:4) {
                if title.isEmpty { Text("New Session").font(.headline) }
                else { Text(verbatim:title).font(.headline).lineLimit(1).privacySensitive() }
                if let preview, !preview.isEmpty {
                    Text(verbatim:preview).lineLimit(1).privacySensitive()
                }
                HStack {
                    Text("\(conversation.turns.count) turns")
                    Text(conversation.updatedAt,style:.relative)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            .frame(maxWidth:.infinity,alignment:.leading)
            .foregroundStyle(.primary)
        }
        .padding(.vertical,4)
        .contentShape(Rectangle())
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func beginRename(_ conversation: SkydiveConversation) {
        renaming = conversation.id
        titleDraft = conversation.title
        showRename = true
    }

    private func request(_ requested: Change) {
        switch requested {
        case .select(let id) where id == memory.activeConversationID:
            dismiss()
        case .delete:
            change = requested
            confirmChange = true
        default:
            if live.active {
                change = requested
                confirmChange = true
            } else {
                apply(requested)
            }
        }
    }

    private func apply(_ requested: Change) {
        guard account.signedIn else { return }
        let accountKey = account.contextScopeKey
        switch requested {
        case .create:
            guard memory.createNewConversation(accountKey:accountKey) != nil else { updateFailed = true; return }
            live.stop()
            dismiss()
        case .select(let id):
            guard memory.selectConversation(id,accountKey:accountKey) else { updateFailed = true; return }
            live.stop()
            dismiss()
        case .delete(let id):
            let wasActive = memory.activeConversationID == id
            guard memory.deleteConversation(id,accountKey:accountKey) else { updateFailed = true; return }
            if wasActive { live.stop() }
        }
    }
}

private struct SkydiveMemorySettings: View {
    let memory: SkydiveMemoryStore
    let account: GlideAccount
    let live: GlideLive
    private var accountKey: String? { account.contextScopeKey }
    @State private var showingConversations = false
    @State private var instructionsDraft: String
    @State private var quickNote = ""
    @State private var confirmClearRecent = false
    @State private var pendingClearConversationID: UUID?
    @State private var confirmClearPreferences = false
    @State private var confirmResetStorage = false
    @FocusState private var editorFocused: Bool

    init(memory: SkydiveMemoryStore, account: GlideAccount, live: GlideLive) {
        self.memory = memory
        self.account = account
        self.live = live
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
                            Text(turn.role == .user ? String(localized:"User", bundle: .skydive, locale: .skydive) : String(localized:"Assistant", bundle: .skydive, locale: .skydive))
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
                    Button("Clear recent context",role:.destructive) {
                        pendingClearConversationID = memory.activeConversationID
                        confirmClearRecent = true
                    }
                }
                if account.signedIn {
                    Button { showingConversations = true } label: {
                        Label("Manage sessions",systemImage:"bubble.left.and.bubble.right")
                    }
                }
            } header: {
                Text("Session continuity")
            } footer: {
                Text("When enabled, Skydive saves prompts and replies in the current session window and shares only that window’s history with OpenAI when you start a live session. Turning it off pauses recording and sharing without deleting saved turns.")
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
        .sheet(isPresented:$showingConversations) {
            SkydiveConversationsSheet(memory:memory,account:account,live:live)
        }
        .onChange(of:memory.activeConversationID) { _,_ in
            confirmClearRecent = false
            pendingClearConversationID = nil
        }
        .confirmationDialog("Clear recent context?",isPresented:$confirmClearRecent,titleVisibility:.visible) {
            Button("Clear recent context",role:.destructive) {
                if let id = pendingClearConversationID {
                    memory.clearRecentContext(conversationID:id,accountKey:accountKey)
                }
                pendingClearConversationID = nil
            }
            Button("Cancel",role:.cancel) { pendingClearConversationID = nil }
        } message: {
            Text("This clears only the current session window’s saved conversation history.")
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

private struct LanguageSettings: View {
    @Binding var language: SkydiveLanguage

    static func name(for option: SkydiveLanguage, in selected: SkydiveLanguage) -> String {
        switch option {
        case .system:
            String(localized: "Follow System", bundle: selected.bundle(in: .main), locale: selected.locale)
        case .simplifiedChinese: "简体中文"
        case .english: "English"
        }
    }

    var body: some View {
        Form {
            ForEach(SkydiveLanguage.allCases, id: \.self) { option in
                Button {
                    language = option
                } label: {
                    HStack {
                        Text(verbatim: Self.name(for: option, in: language))
                            .foregroundStyle(.primary)
                        Spacer()
                        if option == language {
                            Image(systemName: "checkmark").foregroundStyle(.tint)
                                .accessibilityHidden(true)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .accessibilityAddTraits(option == language ? .isSelected : [])
            }
        }
        .navigationTitle(String(localized: "Language", bundle: language.bundle(in: .main), locale: language.locale))
    }
}

private struct RunDetails: View {
    let diagnostics: GlideDiagnostics
    let account: GlideAccount
    let sessionActive: Bool
    @State private var usage: AccountUsage?
    @State private var loading = true
    @State private var measuring = true
    @State private var history: [GlideReport] = []
    @State private var selected = 0
    @State private var confirmDelete = false

    private func label(_ index: Int) -> String {
        let stamp = history[index].startedAt?.formatted(.dateTime.year().month(.abbreviated).day().hour().minute().second().locale(.skydive)) ?? String(localized:"Earlier run", bundle: .skydive, locale: .skydive)
        return index == 0 ? String(localized:"Latest · \(stamp)", bundle: .skydive, locale: .skydive) : stamp
    }
    @Environment(\.dismiss) private var dismiss
    @State private var failed = false

    var body: some View {
        NavigationStack {
            List {
                if account.signedIn || !account.lastUsageError.isEmpty {
                    Section(String(localized:"Account usage", bundle: .skydive, locale: .skydive)) {
                        if let usage {
                            ForEach(usage.windows.indices,id:\.self) { i in
                                let window = usage.windows[i]
                                VStack(alignment:.leading,spacing:5) {
                                    LabeledContent(window.label,value:String(localized:"\(window.remaining) left", bundle: .skydive, locale: .skydive))
                                    ProgressView(value:100-window.used_percent,total:100)
                                    Text(String(localized:"Resets \(Date(timeIntervalSince1970:Double(window.reset_at)).formatted(.dateTime.year().month(.abbreviated).day().hour().minute().locale(.skydive)))", bundle: .skydive, locale: .skydive))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        } else if loading { ProgressView() }
                        else {
                            VStack(alignment:.leading,spacing:5) {
                                Text(String(localized:"Account limits unavailable. Pull down to retry.", bundle: .skydive, locale: .skydive))
                                if !account.lastUsageError.isEmpty {
                                    Text(verbatim:account.lastUsageError).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
                if history.indices.contains(selected) {
                    let run = history[selected]
                    Section(String(localized:"Session history", bundle: .skydive, locale: .skydive)) {
                        Picker(String(localized:"Run", bundle: .skydive, locale: .skydive),selection:$selected) {
                            ForEach(history.indices,id:\.self) { i in Text(label(i)).tag(i) }
                        }.pickerStyle(.navigationLink)
                        if let build = run.build { LabeledContent(String(localized:"Build", bundle: .skydive, locale: .skydive),value:build) }
                        LabeledContent(String(localized:"Actions delivered", bundle: .skydive, locale: .skydive),value:String(run.accepted))
                        LabeledContent(String(localized:"Commands declined", bundle: .skydive, locale: .skydive),value:String(run.declined))
                        let helps = run.actions.filter { $0.notice == .help }
                        if let last = helps.last {
                            let resumed = run.actions.contains { $0.atMs > last.atMs && $0.result == .accepted }
                            LabeledContent(String(localized:"Help shown", bundle: .skydive, locale: .skydive),value:String(helps.count))
                            LabeledContent(String(localized:"Input after last Help", bundle: .skydive, locale: .skydive),value:resumed ? String(localized:"Yes", bundle: .skydive, locale: .skydive) : String(localized:"None", bundle: .skydive, locale: .skydive))
                        }
                        if let last = run.performance?.lastInputMs {
                            LabeledContent(String(localized:"Time after last input", bundle: .skydive, locale: .skydive),value:String(format:String(localized:"%.1f s", bundle: .skydive, locale: .skydive),Double(max(0,run.durationMs-last))/1000))
                        }
                        if let timeouts = run.performance?.navigationTimeouts {
                            LabeledContent(String(localized:"Screen update timeouts", bundle: .skydive, locale: .skydive),value:String(timeouts))
                        }
                    }

                    Section {
                        LabeledContent(String(localized:"Time sharing", bundle: .skydive, locale: .skydive),value:String(localized:"\(run.sharingMs/1000) s", bundle: .skydive, locale: .skydive))
                        if let changes = run.usageChange, !changes.isEmpty {
                            ForEach(changes.indices,id:\.self) { i in
                                let change = changes[i]
                                let label = change.seconds == 604800 ? String(localized:"Weekly", bundle: .skydive, locale: .skydive) : String(localized:"\(change.seconds/3600) hour", bundle: .skydive, locale: .skydive)
                                LabeledContent(label,value:change.points == 0 ? String(localized:"No visible change", bundle: .skydive, locale: .skydive) : String(format:String(localized:"%.2f%% used", bundle: .skydive, locale: .skydive),change.points))
                            }
                        } else if measuring && selected == 0 { Text(String(localized:"Checking account change…", bundle: .skydive, locale: .skydive)).foregroundStyle(.secondary) }
                        else { Text(String(localized:"No comparable usage readings yet.", bundle: .skydive, locale: .skydive)).foregroundStyle(.secondary) }
                    } header: { Text(String(localized:"Estimated usage", bundle: .skydive, locale: .skydive)) }
                    footer: { Text(String(localized:"Based on account changes during the run. Other sessions, rounding and delayed updates can affect this estimate.", bundle: .skydive, locale: .skydive)) }

                    if let perf = run.performance {
                        Section {
                            if let span = perf.inputSpanMs {
                                LabeledContent(String(localized:"First to last input", bundle: .skydive, locale: .skydive),value:String(format:String(localized:"%.2f s", bundle: .skydive, locale: .skydive),Double(span)/1000))
                            }
                            if let frames = perf.navigationFrames, frames > 0 {
                                LabeledContent(String(localized:"Screen update after navigation", bundle: .skydive, locale: .skydive),value:String(localized:"\((perf.navigationDelayMs ?? 0)/frames) ms avg", bundle: .skydive, locale: .skydive))
                            }
                            if let packets = perf.audioPackets {
                                LabeledContent(String(localized:"Audio packets sent", bundle: .skydive, locale: .skydive),value:String(packets))
                                LabeledContent(String(localized:"Video packets sent", bundle: .skydive, locale: .skydive),value:String(perf.videoPackets ?? 0))
                                if let signal = perf.signalDetected {
                                    LabeledContent(String(localized:"WebRTC signal", bundle: .skydive, locale: .skydive),value:signal ? String(localized:"Detected", bundle: .skydive, locale: .skydive) : String(localized:"Silent", bundle: .skydive, locale: .skydive))
                                }
                                if let signal = perf.microphoneSignal {
                                    LabeledContent(String(localized:"Microphone signal", bundle: .skydive, locale: .skydive),value:signal ? String(localized:"Detected", bundle: .skydive, locale: .skydive) : String(localized:"Silent", bundle: .skydive, locale: .skydive))
                                }
                                if let count = perf.audioRestarts {
                                    LabeledContent(String(localized:"Microphone retries", bundle: .skydive, locale: .skydive),value:String(count))
                                }
                            }
                            if let taps = perf.tapFrames, taps > 0 {
                                LabeledContent(String(localized:"Screen update after tap", bundle: .skydive, locale: .skydive),value:String(localized:"\((perf.tapDelayMs ?? 0)/taps) ms avg", bundle: .skydive, locale: .skydive))
                            }
                            if let moving = perf.movingFrames {
                                LabeledContent(String(localized:"Moving frames held back", bundle: .skydive, locale: .skydive),value:String(moving))
                            }
                            if let hits = perf.settleLimitHits {
                                LabeledContent(String(localized:"Scroll waits reaching 2 seconds", bundle: .skydive, locale: .skydive),value:String(hits))
                            }
                            LabeledContent(String(localized:"Stale commands blocked", bundle: .skydive, locale: .skydive),value:String(run.actions.filter { $0.result == .oldView }.count))
                            LabeledContent(String(localized:"Command batches", bundle: .skydive, locale: .skydive),value:String(perf.batches))
                            LabeledContent(String(localized:"Waiting for frames", bundle: .skydive, locale: .skydive),value:String(localized:"\(perf.frameWaitMs) ms", bundle: .skydive, locale: .skydive))
                            LabeledContent(String(localized:"Wait commands", bundle: .skydive, locale: .skydive),value:String(format:String(localized:"%.2f s", bundle: .skydive, locale: .skydive),Double(perf.sleepMs)/1000))
                            LabeledContent(String(localized:"Average frame processing", bundle: .skydive, locale: .skydive),value:String(localized:"\(perf.renderMs/max(1,perf.rendered)) ms", bundle: .skydive, locale: .skydive))
                            LabeledContent(String(localized:"Duplicate frames skipped", bundle: .skydive, locale: .skydive),value:String(perf.skipped))
                        } header: { Text(String(localized:"Performance", bundle: .skydive, locale: .skydive)) }
                        footer: { Text(String(localized:"Frame processing includes resizing and duplicate checks. Input timing excludes startup and the final voice reply.", bundle: .skydive, locale: .skydive)) }
                    }
                    Section(String(localized:"Session", bundle: .skydive, locale: .skydive)) {
                        LabeledContent(String(localized:"End reason", bundle: .skydive, locale: .skydive),value:run.end.map { PanelLocalization.display($0.rawValue) } ?? String(localized:"Incomplete report", bundle: .skydive, locale: .skydive))
                        if let status = run.httpStatus { LabeledContent(String(localized:"HTTP status", bundle: .skydive, locale: .skydive),value:String(status)) }
                        if let detail = run.failureDetail, !detail.isEmpty {
                            LabeledContent(String(localized:"Failure detail", bundle: .skydive, locale: .skydive),value:detail)
                        }
                        if let code = run.serviceCode {
                            LabeledContent(String(localized:"Service error", bundle: .skydive, locale: .skydive),value:code)
                            if let matched = run.errorReferencesLastReply {
                                LabeledContent(String(localized:"Error references last reply", bundle: .skydive, locale: .skydive),value:matched ? String(localized:"Yes", bundle: .skydive, locale: .skydive) : String(localized:"No", bundle: .skydive, locale: .skydive))
                            }
                            if let ms = run.errorAfterReplyMs {
                                LabeledContent(ms < 0 ? String(localized:"Error before reply", bundle: .skydive, locale: .skydive) : String(localized:"Error after reply", bundle: .skydive, locale: .skydive),value:String(localized:"\(abs(ms)) ms", bundle: .skydive, locale: .skydive))
                            }
                            if let ms = run.errorQueueMs { LabeledContent(String(localized:"Error queued", bundle: .skydive, locale: .skydive),value:String(localized:"\(ms) ms", bundle: .skydive, locale: .skydive)) }
                        }
                        LabeledContent(String(localized:"Duration", bundle: .skydive, locale: .skydive),value:String(localized:"\(run.durationMs/1000) s", bundle: .skydive, locale: .skydive))
                        if let ms = run.phoneSetupMs { LabeledContent(String(localized:"Phone setup time", bundle: .skydive, locale: .skydive),value:String(localized:"\(ms) ms", bundle: .skydive, locale: .skydive)) }
                        if let ms = run.firstSoundMs { LabeledContent(String(localized:"Start to first sound", bundle: .skydive, locale: .skydive),value:String(localized:"\(ms) ms", bundle: .skydive, locale: .skydive)) }
                        if let ms = run.connectionMs { LabeledContent(String(localized:"Live connection", bundle: .skydive, locale: .skydive),value:String(localized:"\(ms) ms", bundle: .skydive, locale: .skydive)) }
                        LabeledContent(String(localized:"Audio interruptions", bundle: .skydive, locale: .skydive),value:String(run.interruptions))
                        LabeledContent(String(localized:"Screen frames per second", bundle: .skydive, locale: .skydive),value:String(format:"%.1f",run.fps))
                        LabeledContent(String(localized:"Average frame age", bundle: .skydive, locale: .skydive),value:String(localized:"\(run.meanFrameAgeMs) ms", bundle: .skydive, locale: .skydive))
                        LabeledContent(String(localized:"Control stalls", bundle: .skydive, locale: .skydive),value:String(run.stalls))
                    }
                    Section(String(localized:"Timeline · newest first", bundle: .skydive, locale: .skydive)) {
                        if run.omitted > 0 { Text(String(localized:"\(run.omitted) earlier events omitted", bundle: .skydive, locale: .skydive)) }
                        ForEach(run.actions.indices.reversed(),id:\.self) { i in
                            let action = run.actions[i]
                            RunEventRow(action:action)
                        }
                    }
                    Section {
                        Button(String(localized:"Delete history", bundle: .skydive, locale: .skydive),role:.destructive) { confirmDelete = true }
                            .disabled(sessionActive)
                            .confirmationDialog(String(localized:"Delete all local session reports?", bundle: .skydive, locale: .skydive),isPresented:$confirmDelete,titleVisibility:.visible) {
                                Button(String(localized:"Delete all reports", bundle: .skydive, locale: .skydive),role:.destructive) {
                                    do { try diagnostics.delete(); dismiss() } catch { failed = true }
                                }
                            }
                        if failed { Text(String(localized:"Couldn’t delete the report.", bundle: .skydive, locale: .skydive)) }
                    } footer: {
                        if sessionActive {
                            Text(String(localized:"Stop the session to delete local reports.", bundle: .skydive, locale: .skydive))
                        } else {
                            Text(String(localized:"The last 20 runs stay on this iPhone. Reports contain timing, action categories, and sanitized connection errors, never screenshots, audio, typed text or replies.", bundle: .skydive, locale: .skydive))
                        }
                    }
                } else {
                    Text(String(localized:"No report yet. Your next live session will save a report here.", bundle: .skydive, locale: .skydive))
                }
            }
            .navigationTitle(String(localized:"Usage & history", bundle: .skydive, locale: .skydive))
            .task {
                history = diagnostics.history()
                usage = await account.usage()
                loading = false
                await diagnostics.waitForUsage()
                history = diagnostics.history()
                measuring = false
            }
            .refreshable { usage = await account.usage() }
            .toolbar { Button(String(localized:"Done", bundle: .skydive, locale: .skydive)) { dismiss() } }
        }
    }
}

private struct RunEventRow: View {
    let action: GlideReport.Action
    var body: some View {
        VStack(alignment:.leading,spacing:4) {
            HStack {
                Text(PanelLocalization.display(action.notice?.rawValue ?? action.kind.rawValue, capitalized: true))
                    .font(.subheadline.weight(.medium))
                if let scroll = action.scroll { Text(PanelLocalization.display(scroll.rawValue)).font(.caption) }
                Spacer()
                Text(String(format:String(localized:"%.2f s", bundle: .skydive, locale: .skydive),Double(action.atMs)/1000)).monospacedDigit()
            }
            if action.notice == nil {
                Text(String(localized:"\(PanelLocalization.display(action.result.rawValue)) · \(action.durationMs) ms", bundle: .skydive, locale: .skydive))
                if let link = action.link { Text(link.label) }
                if let pickup = action.pickupMs, let service = action.serviceMs {
                    Text(String(localized:"Pickup \(pickup) ms · App service \(service) ms", bundle: .skydive, locale: .skydive))
                }
                if let ms = action.screenMs { Text(String(localized:"Screen updated in \(ms) ms", bundle: .skydive, locale: .skydive)) }
                if action.timedOut == true { Text(String(localized:"Screen update timed out", bundle: .skydive, locale: .skydive)).foregroundStyle(.orange) }
                if let delay = action.queueMs, delay > 0 { Text(String(localized:"Queued for \(delay) ms", bundle: .skydive, locale: .skydive)) }
            }
        }.font(.caption).foregroundStyle(.secondary)
    }
}

private struct SkydiveKeyboardSetup: View {
    let sessionActive: Bool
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
                    Text(connected ? String(localized:"Skydive Keyboard connected (127.0.0.1)", bundle: .skydive, locale: .skydive) : String(localized:"Waiting for Skydive Keyboard", bundle: .skydive, locale: .skydive))
                }
                if let bridgeDiagnostics {
                    LabeledContent("Listener port",value:bridgeDiagnostics.boundPort == 0 ? String(localized:"Not bound", bundle: .skydive, locale: .skydive) : String(bridgeDiagnostics.boundPort))
                        .font(.caption)
                    LabeledContent("Last switch",value:bridgeDiagnostics.lastSwitchOutcome.isEmpty ? String(localized:"Not attempted", bundle: .skydive, locale: .skydive) : bridgeDiagnostics.lastSwitchOutcome)
                        .font(.caption)
                }
                if let appleKeyboards {
                    let kbSummary: String = switch appleKeyboards.status {
                    case "found": String(localized:"\(appleKeyboards.count) · Skydive found", bundle: .skydive, locale: .skydive)
                    case "not_found": String(localized:"\(appleKeyboards.count) · Skydive not found", bundle: .skydive, locale: .skydive)
                    default: String(localized:"Unknown (not reported by iOS)", bundle: .skydive, locale: .skydive)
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
                    status = String(localized:"Sending…", bundle: .skydive, locale: .skydive)
                    Task {
                        do {
                            try await SkydiveKeyboardBridge.shared.insertText("你好世界 Hello 123")
                            status = String(localized:"Inserted directly via Skydive Keyboard.", bundle: .skydive, locale: .skydive)
                        } catch {
                            status = String(localized:"Keyboard not active yet. Tap the text field above, switch to Skydive keyboard (🌐), and retry.", bundle: .skydive, locale: .skydive)
                        }
                    }
                }
                .disabled(!connected || sessionActive)
                Button("Open iOS Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
            }
        }
        .navigationTitle("Skydive Keyboard")
        .task(id:"\(scenePhase)-\(sessionActive)") {
            let allowTestMode = scenePhase == .active && !sessionActive
            SkydiveKeyboardBridge.shared.setTestMode(allowTestMode)
            guard scenePhase == .active else { return }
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
        var display = text.isEmpty ? String(localized:"No text returned.", bundle: .skydive, locale: .skydive) : text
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
                    Text(mcp.running ? String(localized:"Listening on \(mcp.endpointURL)", bundle: .skydive, locale: .skydive) : (mcp.enabled ? String(localized:"Not listening", bundle: .skydive, locale: .skydive) : String(localized:"Disabled", bundle: .skydive, locale: .skydive)))
                        .font(.subheadline)
                }
                LabeledContent("Endpoint",value:mcp.endpointURL)
                    .font(.footnote.monospaced())
                HStack {
                    LabeledContent("Wi-Fi IP",value:mcp.detectedLANIP ?? String(localized:"Not connected", bundle: .skydive, locale: .skydive))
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
                    copiedNotice = String(localized:"Copied \(mcp.endpointURL)", bundle: .skydive, locale: .skydive)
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
                HStack {
                    SecureField("Set custom password",text:$passwordInput)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("Save") {
                        if mcp.setPassword(passwordInput) {
                            passwordInput = ""
                            copiedNotice = String(localized:"MCP password updated in Keychain.", bundle: .skydive, locale: .skydive)
                        } else {
                            copiedNotice = String(localized:"Enter a non-empty password first.", bundle: .skydive, locale: .skydive)
                        }
                    }
                    .buttonStyle(.bordered).controlSize(.small)
                }
                LabeledContent("Saved secret",value:mcp.maskedToken).font(.footnote.monospaced())
                Button {
                    UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier:mcp.token]],
                        options:[.localOnly:true,.expirationDate:Date().addingTimeInterval(120)])
                    copiedNotice = String(localized:"Copied password/token (expires from clipboard in 2 min).", bundle: .skydive, locale: .skydive)
                } label: {
                    Label("Copy password / token",systemImage:"key")
                }
                Button {
                    UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier:mcp.clientConfigJSON()]],
                        options:[.localOnly:true,.expirationDate:Date().addingTimeInterval(120)])
                    copiedNotice = String(localized:"Copied Streamable HTTP MCP config JSON.", bundle: .skydive, locale: .skydive)
                } label: {
                    Label("Copy MCP client config JSON",systemImage:"doc.on.doc")
                }
                Button("Generate random password",role:.destructive) { confirmRotate = true }
                if !copiedNotice.isEmpty {
                    Text(copiedNotice).font(.caption).foregroundStyle(.secondary)
                }
            } header: {
                Text("LAN / Wi-Fi Password")
            } footer: {
                Text("USB connections (127.0.0.1) work directly without a password, just like WDA. The password below is only required when Allow LAN / Wi-Fi connections is enabled.")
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
                copiedNotice = String(localized:"Token rotated. Update your MCP clients.", bundle: .skydive, locale: .skydive)
            }
        } message: {
            Text("Existing MCP clients using the previous token will receive HTTP 401 immediately.")
        }
    }

    private func applyPort() {
        if let parsed = UInt16(portText.trimmingCharacters(in:.whitespaces)), parsed >= 1024 {
            mcp.port = parsed
            copiedNotice = String(localized:"Port updated to \(parsed).", bundle: .skydive, locale: .skydive)
        } else {
            portText = "\(mcp.port)"
        }
    }
}
