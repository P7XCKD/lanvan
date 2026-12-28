import SwiftUI
import UIKit
import PhotosUI
import UniformTypeIdentifiers
#if canImport(LanvanServerCore)
import LanvanServerCore
#endif

private enum LanvanTheme {
    static let bgSurface = Color(red: 0x12 / 255, green: 0x13 / 255, blue: 0x16 / 255)
    static let cardSurface = Color(red: 0x1b / 255, green: 0x1c / 255, blue: 0x1f / 255)
    static let cardSurfaceSub = Color(red: 0x24 / 255, green: 0x25 / 255, blue: 0x28 / 255)
    static let headerSurface = Color(red: 0x16 / 255, green: 0x17 / 255, blue: 0x1a / 255)
    static let primaryBlue = Color(red: 0x8a / 255, green: 0xb4 / 255, blue: 0xf8 / 255)
    static let primaryBlueTint = Color(red: 0x8a / 255, green: 0xb4 / 255, blue: 0xf8 / 255).opacity(0.14)
    static let textPrimary = Color.white
    static let textSecondary = Color(red: 0xe8 / 255, green: 0xea / 255, blue: 0xed / 255)
    static let textMuted = Color(red: 0x9a / 255, green: 0xa0 / 255, blue: 0xa6 / 255)
    static let borderSubtle = Color(red: 0x2b / 255, green: 0x2c / 255, blue: 0x30 / 255)
    static let borderOutline = Color(red: 0x3c / 255, green: 0x40 / 255, blue: 0x43 / 255)
    static let warningAmber = Color(red: 0xf9 / 255, green: 0xab / 255, blue: 0x00 / 255)
    static let warningAmberTint = Color(red: 0xf9 / 255, green: 0xab / 255, blue: 0x00 / 255).opacity(0.12)
    static let dangerRed = Color(red: 0x8c / 255, green: 0x1d / 255, blue: 0x18 / 255)
    static let dangerRedText = Color(red: 0xf2 / 255, green: 0xb8 / 255, blue: 0xb5 / 255)
}

struct DashboardView: View {
    @ObservedObject var server: LanvanHTTPServer
    @ObservedObject var networkMonitor: NetworkMonitor

    @Environment(\.openURL) private var openURL

    @AppStorage("lanvan_use_https") private var useHTTPS = false
    @AppStorage("lanvan_auto_clear") private var autoClearOnStop = false
    @AppStorage("lanvan_keep_alive_bg") private var keepAliveBackground = false

    @State private var showSettings = false
    @State private var showWebPortal = false
    @State private var showStorageManager = false
    @State private var showFileImporter = false
    @State private var selectedPhotoItems: [PhotosPickerItem] = []
    @State private var storageBytes: Int64 = 0
    @State private var alertMessage: String?
    @State private var importStatusMessage: String?
    @State private var isImporting = false
    @State private var importProgress: Double = 0
    @State private var copiedAddress = false
    @State private var storageTimer: Timer?

    private var isRunning: Bool { server.lifecycleState == .running }
    private var isBusy: Bool { server.lifecycleState == .starting || server.lifecycleState == .stopping }

    private var lanURLString: String? {
        let scheme = server.isHTTPS ? "https" : "http"
        guard let host = networkMonitor.state.ipAddress else { return nil }
        return "\(scheme)://\(host):\(server.boundPort)"
    }

    private var localPortalURL: URL? {
        let scheme = server.isHTTPS ? "https" : "http"
        return URL(string: "\(scheme)://127.0.0.1:\(server.boundPort)/")
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar

            ScrollView {
                VStack(spacing: 16) {
                    if !isRunning && !networkMonitor.state.available {
                        stoppedNetworkWarningCard
                    }

                    if isRunning {
                        if networkMonitor.state.available && networkMonitor.state.ipAddress != nil {
                            runningConnectedCard
                        } else {
                            runningDegradedCard
                        }
                        quickImportCard
                    } else {
                        stoppedServerCard
                    }

                    storageCard
                    supportCard
                }
                .padding(20)
            }
        }
        .background(LanvanTheme.bgSurface.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .sheet(isPresented: $showSettings) {
            SettingsView(
                server: server,
                networkMonitor: networkMonitor,
                useHTTPS: $useHTTPS,
                autoClearOnStop: $autoClearOnStop,
                keepAliveBackground: $keepAliveBackground,
                isServerRunning: isRunning || isBusy
            )
            .preferredColorScheme(.dark)
        }
        .sheet(isPresented: $showWebPortal) {
            if let localURL = localPortalURL {
                OptionalWebPortalView(url: localURL)
                    .preferredColorScheme(.dark)
            }
        }
        .sheet(isPresented: $showStorageManager) {
            StorageManagementView(
                server: server,
                autoClearOnStop: $autoClearOnStop,
                onRefresh: refreshStorageUsage
            )
            .preferredColorScheme(.dark)
        }
        .sheet(isPresented: $showFileImporter) {
            DocumentPickerRepresentable { urls in
                handlePickedDocumentCopies(urls)
            }
        }
        .onChange(of: selectedPhotoItems) { newItems in
            guard !newItems.isEmpty else { return }
            handleSelectedPhotos(newItems)
        }
        .alert("Server Notice", isPresented: Binding(
            get: { alertMessage != nil },
            set: { if !$0 { alertMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(alertMessage ?? "")
        }
        .onChange(of: server.lifecycleState) { state in
            if state == .running && keepAliveBackground {
                BackgroundKeepAliveManager.shared.start()
            } else {
                BackgroundKeepAliveManager.shared.stop()
            }
        }
        .onChange(of: keepAliveBackground) { enabled in
            if enabled && server.lifecycleState == .running {
                BackgroundKeepAliveManager.shared.start()
            } else {
                BackgroundKeepAliveManager.shared.stop()
            }
        }
        .onAppear {
            _ = networkMonitor.refreshNow()
            refreshStorageUsage()
            startStoragePolling()
        }
        .onDisappear {
            storageTimer?.invalidate()
            storageTimer = nil
        }
        .onChange(of: showStorageManager) { isOpen in
            if !isOpen {
                refreshStorageUsage()
            }
        }
    }

    // MARK: - Header Bar (Matches Android header_bar)

    private var headerBar: some View {
        HStack(spacing: 12) {
            Text("Lanvan")
                .font(.system(size: 20, weight: .bold))
                .foregroundStyle(LanvanTheme.textPrimary)

            Spacer()

            HStack(spacing: 6) {
                Circle()
                    .fill(statusDotColor)
                    .frame(width: 8, height: 8)
                Text(headerStatusLabel)
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(isRunning ? LanvanTheme.primaryBlue : LanvanTheme.textMuted)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(isRunning ? LanvanTheme.primaryBlueTint : LanvanTheme.cardSurfaceSub)
            .clipShape(Capsule())
            .overlay(
                Capsule().stroke(isRunning ? LanvanTheme.primaryBlue.opacity(0.35) : LanvanTheme.borderSubtle, lineWidth: 1)
            )

            Button {
                showSettings = true
            } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 18))
                    .foregroundStyle(LanvanTheme.textPrimary)
                    .frame(width: 36, height: 36)
            }
            .accessibilityLabel("Settings Menu")
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .background(LanvanTheme.headerSurface)
        .overlay(
            Rectangle()
                .fill(LanvanTheme.borderSubtle)
                .frame(height: 1),
            alignment: .bottom
        )
    }

    private var headerStatusLabel: String {
        switch server.lifecycleState {
        case .running: return "Running"
        case .starting: return "Starting"
        case .stopping: return "Stopping"
        case .error: return "Error"
        case .stopped: return "Stopped"
        }
    }

    private var statusDotColor: Color {
        switch server.lifecycleState {
        case .running: return LanvanTheme.primaryBlue
        case .starting, .stopping: return LanvanTheme.warningAmber
        case .error: return LanvanTheme.dangerRedText
        case .stopped: return LanvanTheme.textMuted
        }
    }

    // MARK: - State 0: Stopped + No Network Card

    private var stoppedNetworkWarningCard: some View {
        HStack(alignment: .center, spacing: 14) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 22))
                .foregroundStyle(LanvanTheme.warningAmber)

            VStack(alignment: .leading, spacing: 2) {
                Text("No network connection")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(LanvanTheme.warningAmber)
                Text("Connect to Wi-Fi or enable a hotspot before starting Lanvan.")
                    .font(.system(size: 12))
                    .foregroundStyle(LanvanTheme.textMuted)
            }
            Spacer()
        }
        .padding(16)
        .background(LanvanTheme.cardSurface)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(LanvanTheme.borderSubtle, lineWidth: 1))
    }

    // MARK: - State 1: Stopped Card

    private var stoppedServerCard: some View {
        VStack(spacing: 18) {
            Text("Start Lanvan to share files with devices on your local network.")
                .font(.system(size: 14))
                .foregroundStyle(LanvanTheme.textMuted)
                .multilineTextAlignment(.center)
                .lineSpacing(4)

            if let err = server.lastError, server.lifecycleState == .error {
                Text(err)
                    .font(.system(size: 12))
                    .foregroundStyle(LanvanTheme.dangerRedText)
                    .multilineTextAlignment(.center)
            }

            Button {
                toggleServer()
            } label: {
                HStack(spacing: 8) {
                    if isBusy {
                        ProgressView().tint(LanvanTheme.bgSurface)
                    } else {
                        Image(systemName: "play.fill")
                            .font(.system(size: 13))
                    }
                    Text("Start Lanvan")
                        .font(.system(size: 14, weight: .bold))
                }
                .foregroundStyle(LanvanTheme.bgSurface)
                .frame(maxWidth: .infinity)
                .frame(height: 48)
                .background(LanvanTheme.primaryBlue)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .disabled(isBusy)
        }
        .padding(24)
        .background(LanvanTheme.cardSurface)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(LanvanTheme.borderSubtle, lineWidth: 1))
    }

    // MARK: - State 2: Running + Connected Card

    private var runningConnectedCard: some View {
        VStack(spacing: 14) {
            Text("Your files are available on this network.")
                .font(.system(size: 14))
                .foregroundStyle(LanvanTheme.textMuted)
                .multilineTextAlignment(.center)

            if let lanURLString {
                QRCodeView(content: lanURLString)
                    .frame(width: 192, height: 192)
                    .padding(8)
                    .background(Color.white)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .onTapGesture {
                        openInDefaultBrowser()
                    }

                Text("Scan to connect")
                    .font(.system(size: 12))
                    .foregroundStyle(LanvanTheme.textMuted)

                Button {
                    openInDefaultBrowser()
                } label: {
                    Text(lanURLString)
                        .font(.system(size: 16, weight: .bold, design: .monospaced))
                        .foregroundStyle(LanvanTheme.primaryBlue)
                }
            } else {
                Text("No LAN address is available yet. Reconnect to Wi-Fi or enable a hotspot.")
                    .font(.system(size: 13))
                    .foregroundStyle(LanvanTheme.warningAmber)
                    .multilineTextAlignment(.center)
            }

            if server.bonjourError != nil {
                Text("Nearby-device discovery failed. Use the IP address above and check Lanvan's Local Network permission in iOS Settings.")
                    .font(.system(size: 11))
                    .foregroundStyle(LanvanTheme.warningAmber)
                    .multilineTextAlignment(.center)
            }

            Text("If another device cannot reach this URL, enable Local Network for Lanvan / LiveContainer in iOS Settings.")
                .font(.system(size: 11))
                .foregroundStyle(LanvanTheme.textMuted)
                .multilineTextAlignment(.center)

            HStack(spacing: 12) {
                Button {
                    guard let lanURLString else { return }
                    UIPasteboard.general.string = lanURLString
                    copiedAddress = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        copiedAddress = false
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: copiedAddress ? "checkmark" : "doc.on.doc")
                        Text(copiedAddress ? "Copied" : "Copy")
                    }
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(LanvanTheme.textPrimary)
                    .frame(maxWidth: .infinity)
                    .frame(height: 46)
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(LanvanTheme.borderOutline, lineWidth: 1)
                    )
                }

                Button {
                    toggleServer()
                } label: {
                    Text("Stop Lanvan")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(LanvanTheme.dangerRedText)
                        .frame(maxWidth: .infinity)
                        .frame(height: 46)
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .stroke(LanvanTheme.dangerRed, lineWidth: 1)
                        )
                }
                .disabled(isBusy)
            }
        }
        .padding(24)
        .background(LanvanTheme.cardSurface)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(LanvanTheme.borderSubtle, lineWidth: 1))
    }

    // MARK: - State 3: Running + Network Degraded Card

    private var runningDegradedCard: some View {
        VStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(LanvanTheme.warningAmberTint)
                    .frame(width: 48, height: 48)
                Image(systemName: "wifi.slash")
                    .font(.system(size: 20))
                    .foregroundStyle(LanvanTheme.warningAmber)
            }

            Text("Network unavailable")
                .font(.system(size: 18, weight: .bold))
                .foregroundStyle(LanvanTheme.textPrimary)

            Text("Lanvan is still running, but other devices cannot connect right now. Reconnect to Wi-Fi or enable a hotspot to resume sharing.")
                .font(.system(size: 13))
                .foregroundStyle(LanvanTheme.textMuted)
                .multilineTextAlignment(.center)
                .lineSpacing(3)

            Text("Your files are safe.")
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(LanvanTheme.primaryBlue)

            Button {
                showWebPortal = true
            } label: {
                Text("Open Local Portal (127.0.0.1)")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(LanvanTheme.warningAmber)
                    .frame(maxWidth: .infinity)
                    .frame(height: 46)
                    .background(LanvanTheme.warningAmberTint)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(LanvanTheme.warningAmber.opacity(0.45), lineWidth: 1)
                    )
            }

            Button {
                toggleServer()
            } label: {
                Text("Stop Lanvan")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(LanvanTheme.textPrimary)
                    .frame(maxWidth: .infinity)
                    .frame(height: 46)
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(LanvanTheme.borderOutline, lineWidth: 1)
                    )
            }
            .disabled(isBusy)
        }
        .padding(24)
        .background(LanvanTheme.cardSurface)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(LanvanTheme.warningAmber.opacity(0.4), lineWidth: 1))
    }

    // MARK: - Share From iPhone Card

    private var quickImportCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("SHARE FROM IPHONE")
                .font(.system(size: 11, weight: .bold))
                .tracking(0.8)
                .foregroundStyle(LanvanTheme.primaryBlue)

            HStack(spacing: 12) {
                Button {
                    showFileImporter = true
                } label: {
                    Label("Add Files", systemImage: "folder.badge.plus")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(LanvanTheme.textPrimary)
                        .frame(maxWidth: .infinity)
                        .frame(height: 44)
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .stroke(LanvanTheme.borderOutline, lineWidth: 1)
                        )
                }
                .disabled(isImporting)

                PhotosPicker(
                    selection: $selectedPhotoItems,
                    maxSelectionCount: 20,
                    matching: .any(of: [.images, .videos])
                ) {
                    Label("Add Photos", systemImage: "photo.on.rectangle.angled")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(LanvanTheme.textPrimary)
                        .frame(maxWidth: .infinity)
                        .frame(height: 44)
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .stroke(LanvanTheme.borderOutline, lineWidth: 1)
                        )
                }
                .disabled(isImporting)
            }

            if isImporting {
                VStack(alignment: .leading, spacing: 6) {
                    ProgressView(value: importProgress)
                        .tint(LanvanTheme.primaryBlue)
                    if let importStatusMessage {
                        HStack(spacing: 6) {
                            ProgressView()
                                .scaleEffect(0.75)
                                .tint(LanvanTheme.primaryBlue)
                            Text(importStatusMessage)
                                .font(.system(size: 12))
                                .foregroundStyle(LanvanTheme.textMuted)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                }
                .padding(.top, 2)
            } else if let importStatusMessage {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(LanvanTheme.primaryBlue)
                    Text(importStatusMessage)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(LanvanTheme.primaryBlue)
                }
                .padding(.top, 2)
            }
        }
        .padding(20)
        .background(LanvanTheme.cardSurface)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(LanvanTheme.borderSubtle, lineWidth: 1))
    }

    // MARK: - Storage Card (Matches Android STORAGE card)

    private var storageCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("STORAGE")
                .font(.system(size: 11, weight: .bold))
                .tracking(0.8)
                .foregroundStyle(LanvanTheme.primaryBlue)

            Text(storageBytes == 0 ? "0.00 MB" : ByteCountFormatter.string(fromByteCount: storageBytes, countStyle: .file))
                .font(.system(size: 20, weight: .bold))
                .foregroundStyle(LanvanTheme.textSecondary)

            Text("Uploaded files & clipboard history")
                .font(.system(size: 12))
                .foregroundStyle(LanvanTheme.textMuted)
                .padding(.bottom, 10)

            Button {
                showStorageManager = true
            } label: {
                Label("Manage Storage", systemImage: "internaldrive")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(LanvanTheme.primaryBlue)
                    .frame(maxWidth: .infinity)
                    .frame(height: 46)
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(LanvanTheme.primaryBlue, lineWidth: 1)
                    )
            }
        }
        .padding(20)
        .background(LanvanTheme.cardSurface)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(LanvanTheme.borderSubtle, lineWidth: 1))
    }

    // MARK: - Support Card (Matches Android SUPPORT card)

    private var supportCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("SUPPORT")
                .font(.system(size: 11, weight: .bold))
                .tracking(0.8)
                .foregroundStyle(LanvanTheme.primaryBlue)

            Text("Enjoying Lanvan?")
                .font(.system(size: 16, weight: .bold))
                .foregroundStyle(LanvanTheme.textSecondary)

            Text("Every star represents trust and appreciation for Lanvan.")
                .font(.system(size: 12))
                .foregroundStyle(LanvanTheme.textMuted)
                .padding(.bottom, 10)

            Link(destination: URL(string: "https://github.com/devprobs/lanvan")!) {
                Label("Star on GitHub", systemImage: "heart")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(LanvanTheme.textPrimary)
                    .frame(maxWidth: .infinity)
                    .frame(height: 46)
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .stroke(LanvanTheme.borderOutline, lineWidth: 1)
                    )
            }
        }
        .padding(20)
        .background(LanvanTheme.cardSurface)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(LanvanTheme.borderSubtle, lineWidth: 1))
    }

    // MARK: - Actions

    private func toggleServer() {
        Task {
            if isRunning {
                await server.stop()
                if autoClearOnStop {
                    clearStorage()
                }
            } else {
                do {
                    try await server.start(port: 5000, useTLS: useHTTPS, enableBonjour: true)
                } catch {
                    alertMessage = error.localizedDescription
                }
            }
            refreshStorageUsage()
        }
    }

    private func refreshStorageUsage() {
        let paths = server.storagePaths
        DispatchQueue.global(qos: .utility).async {
            let bytes = paths.totalStorageBytes()
            DispatchQueue.main.async {
                self.storageBytes = bytes
            }
        }
    }

    private func startStoragePolling() {
        storageTimer?.invalidate()
        storageTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { _ in
            if isRunning {
                refreshStorageUsage()
            }
        }
    }

    private func clearStorage() {
        _ = server.fileService.clearAll()
        _ = server.clipboardStore.clearAll()
        refreshStorageUsage()
    }

    private func openInDefaultBrowser() {
        guard let lanURLString, let url = URL(string: lanURLString) else {
            alertMessage = "No LAN address is available. Reconnect to Wi-Fi or enable a hotspot, then try again."
            return
        }
        openURL(url)
    }

    private func handlePickedDocumentCopies(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        try? server.storagePaths.ensureDirectoriesExist()
        isImporting = true
        importProgress = 0
        importStatusMessage = "Preparing \(urls.count) file(s)..."

        Task.detached(priority: .userInitiated) {
            var addedNames: [String] = []
            var lastErr: String?
            let total = urls.count

            for (idx, url) in urls.enumerated() {
                let safeName = FileService.sanitizeFilename(url.lastPathComponent)
                let finalName = safeName.isEmpty ? "imported_\(Int(Date().timeIntervalSince1970))" : safeName
                await MainActor.run {
                    importStatusMessage = "Adding \(idx + 1)/\(total): \(finalName)"
                    importProgress = Double(idx) / Double(total)
                }
                let staging = server.storagePaths.tempChunksDir.appendingPathComponent("imp_\(UUID().uuidString)_\(finalName)")
                do {
                    if FileManager.default.fileExists(atPath: staging.path) {
                        try FileManager.default.removeItem(at: staging)
                    }
                    try FileManager.default.copyItem(at: url, to: staging)
                    let (ok, _) = server.versionStore.createVersionTransaction(
                        targetDir: "",
                        filename: finalName,
                        incomingFileURL: staging,
                        uploadedBy: "ios_picker",
                        changeType: "uploaded",
                        mimeType: Router.mimeType(for: URL(fileURLWithPath: finalName).pathExtension)
                    )
                    if ok {
                        addedNames.append(finalName)
                    } else {
                        try? FileManager.default.removeItem(at: staging)
                    }
                } catch {
                    lastErr = error.localizedDescription
                    try? FileManager.default.removeItem(at: staging)
                }
                await MainActor.run {
                    importProgress = Double(idx + 1) / Double(total)
                }
            }

            if !addedNames.isEmpty {
                server.webSocketHub.notifyFileListUpdated(files: addedNames)
                server.webSocketHub.broadcastFileEvent(action: "upload", targetDir: "", path: addedNames.joined(separator: ", "))
            }
            await MainActor.run {
                isImporting = false
                if !addedNames.isEmpty {
                    importStatusMessage = "Added \(addedNames.count) file(s) to Lanvan."
                } else {
                    importStatusMessage = lastErr.map { "Could not import file: \($0)" } ?? "No files imported."
                }
                refreshStorageUsage()
            }
        }
    }

    private func handleSelectedPhotos(_ items: [PhotosPickerItem]) {
        isImporting = true
        importProgress = 0
        importStatusMessage = "Preparing \(items.count) photo(s)/video(s)..."

        Task.detached(priority: .userInitiated) {
            try? server.storagePaths.ensureDirectoriesExist()
            var addedNames: [String] = []
            let total = items.count
            for (idx, item) in items.enumerated() {
                await MainActor.run {
                    importStatusMessage = "Adding photo/video \(idx + 1)/\(total)..."
                    importProgress = Double(idx) / Double(total)
                }
                do {
                    guard let picked = try await item.loadTransferable(type: PickedMediaFile.self) else { continue }
                    let ext = picked.url.pathExtension.isEmpty
                        ? (item.supportedContentTypes.first?.preferredFilenameExtension ?? "jpg")
                        : picked.url.pathExtension
                    let name = "photo_\(Int(Date().timeIntervalSince1970))_\(idx + 1).\(ext)"
                    let staging = server.storagePaths.tempChunksDir.appendingPathComponent("photo_\(UUID().uuidString).\(ext)")
                    if FileManager.default.fileExists(atPath: staging.path) {
                        try FileManager.default.removeItem(at: staging)
                    }
                    try FileManager.default.moveItem(at: picked.url, to: staging)
                    let (ok, _) = server.versionStore.createVersionTransaction(
                        targetDir: "",
                        filename: name,
                        incomingFileURL: staging,
                        uploadedBy: "ios_photos",
                        changeType: "uploaded",
                        mimeType: Router.mimeType(for: ext)
                    )
                    if ok {
                        addedNames.append(name)
                    } else {
                        try? FileManager.default.removeItem(at: staging)
                    }
                } catch {
                    DiagnosticLogger.shared.log("PHOTOS", "Failed to import photo item: \(error.localizedDescription)")
                    continue
                }
                await MainActor.run {
                    importProgress = Double(idx + 1) / Double(total)
                }
            }
            if !addedNames.isEmpty {
                server.webSocketHub.notifyFileListUpdated(files: addedNames)
                server.webSocketHub.broadcastFileEvent(action: "upload", targetDir: "", path: addedNames.joined(separator: ", "))
            }
            await MainActor.run {
                selectedPhotoItems = []
                isImporting = false
                importStatusMessage = addedNames.isEmpty ? "No photos imported." : "Added \(addedNames.count) photo(s)/video(s) to Lanvan."
                refreshStorageUsage()
            }
        }
    }
}

private struct PickedMediaFile: Transferable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .item) { item in
            SentTransferredFile(item.url)
        } importing: { received in
            let ext = received.file.pathExtension.isEmpty ? "bin" : received.file.pathExtension
            let dest = FileManager.default.temporaryDirectory
                .appendingPathComponent("lanvan_pick_\(UUID().uuidString).\(ext)")
            try FileManager.default.copyItem(at: received.file, to: dest)
            return Self(url: dest)
        }
    }
}

private struct DocumentPickerRepresentable: UIViewControllerRepresentable {
    let onPick: ([URL]) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick)
    }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
        picker.allowsMultipleSelection = true
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: ([URL]) -> Void
        init(onPick: @escaping ([URL]) -> Void) { self.onPick = onPick }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            onPick(urls)
        }
    }
}
