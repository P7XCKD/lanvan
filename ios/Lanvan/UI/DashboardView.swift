import SwiftUI
import PhotosUI
import UniformTypeIdentifiers
#if canImport(LanvanServerCore)
import LanvanServerCore
#endif

struct DashboardView: View {
    @ObservedObject var server: LanvanHTTPServer
    @ObservedObject var networkMonitor: NetworkMonitor

    @AppStorage("lanvan_port") private var portText = "5000"
    @AppStorage("lanvan_auto_clear") private var autoClearOnStop = false

    @State private var showSettings = false
    @State private var showWebPortal = false
    @State private var showStorageManager = false
    @State private var showFileImporter = false
    @State private var selectedPhotoItems: [PhotosPickerItem] = []
    @State private var storageBytes: Int64 = 0
    @State private var alertMessage: String?
    @State private var importStatusMessage: String?

    private var isRunning: Bool { server.lifecycleState == .running }
    private var isBusy: Bool { server.lifecycleState == .starting || server.lifecycleState == .stopping }

    private var lanURLString: String {
        let host = networkMonitor.state.ipAddress ?? "127.0.0.1"
        return "http://\(host):\(server.boundPort)"
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    statusCard
                    if isRunning {
                        connectionCard
                    }
                    quickImportCard
                    storageCard
                    backgroundNoticeCard
                }
                .padding()
            }
            .navigationTitle("Lanvan")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showSettings = true
                    } label: {
                        Image(systemName: "gearshape")
                    }
                }
            }
            .sheet(isPresented: $showSettings) {
                SettingsView(
                    portText: $portText,
                    autoClearOnStop: $autoClearOnStop,
                    isServerRunning: isRunning || isBusy,
                    onClearStorage: clearStorage
                )
            }
            .sheet(isPresented: $showWebPortal) {
                if let localURL = URL(string: "http://127.0.0.1:\(server.boundPort)/") {
                    OptionalWebPortalView(url: localURL)
                }
            }
            .sheet(isPresented: $showStorageManager) {
                StorageManagementView(server: server, onRefresh: refreshStorageUsage)
            }
            .fileImporter(
                isPresented: $showFileImporter,
                allowedContentTypes: [.item],
                allowsMultipleSelection: true
            ) { result in
                handleImportedDocuments(result)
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
            .onAppear {
                refreshStorageUsage()
            }
        }
    }

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Circle()
                    .fill(statusColor)
                    .frame(width: 10, height: 10)
                Text(server.lifecycleState.rawValue)
                    .font(.caption.weight(.bold))
                    .foregroundStyle(statusColor)
                Spacer()
                Text(networkMonitor.state.available ? (networkMonitor.state.transport) : "OFFLINE")
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.secondary.opacity(0.15))
                    .clipShape(Capsule())
            }

            if !networkMonitor.state.available {
                Text("Connect to Wi-Fi or enable Personal Hotspot so nearby devices can reach this iPhone.")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            if let err = server.lastError, server.lifecycleState == .error {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            Button {
                toggleServer()
            } label: {
                HStack {
                    if isBusy {
                        ProgressView().tint(.white)
                    } else {
                        Image(systemName: isRunning ? "stop.fill" : "play.fill")
                    }
                    Text(isRunning ? "Stop Server" : "Start Server")
                        .fontWeight(.semibold)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 12)
            }
            .buttonStyle(.borderedProminent)
            .tint(isRunning ? .red : .blue)
            .disabled(isBusy)
        }
        .padding()
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var connectionCard: some View {
        VStack(spacing: 12) {
            Text("Scan or open on any device on your Wi-Fi")
                .font(.caption)
                .foregroundStyle(.secondary)

            QRCodeView(content: lanURLString)
                .frame(width: 180, height: 180)

            Text(lanURLString)
                .font(.system(.subheadline, design: .monospaced).weight(.semibold))
                .textSelection(.enabled)

            HStack(spacing: 12) {
                Button {
                    UIPasteboard.general.string = lanURLString
                } label: {
                    Label("Copy URL", systemImage: "doc.on.doc")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)

                Button {
                    showWebPortal = true
                } label: {
                    Label("Open Portal", systemImage: "safari")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
        }
        .padding()
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var quickImportCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("SHARE FROM IPHONE")
                .font(.caption2.weight(.bold))
                .foregroundStyle(.secondary)

            HStack(spacing: 12) {
                Button {
                    showFileImporter = true
                } label: {
                    Label("Add Files", systemImage: "folder.badge.plus")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)

                PhotosPicker(
                    selection: $selectedPhotoItems,
                    maxSelectionCount: 20,
                    matching: .any(of: [.images, .videos])
                ) {
                    Label("Add Photos", systemImage: "photo.on.rectangle.angled")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }

            if let importStatusMessage {
                Text(importStatusMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding()
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var storageCard: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text("STORAGE")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.secondary)
                Text(ByteCountFormatter.string(fromByteCount: storageBytes, countStyle: .file))
                    .font(.headline)
            }
            Spacer()
            Button("Manage") {
                showStorageManager = true
            }
            .buttonStyle(.bordered)
        }
        .padding()
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var backgroundNoticeCard: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "info.circle")
                .foregroundStyle(.blue)
            Text("Keep Lanvan open in the foreground during transfers. iOS suspends backgrounded servers after a short grace period.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding()
        .background(Color(.secondarySystemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private var statusColor: Color {
        switch server.lifecycleState {
        case .running: return .green
        case .starting, .stopping: return .orange
        case .error: return .red
        case .stopped: return .secondary
        }
    }

    private func toggleServer() {
        Task {
            if isRunning {
                await server.stop()
                if autoClearOnStop {
                    clearStorage()
                }
            } else {
                let parsedPort = Int(portText) ?? 5000
                let validPort = (1024...65535).contains(parsedPort) ? parsedPort : 5000
                do {
                    try await server.start(port: validPort, enableBonjour: true)
                } catch {
                    alertMessage = error.localizedDescription
                }
            }
            refreshStorageUsage()
        }
    }

    private func refreshStorageUsage() {
        storageBytes = server.storagePaths.totalStorageBytes()
    }

    private func clearStorage() {
        try? server.storagePaths.clearAllData()
        refreshStorageUsage()
    }

    private func handleImportedDocuments(_ result: Result<[URL], Error>) {
        switch result {
        case .failure(let error):
            importStatusMessage = "File import failed: \(error.localizedDescription)"
        case .success(let urls):
            guard !urls.isEmpty else { return }
            Task.detached(priority: .userInitiated) {
                try? server.storagePaths.ensureDirectoriesExist()
                var addedNames: [String] = []
                for url in urls {
                    let accessed = url.startAccessingSecurityScopedResource()
                    defer {
                        if accessed { url.stopAccessingSecurityScopedResource() }
                    }
                    let safeName = FileService.sanitizeFilename(url.lastPathComponent)
                    let finalName = safeName.isEmpty ? "imported_\(Int(Date().timeIntervalSince1970))" : safeName
                    let staging = server.storagePaths.tempChunksDir.appendingPathComponent("imp_\(UUID().uuidString)_\(finalName)")
                    do {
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
                        try? FileManager.default.removeItem(at: staging)
                    }
                }
                if !addedNames.isEmpty {
                    server.webSocketHub.notifyFileListUpdated(files: addedNames)
                    server.webSocketHub.broadcastFileEvent(action: "upload", targetDir: "", path: addedNames.joined(separator: ", "))
                }
                await MainActor.run {
                    importStatusMessage = addedNames.isEmpty ? "No files imported." : "Added \(addedNames.count) file(s) to Lanvan."
                    refreshStorageUsage()
                }
            }
        }
    }

    private func handleSelectedPhotos(_ items: [PhotosPickerItem]) {
        Task.detached(priority: .userInitiated) {
            try? server.storagePaths.ensureDirectoriesExist()
            var addedNames: [String] = []
            for (idx, item) in items.enumerated() {
                do {
                    guard let data = try await item.loadTransferable(type: Data.self) else { continue }
                    let ext = item.supportedContentTypes.first?.preferredFilenameExtension ?? "jpg"
                    let name = "photo_\(Int(Date().timeIntervalSince1970))_\(idx + 1).\(ext)"
                    let staging = server.storagePaths.tempChunksDir.appendingPathComponent("photo_\(UUID().uuidString).\(ext)")
                    try data.write(to: staging, options: .atomic)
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
                    continue
                }
            }
            if !addedNames.isEmpty {
                server.webSocketHub.notifyFileListUpdated(files: addedNames)
                server.webSocketHub.broadcastFileEvent(action: "upload", targetDir: "", path: addedNames.joined(separator: ", "))
            }
            await MainActor.run {
                selectedPhotoItems = []
                importStatusMessage = addedNames.isEmpty ? "No photos imported." : "Added \(addedNames.count) photo(s)/video(s) to Lanvan."
                refreshStorageUsage()
            }
        }
    }
}
