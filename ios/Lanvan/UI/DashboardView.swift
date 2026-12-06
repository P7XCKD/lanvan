import SwiftUI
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
    @State private var storageBytes: Int64 = 0
    @State private var alertMessage: String?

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
            Button("Refresh") {
                refreshStorageUsage()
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
}
