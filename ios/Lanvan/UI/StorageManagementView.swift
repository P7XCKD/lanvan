import SwiftUI
#if canImport(LanvanServerCore)
import LanvanServerCore
#endif

struct StorageManagementView: View {
    @ObservedObject var server: LanvanHTTPServer
    let onRefresh: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var uploadsBytes: Int64 = 0
    @State private var versionsBytes: Int64 = 0
    @State private var tempBytes: Int64 = 0
    @State private var clipboardBytes: Int64 = 0
    @State private var confirmClearAll = false
    @State private var statusBanner: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("Storage Breakdown") {
                    storageRow("Uploaded Files", bytes: uploadsBytes)
                    storageRow("Version History", bytes: versionsBytes)
                    storageRow("Temp Upload Chunks", bytes: tempBytes)
                    storageRow("Clipboard History", bytes: clipboardBytes)
                }

                Section("Live WebSocket Clients") {
                    let stats = server.webSocketHub.connectionStats()
                    LabeledContent("File Events", value: "\(stats["file_events"] ?? 0)")
                    LabeledContent("Clipboard Sync", value: "\(stats["clipboard"] ?? 0)")
                    LabeledContent("Upload Status", value: "\(stats["upload_status"] ?? 0)")
                    LabeledContent("UI Events", value: "\(stats["ui_events"] ?? 0)")
                }

                Section("Maintenance") {
                    Button("Clean Temp Upload Chunks") {
                        let cleaned = server.uploadAssembler.cleanupStaleUploads(maxAgeSeconds: 0)
                        recalculate()
                        onRefresh()
                        statusBanner = "Cleaned \(cleaned) temporary upload artifact(s)."
                    }

                    Button("Clear All Files & Clipboard", role: .destructive) {
                        confirmClearAll = true
                    }
                }

                if let statusBanner {
                    Section {
                        Text(statusBanner)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("Manage Storage")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear(perform: recalculate)
            .confirmationDialog(
                "Clear all uploaded files, version history, and clipboard data?",
                isPresented: $confirmClearAll,
                titleVisibility: .visible
            ) {
                Button("Clear Everything", role: .destructive) {
                    _ = server.fileService.clearAll()
                    _ = server.clipboardStore.clearAll()
                    recalculate()
                    onRefresh()
                    statusBanner = "All Lanvan storage cleared."
                }
                Button("Cancel", role: .cancel) {}
            }
        }
    }

    private func storageRow(_ label: String, bytes: Int64) -> some View {
        HStack {
            Text(label)
            Spacer()
            Text(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
                .foregroundStyle(.secondary)
        }
    }

    private func recalculate() {
        uploadsBytes = directoryBytes(server.storagePaths.uploadsDir)
        versionsBytes = directoryBytes(server.storagePaths.versionsDir)
        tempBytes = directoryBytes(server.storagePaths.tempChunksDir)
        clipboardBytes = directoryBytes(server.storagePaths.clipboardDir)
    }

    private func directoryBytes(_ url: URL) -> Int64 {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }

        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true,
                  let size = values.fileSize else { continue }
            total += Int64(size)
        }
        return total
    }
}
