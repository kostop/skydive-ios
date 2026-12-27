import SkydiveLocalization
import DeviceHubMedia
import SwiftUI
import DeviceHubClient
import DeviceHubCore
import NetworkExtension
import UIKit

struct PhoneSetup: View {
    @Bindable var model: ProbeModel
    @Environment(\.dismiss) private var dismiss
    @AppStorage("glide.connectedOnce") private var returning = false
    @State private var stage: Stage = .welcome
    @State private var work: Task<Void,Never>?
    @State private var issue = ""
    @State private var openSettings = false
    @State private var retryPair = false
    @State private var tools = false

    enum Stage {
        case welcome, starting, pair, pairing, choose, finding, ready, failed
        var progress: Int {
            switch self {
            case .welcome, .starting: 1
            case .pair, .pairing: 2
            default: 3
            }
        }
    }

    private var busy: Bool { [.starting,.pairing,.finding].contains(stage) }
    private var title: String {
        switch stage {
        case .welcome: returning ? String(localized: "Reconnect your iPhone", bundle: .skydive, locale: .skydive) : String(localized: "Give Skydive control", bundle: .skydive, locale: .skydive)
        case .starting: String(localized: "Setting up Skydive", bundle: .skydive, locale: .skydive)
        case .pair: String(localized: "Pair this iPhone", bundle: .skydive, locale: .skydive)
        case .pairing: model.pairingCode != nil ? String(localized: "Your pairing code", bundle: .skydive, locale: .skydive) : String(localized: "Preparing your code", bundle: .skydive, locale: .skydive)
        case .choose: String(localized: "Which iPhone is this?", bundle: .skydive, locale: .skydive)
        case .finding: String(localized: "Checking your iPhone", bundle: .skydive, locale: .skydive)
        case .ready: String(localized: "You’re all set", bundle: .skydive, locale: .skydive)
        case .failed: String(localized: "Let’s try again", bundle: .skydive, locale: .skydive)
        }
    }
    private var detail: String {
        switch stage {
        case .welcome: return returning ? String(localized: "Skydive will use your saved pairing. Keep your iPhone unlocked and Wi-Fi on.", bundle: .skydive, locale: .skydive) : String(localized: "Skydive needs a local connection to see your screen and tap for you. You choose when to share with OpenAI.", bundle: .skydive, locale: .skydive)
        case .starting: return String(localized: "Allow the requests from iOS. You may need to enter your iPhone passcode.", bundle: .skydive, locale: .skydive)
        case .pair: return String(localized: "You’ll make a quick visit to Settings. Read the steps first so you know where to go.", bundle: .skydive, locale: .skydive)
        case .pairing:
            return model.pairingCode == nil ? String(localized: "Stay here until your six-digit code appears.", bundle: .skydive, locale: .skydive) : String(localized: "Remember these digits before you switch to Settings. Only enter them on this iPhone.", bundle: .skydive, locale: .skydive)
        case .choose: return String(localized: "Choose only the iPhone you’re holding.", bundle: .skydive, locale: .skydive)
        case .finding: return String(localized: "Keep Wi-Fi on. Skydive is checking the screen and touch controls.", bundle: .skydive, locale: .skydive)
        case .ready: return String(localized: "Your iPhone is connected. Screen sharing with OpenAI starts only when you start a live session.", bundle: .skydive, locale: .skydive)
        case .failed: return issue
        }
    }
    private var symbol: String {
        switch stage {
        case .welcome, .starting: "lock.shield.fill"
        case .pair, .pairing: "gearshape.fill"
        case .ready: "checkmark"
        case .failed: "arrow.clockwise"
        default: "iphone"
        }
    }

    var body: some View {
        ScrollView {
            VStack(spacing:20) {
                if stage != .ready && stage != .failed && !returning {
                    HStack(spacing:6) {
                        ForEach(1...3,id:\.self) { i in
                            Capsule().fill(i <= stage.progress ? Color.blue : Color.blue.opacity(0.14)).frame(height:5)
                        }
                    }.frame(width:116).accessibilityLabel(Text("Step \(stage.progress) of 3"))
                }
                Image(systemName:symbol).font(.system(size:36,weight:.medium))
                    .foregroundStyle(.white).frame(width:86,height:86)
                    .background(LinearGradient(colors:[.cyan,.blue,.indigo],startPoint:.topLeading,endPoint:.bottomTrailing),in:Circle())
                    .shadow(color:.blue.opacity(0.2),radius:14,y:7).accessibilityHidden(true)
                VStack(spacing:10) {
                    Text(title).font(.title.bold()).tracking(-0.6).accessibilityAddTraits(.isHeader)
                    Text(detail).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
                }.multilineTextAlignment(.center)
                if busy && !(stage == .pairing && model.pairingCode != nil) { ProgressView().accessibilityLabel(title) }
                instructions
            }.padding(.horizontal,24).padding(.vertical,20).frame(maxWidth:.infinity)
        }
        .background(LinearGradient(colors:[Color(red:0.9,green:0.95,blue:1),.white],startPoint:.top,endPoint:.bottom).ignoresSafeArea())
        .safeAreaInset(edge:.bottom) {
            if !busy && stage != .choose {
                VStack(spacing:12) { buttons }.frame(maxWidth:.infinity)
                    .padding(.horizontal,24).padding(.vertical,12)
            }
        }
        .navigationTitle(String(localized: "Phone setup", bundle: .skydive, locale: .skydive)).navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement:.cancellationAction) {
                Button(busy || stage == .choose ? String(localized: "Cancel", bundle: .skydive, locale: .skydive) : String(localized: "Close", bundle: .skydive, locale: .skydive)) {
                    if busy || stage == .choose { disconnect() }
                    dismiss()
                }
            }
            if !busy && (model.hasSession || !model.devices.isEmpty || model.localConnection.status == .connected) {
                ToolbarItem(placement:.primaryAction) {
                    Menu {
                        if model.hasSession || model.agentRun != nil {
                            Button(String(localized: "Other controls", bundle: .skydive, locale: .skydive),systemImage:"slider.horizontal.3") { tools = true }
                        }
                        if model.hasSession || model.localConnection.status == .connected {
                            Button(String(localized: "Disconnect", bundle: .skydive, locale: .skydive),systemImage:"power",role:.destructive) { disconnect() }
                        }
                        if !model.devices.isEmpty {
                            Button(String(localized: "Pair again", bundle: .skydive, locale: .skydive),systemImage:"arrow.clockwise") { begin(forcePair:true) }
                        }
                    } label: { Image(systemName:"ellipsis.circle") }.accessibilityLabel(String(localized: "More options", bundle: .skydive, locale: .skydive))
                }
            }
        }
        .interactiveDismissDisabled(busy)
        .onAppear {
            if model.phoneReady { stage = .ready }
            else if model.localConnection.status == .connected && model.initialized && !model.hasSession {
                if model.devices.isEmpty { stage = .pair }
                else if model.devices.count > 1 || (UserDefaults.standard.string(forKey:"glide.lastPhone").map { saved in
                    !model.devices.contains { $0.id.rawValue == saved }
                } ?? false) { stage = .choose }
            }
            else if model.agentRun != nil { tools = true }
        }
        .onChange(of:model.phoneReady) { _, ready in
            if stage == .ready && !ready && !tools { stage = .welcome }
        }
        .sheet(isPresented:$tools,onDismiss:{ stage = model.phoneReady ? .ready : .welcome }) {
            NavigationStack {
                ScrollView { GlidePanel(model:model).padding() }
                    .navigationTitle(String(localized: "Other controls", bundle: .skydive, locale: .skydive)).navigationBarTitleDisplayMode(.inline)
                    .toolbar { Button(String(localized: "Done", bundle: .skydive, locale: .skydive)) { tools = false } }
            }
        }
    }

    @ViewBuilder private var instructions: some View {
        switch stage {
        case .welcome, .starting:
            VStack(spacing:18) {
                item("network",String(localized: "Local network", bundle: .skydive, locale: .skydive),String(localized: "Tap Allow so Skydive can find this iPhone.", bundle: .skydive, locale: .skydive))
                item("shield",String(localized: "VPN configuration", bundle: .skydive, locale: .skydive),String(localized: "Tap Allow to connect Skydive to this phone. This can replace another active VPN. Your regular internet traffic stays outside Skydive.", bundle: .skydive, locale: .skydive))
            }.card()
        case .pair, .pairing:
            if let code = model.pairingCode, stage == .pairing {
                Text(code).font(.system(size:40,weight:.bold,design:.monospaced))
                    .tracking(4).minimumScaleFactor(0.65).lineLimit(1)
                    .foregroundStyle(.blue).privacySensitive().card()
            }
            VStack(spacing:18) {
                item("1.circle.fill",String(localized: "Open Settings", bundle: .skydive, locale: .skydive),String(localized: "Go to Privacy & Security → Developer Mode.", bundle: .skydive, locale: .skydive))
                item("2.circle.fill",String(localized: "Tap Pair with Skydive", bundle: .skydive, locale: .skydive),String(localized: "If asked, enter your iPhone passcode first.", bundle: .skydive, locale: .skydive))
                item("3.circle.fill",String(localized: "Enter Skydive’s six digits", bundle: .skydive, locale: .skydive),String(localized: "Return to Skydive after pairing. If you forget the code, switch back here to read it again.", bundle: .skydive, locale: .skydive))
            }.card()
            if stage == .pairing && model.pairingCode != nil {
                Button(String(localized: "Restart pairing", bundle: .skydive, locale: .skydive)) {
                    work?.cancel()
                    stage = .starting
                    work = Task {
                        await model.stop()
                        guard !Task.isCancelled else { return }
                        pair()
                    }
                }.buttonStyle(.bordered)
            }
        case .choose:
            ForEach(model.devices) { device in
                Button(device.name) { work = Task { await find(device) } }.buttonStyle(.bordered)
            }
        case .ready:
            VStack(spacing:16) {
                item("checkmark.circle.fill",String(localized: "Screen connected", bundle: .skydive, locale: .skydive),String(localized: "Skydive can see this iPhone locally.", bundle: .skydive, locale: .skydive))
                item("hand.tap.fill",String(localized: "Touch controls ready", bundle: .skydive, locale: .skydive),String(localized: "Return to Skydive during a live session to stop it.", bundle: .skydive, locale: .skydive))
            }.card()
        default: EmptyView()
        }
    }

    private func item(_ icon:String,_ name:String,_ body:String) -> some View {
        HStack(alignment:.top,spacing:12) {
            Image(systemName:icon).font(.title3).foregroundStyle(.blue).frame(width:26)
            VStack(alignment:.leading,spacing:4) {
                Text(name).font(.headline)
                Text(body).font(.subheadline).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            }
        }.frame(maxWidth:.infinity,alignment:.leading)
    }

    @ViewBuilder private var buttons: some View {
        switch stage {
        case .welcome: primary(returning ? String(localized: "Reconnect", bundle: .skydive, locale: .skydive) : String(localized: "Continue", bundle: .skydive, locale: .skydive)) { begin() }
        case .pair: primary(String(localized: "Start pairing", bundle: .skydive, locale: .skydive)) { pair() }
        case .ready: primary(String(localized: "Done", bundle: .skydive, locale: .skydive)) { dismiss() }
        case .failed:
            if openSettings { Button(String(localized: "Open Skydive settings", bundle: .skydive, locale: .skydive)) { UIApplication.shared.open(URL(string:UIApplication.openSettingsURLString)!) } }
            primary(retryPair ? String(localized: "Pair again", bundle: .skydive, locale: .skydive) : String(localized: "Try again", bundle: .skydive, locale: .skydive)) { begin(forcePair:retryPair) }
        default: EmptyView()
        }
    }

    private func primary(_ text:String, action:@escaping ()->Void) -> some View {
        Button(action:action) {
            Text(text).font(.headline).frame(maxWidth:.infinity,minHeight:56)
                .foregroundStyle(.white).background(Color(red:0.14,green:0.35,blue:0.88),in:RoundedRectangle(cornerRadius:20))
        }.disabled(model.closing)
    }

    private func disconnect() {
        work?.cancel()
        model.localConnection.disconnect()
        stage = .welcome
        work = Task { await model.stop() }
    }

    private func begin(forcePair:Bool = false) {
        stage = .starting
        openSettings = false
        retryPair = false
        work = Task {
            if model.hasSession || model.agentRun != nil || model.initialized { await model.stop() }
            guard !Task.isCancelled else { return }
            do { try await model.localConnection.connect(displayName:"Skydive") }
            catch {
                if !Task.isCancelled { fail(String(localized: "Allow Skydive to add a VPN configuration. If another VPN is active, pause it first.", bundle: .skydive, locale: .skydive)) }
                return
            }
            guard !Task.isCancelled else { return }
            await model.prepare()
            guard !Task.isCancelled else { return }
            guard model.initialized else { fail(String(localized: "Turn on Wi-Fi and allow Local Network in Skydive’s settings.", bundle: .skydive, locale: .skydive),settings:true); return }
            model.startDiscovery()
            if forcePair || model.devices.isEmpty { stage = .pair }
            else if model.devices.count == 1 { await find(model.devices[0]) }
            else { stage = .choose }
        }
    }

    private func pair() {
        stage = .pairing
        guard model.canStart else { fail(String(localized: "Please wait a moment and try again.", bundle: .skydive, locale: .skydive),pair:true); return }
        model.startPairing()
        work = Task {
            let start = Date()
            while model.pairing {
                let limit: TimeInterval = model.pairingCode == nil ? 20 : 120
                if Date().timeIntervalSince(start) > limit && !model.pairedNow {
                    await model.stop()
                    guard !Task.isCancelled else { return }
                    fail(String(localized: "Pairing timed out. Turn on Wi-Fi and start again for a fresh code.", bundle: .skydive, locale: .skydive),pair:true)
                    return
                }
                do { try await Task.sleep(for:.milliseconds(250)) } catch { return }
            }
            guard !Task.isCancelled else { return }
            guard model.pairedNow, let selected = model.justPairedDevice else {
                explain(String(localized: "Pairing didn’t finish. Start again, select Skydive in Developer Mode and enter the new code promptly.", bundle: .skydive, locale: .skydive),pair:true)
                return
            }
            await find(selected)
        }
    }

    private func find(_ selected: DeviceSummary) async {
        stage = .finding
        while model.backgrounded {
            do { try await Task.sleep(for:.milliseconds(200)) } catch { return }
        }
        do {
            try await model.waitForPhone(selected)
            returning = true
            stage = .ready
            return
        } catch {
            guard !Task.isCancelled else { return }
        }
        if model.hasSession || model.connecting { await model.stop() }
        guard !Task.isCancelled else { return }
        explain(String(localized: "Skydive couldn’t reach this iPhone. Keep Wi-Fi on, unlock your phone and check Local Network in Skydive’s settings.", bundle: .skydive, locale: .skydive),settings:true)
    }

    private func fail(_ text:String,settings:Bool = false,pair:Bool = false) {
        issue = text; openSettings = settings; retryPair = pair; stage = .failed
    }

    private func explain(_ fallback:String,settings:Bool = false,pair:Bool = false) {
        switch model.lastFailure {
        case .localNetworkDenied: fail(String(localized: "Turn on Local Network for Skydive, then come back and try again.", bundle: .skydive, locale: .skydive),settings:true)
        case .developerModeDisabled: fail(String(localized: "Open Settings → Privacy & Security → Developer Mode. Turn it on and follow the restart instructions.", bundle: .skydive, locale: .skydive))
        case .deviceLocked: fail(String(localized: "Unlock this iPhone and try again.", bundle: .skydive, locale: .skydive))
        case .deviceBusy: fail(String(localized: "End any other phone control session, then try again.", bundle: .skydive, locale: .skydive))
        case .developerImageUnavailable,.developerImageIncompatible:
            fail(String(localized: "Reconnect your iPhone to Xcode on your Mac once to prepare it for control, then try again.", bundle: .skydive, locale: .skydive))
        case .needsPairing,.pairingTimedOut,.pairingRejected,.incorrectPairingCode,.corruptPairingRecord,.peerAuthenticationFailed:
            fail(String(localized: "Start pairing again. Select Skydive in Developer Mode and enter the latest code.", bundle: .skydive, locale: .skydive),pair:true)
        case .decoderFailed,.mediaStalled: fail(String(localized: "Hold this iPhone upright, unlock it and try again.", bundle: .skydive, locale: .skydive))
        default: fail(fallback,settings:settings,pair:pair)
        }
    }
}

private extension View {
    func card() -> some View {
        padding(20).frame(maxWidth:.infinity).background(.white,in:RoundedRectangle(cornerRadius:24))
            .shadow(color:.blue.opacity(0.07),radius:16,y:6)
    }
}
