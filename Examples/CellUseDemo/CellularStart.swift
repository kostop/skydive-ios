import CellUse
import SkydiveLocalization
import SwiftUI

/// Prepare only the local link while the developer service is reachable. Never
/// start a cloud session in response to a network event or a foreground change.
struct CellularStart: View {
    let model: ProbeModel
    let mcp: SkydiveMCPServer
    let startLive: @MainActor () -> Bool

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var monitor = CellularPathMonitor()
    @State private var gate = CellularBootstrap.Gate()
    @State private var connection: Task<Void, Never>?
    @State private var prepared = false
    @State private var finishing = false
    @State private var error = ""
    @State private var confirmShare = false
    @State private var ownsConnection = false

    private var network: String {
        switch monitor.path {
        case .offline: String(localized:"Offline", bundle: .skydive, locale: .skydive)
        case .cellular: String(localized:"Cellular data", bundle: .skydive, locale: .skydive)
        case .wifi: "Wi-Fi"
        case .unknown: String(localized:"Checking network…", bundle: .skydive, locale: .skydive)
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent(String(localized:"Network path", bundle: .skydive, locale: .skydive), value:network)
                    if prepared {
                        Label(String(localized:"Screen connected", bundle: .skydive, locale: .skydive),systemImage:"checkmark.circle")
                        Text(String(localized:"Turn cellular data back on and turn off Airplane Mode. Keep your VPN connected. Wait for 4G or 5G, then start your session.", bundle: .skydive, locale: .skydive))
                    } else {
                        Text(String(localized:"Keep the local VPN connected. In Control Center, briefly turn off cellular data, then close Control Center. No Wi-Fi is needed for this step.", bundle: .skydive, locale: .skydive))
                        Text(String(localized:"If that fails, you can try Airplane Mode instead. It interrupts calls. Your VPN must keep its loopback route offline.", bundle: .skydive, locale: .skydive)).font(.footnote)
                        if connection != nil {
                            HStack { ProgressView(); Text(String(localized:"Connecting…", bundle: .skydive, locale: .skydive)) }
                        } else {
                            Button(String(localized:"Connect locally now", bundle: .skydive, locale: .skydive)) {
                                if !gate.isWaiting { decide(.begin) }
                                if gate.isWaiting { decide(.tryNow) }
                            }
                        }
                    }
                    if !error.isEmpty { Text(error).foregroundStyle(.red) }
                } footer: {
                    Text(String(localized:"Local setup captures the screen on this iPhone only. Restore your mobile connection even if you cancel or setup fails.", bundle: .skydive, locale: .skydive))
                }
                if prepared {
                    Section {
                        Button(String(localized:"Start session", bundle: .skydive, locale: .skydive)) { confirmShare = true }
                            .disabled(!model.readyToStream || monitor.path == .offline)
                        if mcp.enabled && mcp.running {
                            Button(String(localized:"Use local MCP control only", bundle: .skydive, locale: .skydive)) { transfer(live:false) }
                                .disabled(!model.readyToStream)
                        }
                    } footer: {
                        Text(String(localized:"This setup closes after two minutes. Starting a session shares your screen and microphone with OpenAI.", bundle: .skydive, locale: .skydive))
                    }
                }
            }
            .disabled(finishing)
            .navigationTitle(String(localized:"Start without Wi-Fi", bundle: .skydive, locale: .skydive))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement:.cancellationAction) {
                    Button(String(localized:"Cancel", bundle: .skydive, locale: .skydive)) { cancel() }.disabled(finishing)
                }
            }
            .alert(String(localized:"Share screen and microphone?", bundle: .skydive, locale: .skydive),isPresented:$confirmShare) {
                Button(String(localized:"Start session", bundle: .skydive, locale: .skydive)) { transfer(live:true) }
                Button(String(localized:"Cancel", bundle: .skydive, locale: .skydive), role:.cancel) {}
            } message: {
                Text(String(localized:"Starting a session shares your screen and microphone with OpenAI.", bundle: .skydive, locale: .skydive))
            }
        }
        .task {
            monitor.start()
            decide(.begin)
            do { try await Task.sleep(for:.seconds(120)) } catch { return }
            cancel()
        }
        .onChange(of:monitor.path) { _,_ in decide(.update) }
        .onChange(of:phase) { _,phase in
            if phase == .background { cancel() }
            if phase == .active { monitor.refresh(); decide(.update) }
        }
        .onChange(of:mcp.localSetupCancelled,initial:true) { _,stopped in if stopped { cancel() } }
        .onChange(of:model.inputReady && model.hasSession) { _,ready in
            if !ready && !model.hasSession && prepared && !finishing {
                prepared = false
                error = String(localized:"Phone control disconnected.", bundle: .skydive, locale: .skydive)
            }
        }
        .onDisappear { monitor.stop(); cancel() }
    }

    private func decide(_ event: CellularBootstrap.Event) {
        guard phase == .active, !finishing, !prepared, connection == nil,
              mcp.localSetupInProgress, !mcp.localSetupCancelled else { return }
        switch gate.decide(event,path:monitor.path,ready:model.readyToStream) {
        case .wait, .ignore: return
        case .reuse:
            prepared = true
            error = ""
        case .connect:
            error = ""
            ownsConnection = true
            connection = Task { @MainActor in
                defer { connection = nil }
                do {
                    try await model.restorePhone()
                    try Task.checkCancellation()
                    if mcp.localSetupCancelled { cancel(); return }
                    guard model.readyToStream else { throw GlideReconnectError.unavailable }
                    prepared = true
                } catch {
                    guard !Task.isCancelled else { return }
                    switch error as? GlideReconnectError {
                    case .pairing, .choose:
                        self.error = String(localized:"Check your saved pairing in Phone control before continuing.", bundle: .skydive, locale: .skydive)
                    default:
                        self.error = String(localized:"Could not open local control. Restore cellular data and check the VPN loopback, then try again.", bundle: .skydive, locale: .skydive)
                    }
                    if !model.closing && (model.hasSession || model.connecting || model.discoveryActive) { await model.stop() }
                }
            }
        }
    }

    private func transfer(live: Bool) {
        guard !finishing, phase == .active, mcp.localSetupInProgress, !mcp.localSetupCancelled,
              model.readyToStream, prepared else { return }
        let started = live ? (monitor.path != .offline && startLive()) : mcp.usePreparedDirectControl()
        guard started else {
            error = String(localized:"Couldn’t connect. Check Phone control and try again.", bundle: .skydive, locale: .skydive)
            return
        }
        finishing = true
        mcp.finishLocalSetup()
        dismiss()
    }

    private func cancel() {
        guard !finishing else { return }
        finishing = true
        gate.cancel()
        let pending = connection
        pending?.cancel()
        Task { @MainActor in
            await pending?.value
            if ownsConnection && !model.closing && (model.hasSession || model.connecting || model.discoveryActive) {
                await model.stop()
            }
            mcp.finishLocalSetup()
            dismiss()
        }
    }
}
