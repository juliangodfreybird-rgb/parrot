import SwiftUI

struct InstallerSheet: View {
    @Bindable var installer: InstallerModel
    @State private var code = ""
    @State private var selection = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(installer.renewing ? "Renew Parrot on iPhone" : "Install Parrot on iPhone")
                .font(.title2.weight(.semibold))
            if installer.busy || installer.progress > 0 || !installer.status.isEmpty {
                ProgressView(value: Double(installer.progress), total: 100) {
                    Text(installer.status)
                }
            }
            if installer.progress == 100 {
                Text("If iOS asks, enable Developer Mode and trust your Apple ID in Settings.")
                    .foregroundStyle(.secondary)
            }
            if installer.uncertainInstall && !installer.busy && !installer.confirmedDeviceRestart {
                Text("Parrot couldn’t confirm the result on your iPhone. Restart the iPhone and check whether Parrot installed. If you requested pairing, check its Wi-Fi debugging setting before retrying.")
                Button("I restarted and checked my iPhone") { installer.confirmDeviceRestart() }
            }
            if installer.deletionError {
                Text("Keychain couldn’t remove the saved password. Automatic renewal is off.")
            }
            if installer.renewing && !installer.busy {
                Button(installer.deletionError ? "Retry password removal" : "Remove saved password") {
                    installer.removeSavedCredentials()
                }
            }
            if let prompt = installer.prompt {
                challenge(prompt)
            } else if !installer.busy && installer.progress < 100 {
                Text("Connect an unlocked iPhone by USB and trust this Mac if prompted.")
                TextField("Apple ID", text: $installer.email)
                    .textContentType(.username)
                SecureField("Password", text: $installer.password)
                    .textContentType(.password)
                    .disabled(!installer.canAcceptCredentials)
                Text("Parrot is signed with your free Apple ID and renewed every 7 days.")
                Text("Apple will register this iPhone for development and authorize Parrot to run.")
                    .foregroundStyle(.secondary)
                Toggle("Remember for automatic renewal", isOn: Binding(
                    get: { installer.remember }, set: installer.setRemember
                ))
                if installer.remember {
                    Text("Save your Apple ID and password in Keychain. For renewal, keep Parrot running and connect your iPhone by USB.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                if !installer.renewing {
                    Toggle("Transfer a pairing file and enable Wi-Fi debugging", isOn: $installer.stagePairing)
                }
            }

            HStack {
                Spacer()
                if !installer.cancelling {
                    Button(installer.progress == 100 ? "Done" : "Cancel") { installer.dismiss() }
                        .keyboardShortcut(.cancelAction)
                }
                if !installer.busy && installer.progress < 100 {
                    Button(installer.renewing ? "Renew" : "Install") { installer.startManual() }
                        .keyboardShortcut(.defaultAction)
                        .disabled((installer.uncertainInstall && !installer.confirmedDeviceRestart) || installer.email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                  || installer.password.isEmpty)
                }
            }
        }
        .padding(24)
        .frame(width: 480)
        .interactiveDismissDisabled()
        .allowsQuitWhilePresented()
        .onChange(of: installer.prompt) { _, _ in
            code = ""
            selection = 0
        }
    }

    @ViewBuilder
    private func challenge(_ prompt: InstallerModel.Prompt) -> some View {
        switch prompt {
        case .choice(let title, let options):
            Picker(title, selection: $selection) {
                ForEach(options.indices, id: \.self) { index in
                    Text(options[index]).tag(index)
                }
            }
            Button("Continue") { installer.select(selection) }
                .keyboardShortcut(.defaultAction)
        case .verification(let canSubmit, let sms, let retry, let numbers):
            if retry { Text("Apple couldn’t verify the previous attempt.") }
            if canSubmit {
                Text(sms ? "Enter the six-digit code from your text message." : "Enter the six-digit code from your trusted Apple device.")
                SecureField("Verification code", text: $code)
                    .textContentType(.oneTimeCode)
                Button("Verify") {
                    installer.verify("code", code: code)
                    code = ""
                }
                .keyboardShortcut(.defaultAction)
                .disabled(code.utf8.count != 6 || !code.utf8.allSatisfy { (48...57).contains($0) })
            } else {
                Text("Choose how to receive a verification code from Apple.")
            }
            Menu("Verification options") {
                Button("Send to trusted devices") { installer.verify("trusted_device") }
                if canSubmit { Button("Resend code") { installer.verify("resend") } }
                ForEach(numbers.indices, id: \.self) { index in
                    Button(numbers[index].map { "Text number ending in \($0)" } ?? "Text trusted number \(index + 1)") {
                        installer.verify("sms", index: index)
                    }
                }
            }
        }
    }
}
