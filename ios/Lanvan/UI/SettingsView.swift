import SwiftUI
import UIKit
import CoreLocation
import MessageUI
#if canImport(LanvanServerCore)
import LanvanServerCore
#endif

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
    @ObservedObject var server: LanvanHTTPServer
    @ObservedObject var networkMonitor: NetworkMonitor
    @Binding var useHTTPS: Bool
    @Binding var autoClearOnStop: Bool
    @Binding var keepAliveBackground: Bool
    let isServerRunning: Bool

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var showFeedbackSheet = false
    @State private var protocolSwitchNotice: String?
    @ObservedObject private var keepAlive = BackgroundKeepAliveManager.shared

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
                            switchProtocol(toHTTPS: false)
                        }

                        protocolOptionCard(
                            title: "HTTPS",
                            subtitle: "Encrypted local connection (self-signed cert)",
                            selected: useHTTPS
                        ) {
                            switchProtocol(toHTTPS: true)
                        }

                        if let protocolSwitchNotice {
                            Text(protocolSwitchNotice)
                                .font(.system(size: 12))
                                .foregroundStyle(SettingsTheme.primaryBlue)
                        } else if isServerRunning {
                            Text("Switching protocol will stop the running server.")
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

                        VStack(alignment: .leading, spacing: 8) {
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

                            if keepAliveBackground {
                                if keepAlive.isActive {
                                    Text("Status: Active (location keep-alive running)")
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(Color(red: 0x81 / 255, green: 0xc9 / 255, blue: 0x95 / 255))
                                } else if keepAlive.authorizationStatus == .denied || keepAlive.authorizationStatus == .restricted {
                                    Button {
                                        if let url = URL(string: UIApplication.openSettingsURLString) {
                                            openURL(url)
                                        }
                                    } label: {
                                        Text("Location permission denied — tap to open iOS Settings")
                                            .font(.system(size: 11, weight: .semibold))
                                            .foregroundStyle(Color(red: 0xfd / 255, green: 0xd6 / 255, blue: 0x63 / 255))
                                    }
                                    .buttonStyle(.plain)
                                } else if !isServerRunning {
                                    Text("Status: Armed (will start when Lanvan runs)")
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(SettingsTheme.textMuted)
                                } else {
                                    Text("Status: Waiting for iOS Location permission...")
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(Color(red: 0xfd / 255, green: 0xd6 / 255, blue: 0x63 / 255))
                                }
                            }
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
            SendFeedbackView(
                server: server,
                networkMonitor: networkMonitor,
                isServerRunning: isServerRunning,
                useHTTPS: useHTTPS
            )
            .preferredColorScheme(.dark)
        }
    }

    private func switchProtocol(toHTTPS target: Bool) {
        guard useHTTPS != target else { return }
        useHTTPS = target
        if server.lifecycleState == .running || server.lifecycleState == .starting {
            Task {
                await server.stop()
                await MainActor.run {
                    protocolSwitchNotice = "Server stopped. Start Lanvan to serve over \(target ? "HTTPS" : "HTTP")."
                }
            }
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

private struct PreparedFeedbackPayload: Identifiable {
    let id = UUID()
    let body: String
    let attachmentData: Data?
    let attachmentURL: URL?
}

private struct SendFeedbackView: View {
    @ObservedObject var server: LanvanHTTPServer
    @ObservedObject var networkMonitor: NetworkMonitor
    let isServerRunning: Bool
    let useHTTPS: Bool

    @Environment(\.dismiss) private var dismiss
    @State private var feedbackText = ""
    @State private var includeDiagnostics = true
    @State private var mailPayload: PreparedFeedbackPayload?
    @State private var sharePayload: PreparedFeedbackPayload?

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

                Spacer()
            }
            .padding(24)
        }
        .preferredColorScheme(.dark)
        .sheet(item: $mailPayload) { payload in
            MailComposeRepresentable(
                recipient: "p7xckd@gmail.com",
                subject: "Lanvan Feedback",
                body: payload.body,
                attachmentData: payload.attachmentData,
                attachmentFilename: "lanvan-diagnostic-report.txt"
            ) {
                dismiss()
            }
        }
        .sheet(item: $sharePayload) { payload in
            ActivityShareRepresentable(
                subject: "Lanvan Feedback",
                body: payload.body,
                attachmentURL: payload.attachmentURL
            )
        }
    }

    private func buildPayload() -> PreparedFeedbackPayload {
        let appVersion = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.1.5"
        let trimmed = feedbackText.trimmingCharacters(in: .whitespacesAndNewlines)
        let bodyText = trimmed.isEmpty ? "[Enter Your Feedback Here]" : trimmed

        var emailBody = "Hello Lanvan team,\n\n\(bodyText)\n"
        var attachmentData: Data?
        var attachmentURL: URL?

        if includeDiagnostics {
            let paths = server.storagePaths
            let net = networkMonitor.refreshNow()
            let uploadsSize = paths.directoryBytes(paths.uploadsDir)
            let versionsSize = paths.directoryBytes(paths.versionsDir)
            let tempSize = paths.directoryBytes(paths.tempChunksDir)
            let clipSize = paths.directoryBytes(paths.clipboardDir)
            let freeDisk = paths.freeDiskSpaceBytes().map {
                ByteCountFormatter.string(fromByteCount: $0, countStyle: .file)
            } ?? "Unknown"
            let wsStats = server.webSocketHub.connectionStats()
            let logs = DiagnosticLogger.shared.recentLines(limit: 60)
            let logText = logs.isEmpty ? "(no logs recorded yet)" : logs.joined(separator: "\n")

            let report = """
            Lanvan iOS Diagnostic Report
            Generated: \(ISO8601DateFormatter().string(from: Date()))
            Platform: iOS (\(UIDevice.current.systemVersion))
            Device: \(UIDevice.current.model)
            Lanvan version: \(appVersion)
            Server state: \(server.lifecycleState.rawValue) (running=\(isServerRunning ? "Yes" : "No"))
            Protocol: \(useHTTPS ? "HTTPS" : "HTTP") | Port: \(server.boundPort)
            Last server error: \(server.lastError ?? "None")
            Network: transport=\(net.transport), ip=\(net.ipAddress ?? "nil"), iface=\(net.interfaceName ?? "nil"), reason=\(net.reason)
            Storage: uploads=\(ByteCountFormatter.string(fromByteCount: uploadsSize, countStyle: .file)), versions=\(ByteCountFormatter.string(fromByteCount: versionsSize, countStyle: .file)), temp_chunks=\(ByteCountFormatter.string(fromByteCount: tempSize, countStyle: .file)), clipboard=\(ByteCountFormatter.string(fromByteCount: clipSize, countStyle: .file))
            Free disk space: \(freeDisk)
            WebSockets: file_events=\(wsStats["file_events"] ?? 0), clipboard=\(wsStats["clipboard"] ?? 0), upload_status=\(wsStats["upload_status"] ?? 0), ui_events=\(wsStats["ui_events"] ?? 0)

            --- Recent App & Server Logs ---
            \(logText)
            """
            emailBody += "\nI've attached a diagnostic report (`lanvan-diagnostic-report.txt`).\n"
            let data = Data(report.utf8)
            attachmentData = data
            let tmpURL = FileManager.default.temporaryDirectory.appendingPathComponent("lanvan-diagnostic-report.txt")
            try? data.write(to: tmpURL, options: .atomic)
            attachmentURL = tmpURL
        }

        emailBody += "\nThank you,\nLanvan user"
        return PreparedFeedbackPayload(body: emailBody, attachmentData: attachmentData, attachmentURL: attachmentURL)
    }

    private func submitFeedback() {
        let payload = buildPayload()
        if MFMailComposeViewController.canSendMail() {
            mailPayload = payload
        } else {
            sharePayload = payload
        }
    }
}

private struct MailComposeRepresentable: UIViewControllerRepresentable {
    let recipient: String
    let subject: String
    let body: String
    let attachmentData: Data?
    let attachmentFilename: String
    let onFinish: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onFinish: onFinish)
    }

    func makeUIViewController(context: Context) -> MFMailComposeViewController {
        let vc = MFMailComposeViewController()
        vc.mailComposeDelegate = context.coordinator
        vc.setToRecipients([recipient])
        vc.setSubject(subject)
        vc.setMessageBody(body, isHTML: false)
        if let attachmentData {
            vc.addAttachmentData(attachmentData, mimeType: "text/plain", fileName: attachmentFilename)
        }
        return vc
    }

    func updateUIViewController(_ uiViewController: MFMailComposeViewController, context: Context) {}

    final class Coordinator: NSObject, MFMailComposeViewControllerDelegate {
        let onFinish: () -> Void
        init(onFinish: @escaping () -> Void) { self.onFinish = onFinish }
        func mailComposeController(_ controller: MFMailComposeViewController, didFinishWith result: MFMailComposeResult, error: Error?) {
            controller.dismiss(animated: true) {
                self.onFinish()
            }
        }
    }
}

private struct ActivityShareRepresentable: UIViewControllerRepresentable {
    let subject: String
    let body: String
    let attachmentURL: URL?

    func makeUIViewController(context: Context) -> UIActivityViewController {
        var items: [Any] = [body]
        if let attachmentURL {
            items.append(attachmentURL)
        }
        let vc = UIActivityViewController(activityItems: items, applicationActivities: nil)
        vc.setValue(subject, forKey: "subject")
        return vc
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
