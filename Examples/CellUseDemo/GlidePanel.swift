import SkydiveLocalization
import SwiftUI
import CellUse

struct GlidePanel: View {
    let model: ProbeModel
    @State private var vision = false
    @State private var command = "Scroll down"
    @State private var key = ""
    @FocusState private var editing: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Picker("Control mode", selection: $vision) {
                Text("Local").tag(false)
                Text("OpenAI Vision").tag(true)
            }.pickerStyle(.segmented)
            Text("What should I do?").font(.title2.bold())
            TextField("Type or dictate a command", text: $command, axis: .vertical)
                .lineLimit(1...4).focused($editing).textFieldStyle(.roundedBorder)
            if vision {
                SecureField("OpenAI API key", text: $key)
                    .autocorrectionDisabled().textInputAutocapitalization(.never)
                    .textFieldStyle(.roundedBorder).privacySensitive().focused($editing)
                Text("Each step sends your command and a full screenshot to OpenAI. API charges apply.")
            } else {
                HStack {
                    ForEach(["Scroll down", "Tap General", "Type Hello"], id: \.self) { sample in
                        Button(Bundle.skydive.localizedString(forKey: sample, value: sample, table: nil)) { command = sample }.buttonStyle(.bordered).controlSize(.small)
                    }
                }
                Text("Dictate Scroll up or down, Tap followed by a unique visible label, or Type followed by text. Type inserts arbitrary Chinese/English Unicode directly via the Skydive Keyboard extension (auto-switched via Ctrl+Space, immune to Shuangpin/third-party IMEs). Skydive keeps screen images on this phone in Local mode.")
            }
            Text("Prepare the target app first. After starting, switch to it within 4 seconds. Return here to stop.")
                .font(.callout.bold())
            if let run = model.agentRun {
                Text("\(PanelLocalization.display(run.report.runner.status.rawValue, capitalized: true)) · \(run.report.runner.acceptedInputCount) inputs accepted").bold()
                if let reason = run.report.runner.stopReason { Text(PanelLocalization.display(reason)) }
                Text(model.glideStatus)
                Text("Close this sheet and reconnect to run another task.")
            } else {
                Button {
                    editing = false
                    model.armGlide(goal: command, key: vision ? key.trimmingCharacters(in: .whitespacesAndNewlines) : nil)
                    key = ""
                } label: {
                    Label("Start task", systemImage: "play.fill").frame(maxWidth: .infinity)
                }.buttonStyle(.borderedProminent).controlSize(.large)
                .disabled(!model.canArmControlDemo || (vision ? key.isEmpty || command.isEmpty : GlideCommand.local(command) == nil && LabelAgent.label(command) == nil))
                if !model.canArmControlDemo { Text("Return to phone setup to connect.").foregroundStyle(.secondary) }
            }
        }
        .font(.subheadline)
        .padding().background(.indigo.opacity(0.07), in: RoundedRectangle(cornerRadius: 22))
    }
}
