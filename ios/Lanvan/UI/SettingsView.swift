import SwiftUI

private enum SettingsTheme {
    static let bgSurface = Color(red: 0x12 / 255, green: 0x13 / 255, blue: 0x16 / 255)
    static let cardSurface = Color(red: 0x1b / 255, green: 0x1c / 255, blue: 0x1f / 255)
    static let primaryBlue = Color(red: 0x8a / 255, green: 0xb4 / 255, blue: 0xf8 / 255)
    static let primaryBlueTint = Color(red: 0x8a / 255, green: 0xb4 / 255, blue: 0xf8 / 255).opacity(0.12)
    static let textPrimary = Color.white
    static let textMuted = Color(red: 0x9a / 255, green: 0xa0 / 255, blue: 0xa6 / 255)
    static let borderSubtle = Color(red: 0x2b / 255, green: 0x2c / 255, blue: 0x30 / 255)
}

struct SettingsView: View {
    @Binding var useHTTPS: Bool
    @Binding var autoClearOnStop: Bool
    @Binding var keepAliveBackground: Bool
    let isServerRunning: Bool

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var showFeedbackSheet = false

    var body: some View {
        ZStack {
            SettingsTheme.bgSurface.ignoresSafeArea()

            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    // Header
                    HStack {
                        Text("Settings")
                            .font(.system(size: 18, weight: .bold))
                            .foregroundStyle(SettingsTheme.textPrimary)
                        Spacer()
                        Button {
                            dismiss()
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(SettingsTheme.textMuted)
                                .frame(width: 32, height: 32)
                        }
                    }

                    // GROUP 1: CONNECTION
                    VStack(alignment: .leading, spacing: 10) {
                        Text("CONNECTION")
                            .font(.system(size: 11, weight: .bold))
                            .tracking(0.8)
                            .foregroundStyle(SettingsTheme.primaryBlue)

                        Text("Choose how Lanvan should provide the local sharing page.")
                            .font(.system(size: 13))
                            .foregroundStyle(SettingsTheme.textMuted)

                        protocolOptionCard(
                            title: "HTTP",
                            subtitle: "Simple local connection · Default",
                            selected: !useHTTPS
                        ) {
                            useHTTPS = false
                        }

                        protocolOptionCard(
                            title: "HTTPS",
                            subtitle: "Encrypted local connection (self-signed cert)",
                            selected: useHTTPS
                        ) {
                            useHTTPS = true
                        }

                        if isServerRunning {
                            Text("Restart Lanvan to apply connection changes.")
                                .font(.system(size: 12))
                                .foregroundStyle(SettingsTheme.textMuted)
                        }
                    }

                    // GROUP 2: STORAGE
                    VStack(alignment: .leading, spacing: 10) {
                        Text("STORAGE")
                            .font(.system(size: 11, weight: .bold))
                            .tracking(0.8)
                            .foregroundStyle(SettingsTheme.primaryBlue)

                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Auto-clear storage on shutdown")
                                    .font(.system(size: 14, weight: .bold))
                                    .foregroundStyle(SettingsTheme.textPrimary)
                                Text("Automatically purge uploaded files and clipboards whenever Lanvan stops")
                                    .font(.system(size: 12))
                                    .foregroundStyle(SettingsTheme.textMuted)
                            }
                            Spacer()
                            Toggle("", isOn: $autoClearOnStop)
                                .labelsHidden()
                                .tint(SettingsTheme.primaryBlue)
                        }
                        .padding(16)
                        .background(SettingsTheme.cardSurface)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(SettingsTheme.borderSubtle, lineWidth: 1))
                    }

                    // GROUP 3: BACKGROUND BEHAVIOR
                    VStack(alignment: .leading, spacing: 8) {
                        Text("BACKGROUND OPERATION")
                            .font(.system(size: 11, weight: .bold))
                            .tracking(0.8)
                            .foregroundStyle(SettingsTheme.primaryBlue)

                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Keep Alive in Background")
                                    .font(.system(size: 14, weight: .bold))
                                    .foregroundStyle(SettingsTheme.textPrimary)
                                Text("Uses low-power location only while Lanvan is running so iOS does not suspend transfers, and stops automatically when Lanvan stops.")
                                    .font(.system(size: 12))
                                    .foregroundStyle(SettingsTheme.textMuted)
                            }
                            Spacer()
                            Toggle("", isOn: $keepAliveBackground)
                                .labelsHidden()
                                .tint(SettingsTheme.primaryBlue)
                        }
                        .padding(16)
                        .background(SettingsTheme.cardSurface)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(SettingsTheme.borderSubtle, lineWidth: 1))
                    }

                    // GROUP 4: FEEDBACK & ABOUT
                    VStack(alignment: .leading, spacing: 10) {
                        Text("FEEDBACK & ABOUT")
                            .font(.system(size: 11, weight: .bold))
                            .tracking(0.8)
                            .foregroundStyle(SettingsTheme.primaryBlue)

                        Button {
                            showFeedbackSheet = true
                        } label: {
                            HStack {
                                Image(systemName: "envelope")
                                    .foregroundStyle(SettingsTheme.primaryBlue)
                                Text("Send Feedback")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(SettingsTheme.textPrimary)
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 12))
                                    .foregroundStyle(SettingsTheme.textMuted)
                            }
                            .padding(16)
                            .background(SettingsTheme.cardSurface)
                            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(SettingsTheme.borderSubtle, lineWidth: 1))
                        }

                        Button {
                            if let url = URL(string: "https://github.com/devprobs/lanvan") {
                                openURL(url)
                            }
                        } label: {
                            HStack {
                                Image(systemName: "star.fill")
                                    .foregroundStyle(SettingsTheme.primaryBlue)
                                Text("Star Lanvan on GitHub")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(SettingsTheme.textPrimary)
                                Spacer()
                                Image(systemName: "arrow.up.right")
                                    .font(.system(size: 12))
                                    .foregroundStyle(SettingsTheme.textMuted)
                            }
                            .padding(16)
                            .background(SettingsTheme.cardSurface)
                            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(SettingsTheme.borderSubtle, lineWidth: 1))
                        }
                    }
                }
                .padding(24)
            }
        }
        .preferredColorScheme(.dark)
        .sheet(isPresented: $showFeedbackSheet) {
            SendFeedbackView(isServerRunning: isServerRunning, useHTTPS: useHTTPS)
                .preferredColorScheme(.dark)
        }
    }

    private func protocolOptionCard(
        title: String,
        subtitle: String,
        selected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .font(.system(size: 20))
                    .foregroundStyle(selected ? SettingsTheme.primaryBlue : SettingsTheme.textMuted)

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(SettingsTheme.textPrimary)
                    Text(subtitle)
                        .font(.system(size: 13))
                        .foregroundStyle(SettingsTheme.textMuted)
                        .multilineTextAlignment(.leading)
                }
                Spacer()
            }
            .padding(16)
            .background(selected ? SettingsTheme.primaryBlueTint : SettingsTheme.cardSurface)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(selected ? SettingsTheme.primaryBlue.opacity(0.6) : SettingsTheme.borderSubtle, lineWidth: 1)
            )
        }
    }
}

private struct SendFeedbackView: View {
    let isServerRunning: Bool
    let useHTTPS: Bool

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var feedbackText = ""
    @State private var includeDiagnostics = true
    @State private var copiedNotice = false

    var body: some View {
        ZStack {
            SettingsTheme.bgSurface.ignoresSafeArea()

            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    Text("Send Feedback")
                        .font(.system(size: 18, weight: .bold))
                        .foregroundStyle(SettingsTheme.textPrimary)
                    Spacer()
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(SettingsTheme.textMuted)
                            .frame(width: 32, height: 32)
                    }
                }

                ZStack(alignment: .topLeading) {
                    if feedbackText.isEmpty {
                        Text("Describe your issue or feedback...")
                            .font(.system(size: 14))
                            .foregroundStyle(SettingsTheme.textMuted)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 14)
                    }
                    TextEditor(text: $feedbackText)
                        .scrollContentBackground(.hidden)
                        .font(.system(size: 14))
                        .foregroundStyle(SettingsTheme.textPrimary)
                        .padding(8)
                }
                .frame(height: 140)
                .background(SettingsTheme.cardSurface)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(SettingsTheme.borderSubtle, lineWidth: 1))

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Include diagnostic information")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(SettingsTheme.textPrimary)
                        Text("Attaches a plain-text report with version and server state")
                            .font(.system(size: 12))
                            .foregroundStyle(SettingsTheme.textMuted)
                    }
                    Spacer()
                    Toggle("", isOn: $includeDiagnostics)
                        .labelsHidden()
                        .tint(SettingsTheme.primaryBlue)
                }
                .padding(.vertical, 4)

                Button {
                    submitFeedback()
                } label: {
                    Text("Send Feedback")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(SettingsTheme.bgSurface)
                        .frame(maxWidth: .infinity)
                        .frame(height: 48)
                        .background(SettingsTheme.primaryBlue)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }

                if copiedNotice {
                    Text("Feedback copied to clipboard (no Mail app configured).")
                        .font(.system(size: 12))
                        .foregroundStyle(SettingsTheme.primaryBlue)
                }

                Spacer()
            }
            .padding(24)
        }
        .preferredColorScheme(.dark)
    }

    private func submitFeedback() {
        let appVersion = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.1.5"
        let trimmed = feedbackText.trimmingCharacters(in: .whitespacesAndNewlines)
        let bodyText = trimmed.isEmpty ? "[Enter Your Feedback Here]" : trimmed

        var emailBody = "Hello Lanvan team,\n\n\(bodyText)\n"
        if includeDiagnostics {
            emailBody += "\n--- Diagnostics ---\n"
            emailBody += "Platform: iOS (\(UIDevice.current.systemVersion))\n"
            emailBody += "Device: \(UIDevice.current.model)\n"
            emailBody += "Lanvan version: \(appVersion)\n"
            emailBody += "Server running: \(isServerRunning ? "Yes" : "No")\n"
            emailBody += "Protocol: \(useHTTPS ? "HTTPS" : "HTTP")\n"
        }
        emailBody += "\nThank you,\nLanvan user"

        var comps = URLComponents()
        comps.scheme = "mailto"
        comps.path = "p7xckd@gmail.com"
        comps.queryItems = [
            URLQueryItem(name: "subject", value: "Lanvan Feedback"),
            URLQueryItem(name: "body", value: emailBody)
        ]

        if let url = comps.url {
            openURL(url) { accepted in
                if !accepted {
                    UIPasteboard.general.string = emailBody
                    copiedNotice = true
                } else {
                    dismiss()
                }
            }
        }
    }
}
