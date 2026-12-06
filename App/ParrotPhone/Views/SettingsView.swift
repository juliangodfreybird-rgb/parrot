import SwiftUI

struct SettingsView: View {
    var model: PhoneModel
    @Bindable var settings: AppSettings
    var openSetup: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("Advanced controls", isOn: $settings.advancedControls)
                } footer: {
                    Text("Off: Parrot picks realistic speeds for you. On: you also get a speed slider and signal controls.")
                }
                Section("Units") {
                    Picker("Speed units", selection: $settings.unit) {
                        ForEach(SpeedUnit.allCases) { Text($0.label).tag($0) }
                    }.pickerStyle(.segmented)
                }
                Section("iPhone connection") {
                    Button { openSetup() } label: {
                        LabeledContent("Setup", value: model.isConnected ? "Ready" : "Not finished")
                    }
                    Button("Import pairing file…") {}.disabled(true)
                    LabeledContent("Loopback VPN", value: "Not checked yet")
                }
                Section("About") {
                    LabeledContent("Parrot", value: "Free, no ads, no account")
                    Text("Parrot is free software made by its contributors. It only changes the location your own iPhone reports, and only while you ask it to.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
        }
    }
}

struct SetupView: View {
    @Environment(\.dismiss) private var dismiss
    private let steps: [(String, String, String)] = [
        ("1", "Install the free loopback VPN app", "Parrot uses a small on-device VPN so your iPhone can talk to itself. It never sends your data anywhere."),
        ("2", "Import the pairing file", "Open Parrot on your Mac, export the pairing file, then bring it to this iPhone and import it in Settings."),
        ("3", "Turn on Developer Mode", "Go to Settings > Privacy & Security > Developer Mode, switch it on, and restart your iPhone."),
    ]
    var body: some View {
        NavigationStack {
            List {
                Section { Text("Three quick steps and you're ready.").foregroundStyle(.secondary) }
                ForEach(steps, id: \.0) { s in
                    HStack(alignment: .top, spacing: 14) {
                        Text(s.0).font(.headline).foregroundStyle(.white)
                            .frame(width: 32, height: 32).background(Color.accentColor, in: Circle())
                        VStack(alignment: .leading, spacing: 4) {
                            Text(s.1).font(.headline)
                            Text(s.2).font(.subheadline).foregroundStyle(.secondary)
                        }
                    }.padding(.vertical, 4)
                }
            }
            .navigationTitle("Setup")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
        }
    }
}
