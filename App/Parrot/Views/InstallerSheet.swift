import AppKit
import SwiftUI

private let installerRed = Color(red: 214/255, green: 62/255, blue: 39/255)

struct InstallerSheet: View {
    @Bindable var installer: InstallerModel
    let hasUSBPhone: Bool
    @Environment(\.colorScheme) private var colorScheme
    @FocusState private var focus: Field?
    @State private var code = ""
    @State private var selection = 0
    @State private var passwordVisible = false
    @State private var showingAddress = false
    @State private var showingHelp = false
    @State private var resumedSignIn = false

    private var showsUSBConnection: Bool {
        hasUSBPhone && (installer.renewing || installer.normalizedAddress.isEmpty)
    }

    private enum Field { case appleID, password, revealedPassword, address, code }

    private var dark: Bool { colorScheme == .dark }
    private var complete: Bool { installer.progress == 100 }
    private var needsRestartCheck: Bool {
        installer.uncertainInstall && !installer.busy && !installer.confirmedDeviceRestart
    }
    private var canShowSignIn: Bool { installer.prompt == nil && !installer.busy && !complete }
    private var showsSignIn: Bool {
        canShowSignIn && !needsRestartCheck && (!installer.deletionError || resumedSignIn)
    }
    private var installing: Bool {
        installer.prompt == nil && (installer.busy || installer.progress > 0)
    }
    private var sheetHeight: CGFloat {
        showsSignIn && !showingAddress && !hasUSBPhone && !installer.renewing && installer.status.isEmpty ? 440 : 490
    }

    var body: some View {
        HStack(spacing: 0) {
            brandPanel
            VStack(alignment: .leading, spacing: 16) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        stateContent
                    }
                    .padding(4)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, -4)
                footer
            }
            .padding(.top, 30)
            .padding(.horizontal, 38)
            .padding(.bottom, 24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .windowBackgroundColor))
        }
        .frame(width: 780, height: sheetHeight)
        .clipShape(.rect(cornerRadius: 14))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(installer.renewing ? "Renew Parrot on iPhone…" : "Install on iPhone…")
        .interactiveDismissDisabled()
        .allowsQuitWhilePresented()
        .defaultFocus($focus, .appleID)
        .onChange(of: installer.prompt) { _, _ in
            code = ""
            selection = 0
        }
        .onChange(of: showsSignIn) { _, showing in
            if !showing { passwordVisible = false }
        }
        .onChange(of: installer.deletionError) { _, _ in
            resumedSignIn = false
        }
    }

    private var brandPanel: some View {
        VStack(alignment: .leading, spacing: 0) {
            Image(nsImage: NSApplication.shared.applicationIconImage)
                .resizable()
                .interpolation(.high)
                .frame(width: 88, height: 88)
                .background(.white.opacity(0.06), in: .rect(cornerRadius: 22))
                .overlay {
                    RoundedRectangle(cornerRadius: 22).strokeBorder(.white.opacity(0.25), lineWidth: 2)
                }
                .shadow(color: .black.opacity(0.3), radius: 15, y: 10)
                .accessibilityHidden(true)
            Text(installer.renewing ? "Renew Parrot\non your iPhone" : "Install Parrot\non your iPhone")
                .font(.system(size: 25, weight: .bold))
                .tracking(-0.3)
                .lineLimit(2)
                .minimumScaleFactor(0.85)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
                .padding(.top, 18)
            Text(installer.renewing
                 ? "Sign in once and Parrot renews itself."
                 : "Sign in once and Parrot installs itself, then keeps itself renewed.")
                .font(.system(size: 13.5))
                .lineSpacing(3)
                .foregroundStyle(.white.opacity(0.88))
                .padding(.top, 10)

            VStack(alignment: .leading, spacing: 11) {
                step(1, showsUSBConnection ? "iPhone plugged in" : "Unlock your iPhone and connect by USB or Wi-Fi",
                     done: showsUSBConnection)
                step(2, "Sign in with Apple ID", current: installer.prompt != nil || (showsSignIn && !installing),
                     done: installing)
                step(3, installer.renewing ? "Parrot renews" : "Parrot installs",
                     current: installing)
            }
            .padding(.top, 18)

            Spacer(minLength: 12)
            HStack(alignment: .firstTextBaseline, spacing: 7) {
                Image(systemName: "lock.fill")
                    .accessibilityHidden(true)
                Text("Your Apple ID goes only to Apple. If you choose Remember, it’s kept in this Mac’s Keychain.")
                    .lineSpacing(2)
            }
            .font(.system(size: 11.5))
            .foregroundStyle(.white.opacity(0.85))
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 30)
        .padding(.vertical, 28)
        .frame(width: 310, height: sheetHeight, alignment: .topLeading)
        .background {
            RadialGradient(stops: [
                .init(color: dark ? Color(red: 201/255, green: 72/255, blue: 47/255)
                                  : Color(red: 232/255, green: 87/255, blue: 61/255), location: 0),
                .init(color: dark ? Color(red: 168/255, green: 48/255, blue: 30/255)
                                  : installerRed, location: dark ? 0.5 : 0.45),
                .init(color: dark ? Color(red: 125/255, green: 34/255, blue: 20/255)
                                  : Color(red: 179/255, green: 48/255, blue: 29/255), location: 1)
            ], center: UnitPoint(x: 0.2, y: 0.15), startRadius: 0, endRadius: 485)
            .overlay(alignment: .topTrailing) {
                Circle().fill(.white.opacity(0.07)).frame(width: 260, height: 260).offset(x: 120, y: -90)
            }
            .overlay(alignment: .bottomLeading) {
                Circle().fill(.white.opacity(0.07)).frame(width: 180, height: 180).offset(x: -70, y: 60)
            }
            .accessibilityHidden(true)
        }
        .clipped()
    }

    private func step(_ number: Int, _ title: String, current: Bool = false, done: Bool = false) -> some View {
        let checked = done || complete
        let highlighted = checked || current
        return HStack(spacing: 10) {
            Group {
                if checked { Image(systemName: "checkmark") } else { Text(number, format: .number) }
            }
            .font(.system(size: 11.5, weight: .bold))
            .foregroundStyle(highlighted ? installerRed : .white)
            .frame(width: 22, height: 22)
            .background(.white.opacity(highlighted ? 1 : 0.18), in: Circle())
            .accessibilityHidden(true)
            Text(title).font(.system(size: 13, weight: current && !complete ? .bold : .regular))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Step \(number). \(title)")
        .accessibilityValue(checked ? "Complete" : current ? "Current step" : "")
    }

    @ViewBuilder
    private var stateContent: some View {
        if let prompt = installer.prompt {
            if case .verification = prompt { heading("Verify your sign-in") }
            if !installer.status.isEmpty { detail(installer.status) }
            challenge(prompt)
        } else if installer.busy || complete {
            heading(complete ? "Parrot is on your iPhone"
                             : (installer.renewing ? "Renewing Parrot…" : "Installing Parrot…"))
            ProgressView(value: Double(installer.progress), total: 100) {
                detail(installer.status)
            }
            .tint(installerRed)
            if complete {
                detail("If iOS asks, enable Developer Mode and trust your Apple ID in Settings.")
            }
        } else if needsRestartCheck {
            heading("Check your iPhone")
            if !installer.status.isEmpty { detail(installer.status) }
            detail("Parrot couldn’t confirm the result on your iPhone. Restart the iPhone and check whether Parrot installed. If you requested pairing, check its Wi-Fi debugging setting before retrying.")
            Button("I restarted and checked my iPhone") { installer.confirmDeviceRestart() }
                .buttonStyle(InstallerActionStyle(primary: false, dark: dark))
        } else {
            if installer.deletionError {
                if !resumedSignIn {
                    heading("Keychain")
                    if !installer.status.isEmpty { detail(installer.status) }
                }
                detail("Keychain couldn’t remove the saved password. Automatic renewal is off.")
                if !resumedSignIn {
                    Button("Return to sign in") { resumedSignIn = true }
                        .buttonStyle(InstallerActionStyle(primary: false, dark: dark))
                }
            }
            if showsSignIn { signInForm }
        }

        if (complete || installer.busy || needsRestartCheck) && installer.deletionError {
            detail("Keychain couldn’t remove the saved password. Automatic renewal is off.")
        }

        if installer.renewing && !installer.busy {
            Button(installer.deletionError ? "Retry password removal" : "Remove saved password") {
                installer.removeSavedCredentials()
            }
            .buttonStyle(InstallerActionStyle(primary: false, dark: dark))
        }
    }

    @ViewBuilder
    private var signInForm: some View {
        VStack(alignment: .leading, spacing: 5) {
            heading("Sign in")
            detail("Use the Apple ID you use on your iPhone. Your normal password works. App-specific passwords don’t.")
        }
        if showsUSBConnection {
            Label {
                Text("iPhone · connected by USB")
            } icon: {
                Circle().fill(Color(red: 47/255, green: 191/255, blue: 106/255)).frame(width: 7, height: 7)
            }
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(dark ? Color(red: 95/255, green: 214/255, blue: 143/255)
                                  : Color(red: 26/255, green: 127/255, blue: 69/255))
            .padding(.horizontal, 11)
            .padding(.vertical, 5)
            .background(dark ? Color(red: 23/255, green: 53/255, blue: 36/255)
                             : Color(red: 232/255, green: 246/255, blue: 238/255), in: Capsule())
        }
        if !installer.status.isEmpty { detail(installer.status) }
        VStack(alignment: .leading, spacing: 14) {
            field("Apple ID", focused: focus == .appleID, focusRingOpacity: 0.35) {
                TextField("", text: $installer.email, prompt: Text("name@icloud.com"))
                    .accessibilityLabel("Apple ID")
                    .textContentType(.username)
                    .focused($focus, equals: .appleID)
            }
            field("Password", focused: focus == .password || focus == .revealedPassword) {
                Group {
                    if passwordVisible {
                        TextField("", text: $installer.password)
                            .focused($focus, equals: .revealedPassword)
                    } else {
                        SecureField("", text: $installer.password)
                            .focused($focus, equals: .password)
                    }
                }
                .accessibilityLabel("Password")
                .textContentType(.password)

                Button {
                    passwordVisible.toggle()
                    focus = passwordVisible ? .revealedPassword : .password
                } label: {
                    Image(systemName: passwordVisible ? "eye.slash" : "eye")
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(passwordVisible ? "Hide password" : "Show password")
            }
        }
        .disabled(!installer.canAcceptCredentials)
        .onSubmit { installer.startManual() }

        DisclosureGroup("Advanced", isExpanded: $showingAddress) {
            VStack(alignment: .leading, spacing: 6) {
                field("iPhone's Wi-Fi address (optional)", focused: focus == .address) {
                    TextField("", text: $installer.address, prompt: Text("IP address or hostname"))
                        .accessibilityLabel("iPhone's Wi-Fi address (optional)")
                        .focused($focus, equals: .address)
                        .onSubmit { installer.saveAddress() }
                }
                detail("Only needed if Parrot can't find the iPhone on this Wi-Fi.")
                detail("Pair your iPhone with this Mac over USB first.")
                if !installer.addressIsValid {
                    detail("Enter an IP address or hostname without a port.")
                }
                Button("Save address") { installer.saveAddress() }
                    .buttonStyle(InstallerActionStyle(primary: false, dark: dark))
                    .disabled(!installer.addressIsValid || installer.normalizedAddress == installer.savedAddress)
            }
            .padding(.top, 8)
        }
        .font(.system(size: 12))
        .tint(installerRed)

        VStack(spacing: 10) {
            option("Remember for automatic renewal", caption: "Renews every 7 days while Parrot is open",
                   isOn: Binding(get: { installer.remember }, set: installer.setRemember))
                .help("For automatic renewal, keep Parrot running and keep your iPhone reachable by USB, Wi-Fi or its saved address.")
            if !installer.renewing {
                option("Set up the iPhone connection automatically",
                       caption: "Transfers the pairing file over USB", isOn: $installer.stagePairing,
                       accessibilityTitle: "Set up the iPhone connection automatically (recommended)")
                    .help("Sends Parrot its pairing file and turns on Wi-Fi debugging so Parrot can connect.")
            }
        }
    }

    private func heading(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 21, weight: .bold))
            .tracking(-0.2)
            .accessibilityAddTraits(.isHeader)
    }

    private func detail(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12.5))
            .foregroundStyle(.secondary)
            .lineSpacing(2)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func field<Content: View>(_ label: String, focused: Bool, focusRingOpacity: Double = 0.18,
                                      @ViewBuilder content: () -> Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 8)
        return VStack(alignment: .leading, spacing: 6) {
            Text(label).font(.system(size: 12, weight: .semibold)).accessibilityHidden(true)
            HStack(spacing: 6, content: content)
                .font(.system(size: 13.5))
                .textFieldStyle(.plain)
                .padding(.horizontal, 11)
                .frame(height: 34)
                .background(dark ? Color(white: 0.165) : Color(white: focused ? 1 : 0.985), in: shape)
                .overlay {
                    shape.strokeBorder(focused ? installerRed : Color(white: dark ? 0.23 : 0.82), lineWidth: 1)
                        .allowsHitTesting(false)
                }
                .overlay {
                    if focused {
                        shape.strokeBorder(installerRed.opacity(focusRingOpacity), lineWidth: 3)
                            .padding(-3)
                            .allowsHitTesting(false)
                    }
                }
        }
    }

    private func option(_ title: String, caption: String, isOn: Binding<Bool>,
                        accessibilityTitle: String? = nil) -> some View {
        Toggle(isOn: isOn) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 12.5))
                Text(caption).font(.system(size: 11)).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .toggleStyle(InstallerToggleStyle())
        .accessibilityLabel(accessibilityTitle ?? title)
        .accessibilityHint(caption)
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Button("Need help?") { showingHelp.toggle() }
                .buttonStyle(.plain)
                .accessibilityLabel("Need help?")
                .font(.system(size: 12))
                .foregroundStyle(dark ? Color(red: 1, green: 0.43, blue: 0.34) : installerRed)
                .popover(isPresented: $showingHelp, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Connect your iPhone by USB, or make sure it’s unlocked and on the same Wi-Fi as this Mac.")
                        Text("Use your usual Apple ID password.")
                        Text("Check a trusted Apple device or text messages for the verification code.")
                        Text("After installation, enable Developer Mode in Settings if asked.")
                    }
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(10)
                    .frame(width: 250, alignment: .leading)
                }
            Spacer()
            if !installer.cancelling {
                Button(complete ? "Done" : "Cancel") { installer.dismiss() }
                    .buttonStyle(InstallerActionStyle(primary: complete, dark: dark))
                    .keyboardShortcut(.cancelAction)
            }
            if showsSignIn || (canShowSignIn && needsRestartCheck) {
                Button(installer.renewing ? "Renew" : "Install") { installer.startManual() }
                    .buttonStyle(InstallerActionStyle(primary: true, dark: dark, usesFadedRedWhenDisabled: true))
                    .keyboardShortcut(installer.canStartManual ? .defaultAction : nil)
                    .disabled(!installer.canStartManual)
            }
        }
        .frame(minHeight: 30)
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
                .buttonStyle(InstallerActionStyle(primary: true, dark: dark))
                .keyboardShortcut(.defaultAction)
        case .verification(let canSubmit, let sms, let retry, let numbers):
            if retry { Text("Apple couldn’t verify the previous attempt.") }
            if canSubmit {
                Text(sms ? "Enter the six-digit code from your text message." : "Enter the six-digit code from your trusted Apple device.")
                field("Verification code", focused: focus == .code) {
                    SecureField("Verification code", text: $code)
                        .textContentType(.oneTimeCode)
                        .focused($focus, equals: .code)
                }
                Button("Verify") {
                    installer.verify("code", code: code)
                    code = ""
                }
                .buttonStyle(InstallerActionStyle(primary: true, dark: dark))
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

private struct InstallerToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button {
            configuration.isOn.toggle()
        } label: {
            HStack {
                configuration.label
                Capsule()
                    .fill(configuration.isOn ? installerRed : Color(nsColor: .systemGray))
                    .frame(width: 42, height: 20)
                    .overlay(alignment: .leading) {
                        Circle().fill(.white)
                            .frame(width: 16, height: 16)
                            .offset(x: configuration.isOn ? 24 : 2)
                    }
                    .animation(.easeInOut(duration: 0.15), value: configuration.isOn)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityRepresentation {
            Toggle(isOn: configuration.$isOn) { configuration.label }
                .toggleStyle(.switch)
        }
    }
}

private struct InstallerActionStyle: ButtonStyle {
    let primary: Bool
    let dark: Bool
    var usesFadedRedWhenDisabled = false
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 7)
        let fadedRed = primary && !enabled && usesFadedRedWhenDisabled
        let fill = primary ? installerRed.opacity(fadedRed ? 0.22 : 1) : dark ? Color(white: 0.23) : .white
        let border = primary ? Color(red: 193/255, green: 53/255, blue: 33/255).opacity(fadedRed ? 0.22 : 1)
                             : Color(white: dark ? 0.28 : 0.82)
        let labelColor: Color = fadedRed
            ? (dark ? Color(red: 1, green: 0.62, blue: 0.55) : installerRed.opacity(0.75))
            : (primary ? .white : enabled ? .primary : .secondary)
        configuration.label
            .font(.system(size: 13, weight: primary ? .semibold : .medium))
            .foregroundStyle(labelColor)
            .padding(.horizontal, primary ? 26 : 18)
            .frame(height: 30)
            .background(fill, in: shape)
            .overlay { shape.strokeBorder(border, lineWidth: 1) }
            .overlay { shape.fill(.black.opacity(configuration.isPressed ? 0.12 : 0)) }
            .opacity(primary && !enabled && !fadedRed ? 0.4 : 1)
            .contentShape(shape)
    }
}
