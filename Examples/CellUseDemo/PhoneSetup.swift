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
        case .welcome: returning ? "Reconnect your iPhone" : "Give Skydive control"
        case .starting: "Setting up Skydive"
        case .pair: "Pair this iPhone"
        case .pairing: model.pairingCode != nil ? "Your pairing code" : "Preparing your code"
        case .choose: "Which iPhone is this?"
        case .finding: "Checking your iPhone"
        case .ready: "You’re all set"
        case .failed: "Let’s try again"
        }
    }
    private var detail: String {
        switch stage {
        case .welcome: return returning ? "Skydive will use your saved pairing. Keep your iPhone unlocked and Wi-Fi on." : "Skydive needs a local connection to see your screen and tap for you. You choose when to share with OpenAI."
        case .starting: return "Allow the requests from iOS. You may need to enter your iPhone passcode."
        case .pair: return "You’ll make a quick visit to Settings. Read the steps first so you know where to go."
        case .pairing:
            return model.pairingCode == nil ? "Stay here until your six-digit code appears." : "Remember these digits before you switch to Settings. Only enter them on this iPhone."
        case .choose: return "Choose only the iPhone you’re holding."
        case .finding: return "Keep Wi-Fi on. Skydive is checking the screen and touch controls."
        case .ready: return "Your iPhone is connected. Screen sharing with OpenAI starts only when you start a live session."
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
                    }.frame(width:116).accessibilityLabel("Step \(stage.progress) of 3")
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
        .navigationTitle("Phone setup").navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement:.cancellationAction) {
                Button(busy || stage == .choose ? "Cancel" : "Close") {
                    if busy || stage == .choose { disconnect() }
                    dismiss()
                }
            }
            if !busy && (model.hasSession || !model.devices.isEmpty || model.localConnection.status == .connected) {
                ToolbarItem(placement:.primaryAction) {
                    Menu {
                        if model.hasSession || model.agentRun != nil {
                            Button("Other controls",systemImage:"slider.horizontal.3") { tools = true }
                        }
                        if model.hasSession || model.localConnection.status == .connected {
                            Button("Disconnect",systemImage:"power",role:.destructive) { disconnect() }
                        }
                        if !model.devices.isEmpty {
                            Button("Pair again",systemImage:"arrow.clockwise") { begin(forcePair:true) }
                        }
                    } label: { Image(systemName:"ellipsis.circle") }.accessibilityLabel("More options")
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
                    .navigationTitle("Other controls").navigationBarTitleDisplayMode(.inline)
                    .toolbar { Button("Done") { tools = false } }
            }
        }
    }

    @ViewBuilder private var instructions: some View {
        switch stage {
        case .welcome, .starting:
            VStack(spacing:18) {
                item("network","Local network","Tap Allow so Skydive can find this iPhone.")
                item("shield","VPN configuration","Tap Allow to connect Skydive to this phone. This can replace another active VPN. Your regular internet traffic stays outside Skydive.")
            }.card()
        case .pair, .pairing:
            if let code = model.pairingCode, stage == .pairing {
                Text(code).font(.system(size:40,weight:.bold,design:.monospaced))
                    .tracking(4).minimumScaleFactor(0.65).lineLimit(1)
                    .foregroundStyle(.blue).privacySensitive().card()
            }
            VStack(spacing:18) {
                item("1.circle.fill","Open Settings","Go to Privacy & Security → Developer Mode.")
                item("2.circle.fill","Tap Pair with Skydive","If asked, enter your iPhone passcode first.")
                item("3.circle.fill","Enter Skydive’s six digits","Return to Skydive after pairing. If you forget the code, switch back here to read it again.")
            }.card()
            if stage == .pairing && model.pairingCode != nil {
                Button("Restart pairing") {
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
                item("checkmark.circle.fill","Screen connected","Skydive can see this iPhone locally.")
                item("hand.tap.fill","Touch controls ready","Return to Skydive during a live session to stop it.")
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
        case .welcome: primary(returning ? "Reconnect" : "Continue") { begin() }
        case .pair: primary("Start pairing") { pair() }
        case .ready: primary("Done") { dismiss() }
        case .failed:
            if openSettings { Button("Open Skydive settings") { UIApplication.shared.open(URL(string:UIApplication.openSettingsURLString)!) } }
            primary(retryPair ? "Pair again" : "Try again") { begin(forcePair:retryPair) }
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
                if !Task.isCancelled { fail("Allow Skydive to add a VPN configuration. If another VPN is active, pause it first.") }
                return
            }
            guard !Task.isCancelled else { return }
            await model.prepare()
            guard !Task.isCancelled else { return }
            guard model.initialized else { fail("Turn on Wi-Fi and allow Local Network in Skydive’s settings.",settings:true); return }
            model.startDiscovery()
            if forcePair || model.devices.isEmpty { stage = .pair }
            else if model.devices.count == 1 { await find(model.devices[0]) }
            else { stage = .choose }
        }
    }

    private func pair() {
        stage = .pairing
        guard model.canStart else { fail("Please wait a moment and try again.",pair:true); return }
        model.startPairing()
        work = Task {
            let start = Date()
            while model.pairing {
                let limit: TimeInterval = model.pairingCode == nil ? 20 : 120
                if Date().timeIntervalSince(start) > limit && !model.pairedNow {
                    await model.stop()
                    guard !Task.isCancelled else { return }
                    fail("Pairing timed out. Turn on Wi-Fi and start again for a fresh code.",pair:true)
                    return
                }
                do { try await Task.sleep(for:.milliseconds(250)) } catch { return }
            }
            guard !Task.isCancelled else { return }
            guard model.pairedNow, let selected = model.justPairedDevice else {
                explain("Pairing didn’t finish. Start again, select Skydive in Developer Mode and enter the new code promptly.",pair:true)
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
        explain("Skydive couldn’t reach this iPhone. Keep Wi-Fi on, unlock your phone and check Local Network in Skydive’s settings.",settings:true)
    }

    private func fail(_ text:String,settings:Bool = false,pair:Bool = false) {
        issue = text; openSettings = settings; retryPair = pair; stage = .failed
    }

    private func explain(_ fallback:String,settings:Bool = false,pair:Bool = false) {
        switch model.lastFailure {
        case .localNetworkDenied: fail("Turn on Local Network for Skydive, then come back and try again.",settings:true)
        case .developerModeDisabled: fail("Open Settings → Privacy & Security → Developer Mode. Turn it on and follow the restart instructions.")
        case .deviceLocked: fail("Unlock this iPhone and try again.")
        case .deviceBusy: fail("End any other phone control session, then try again.")
        case .developerImageUnavailable,.developerImageIncompatible:
            fail("Reconnect your iPhone to Xcode on your Mac once to prepare it for control, then try again.")
        case .needsPairing,.pairingTimedOut,.pairingRejected,.incorrectPairingCode,.corruptPairingRecord,.peerAuthenticationFailed:
            fail("Start pairing again. Select Skydive in Developer Mode and enter the latest code.",pair:true)
        case .decoderFailed,.mediaStalled: fail("Hold this iPhone upright, unlock it and try again.")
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
