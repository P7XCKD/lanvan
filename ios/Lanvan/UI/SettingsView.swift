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
    let isServerRunning: Bool

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var showProtocolNotice = false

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
                            subtitle: "Encrypted local connection (HTTP fallback active on iOS)",
                            selected: useHTTPS
                        ) {
                            useHTTPS = true
                            showProtocolNotice = true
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

                        Text("Keep Lanvan open in the foreground during large transfers. The screen stays awake automatically while Lanvan is running.")
                            .font(.system(size: 12))
                            .foregroundStyle(SettingsTheme.textMuted)
                            .padding(16)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(SettingsTheme.cardSurface)
                            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }

                    // GROUP 4: SUPPORT
                    VStack(alignment: .leading, spacing: 8) {
                        Text("ABOUT")
                            .font(.system(size: 11, weight: .bold))
                            .tracking(0.8)
                            .foregroundStyle(SettingsTheme.primaryBlue)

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
        .alert("HTTPS on iOS", isPresented: $showProtocolNotice) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("TLS certificate serving is not yet bundled in the unsigned iOS build; Lanvan will continue serving over local HTTP on port 5000.")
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
