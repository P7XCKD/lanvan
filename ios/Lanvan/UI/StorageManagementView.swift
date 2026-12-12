import SwiftUI
#if canImport(LanvanServerCore)
import LanvanServerCore
#endif

private enum StorageTheme {
    static let bgSurface = Color(red: 0x12 / 255, green: 0x13 / 255, blue: 0x16 / 255)
    static let cardSurface = Color(red: 0x1b / 255, green: 0x1c / 255, blue: 0x1f / 255)
    static let cardSurfaceSub = Color(red: 0x24 / 255, green: 0x25 / 255, blue: 0x28 / 255)
    static let primaryBlue = Color(red: 0x8a / 255, green: 0xb4 / 255, blue: 0xf8 / 255)
    static let textPrimary = Color.white
    static let textMuted = Color(red: 0x9a / 255, green: 0xa0 / 255, blue: 0xa6 / 255)
    static let borderOutline = Color(red: 0x3c / 255, green: 0x40 / 255, blue: 0x43 / 255)
    static let dangerRed = Color(red: 0x8c / 255, green: 0x1d / 255, blue: 0x18 / 255)
    static let dangerRedText = Color(red: 0xf2 / 255, green: 0xb8 / 255, blue: 0xb5 / 255)
}

struct StorageManagementView: View {
    @ObservedObject var server: LanvanHTTPServer
    @Binding var autoClearOnStop: Bool
    let onRefresh: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var totalBytes: Int64 = 0
    @State private var showClearDialog = false
    @State private var countdownSeconds = 3
    @State private var countdownTask: Task<Void, Never>?

    var body: some View {
        ZStack {
            StorageTheme.bgSurface.ignoresSafeArea()

            VStack(alignment: .leading, spacing: 0) {
                // Header
                HStack {
                    Text("Manage Storage")
                        .font(.system(size: 18, weight: .bold))
                        .foregroundStyle(StorageTheme.textPrimary)
                    Spacer()
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(StorageTheme.textMuted)
                            .frame(width: 32, height: 32)
                    }
                }
                .padding(.bottom, 20)

                // Storage Summary Box
                HStack(spacing: 16) {
                    Image(systemName: "internaldrive")
                        .font(.system(size: 24))
                        .foregroundStyle(StorageTheme.primaryBlue)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(formattedStorage)
                            .font(.system(size: 18, weight: .bold))
                            .foregroundStyle(StorageTheme.textPrimary)
                        Text("Uploaded files & clipboard history")
                            .font(.system(size: 12))
                            .foregroundStyle(StorageTheme.textMuted)
                    }
                    Spacer()
                }
                .padding(16)
                .background(StorageTheme.cardSurfaceSub)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .padding(.bottom, 22)

                // Manual Storage Cleanup Section
                Text("MANUAL STORAGE CLEANUP")
                    .font(.system(size: 11, weight: .bold))
                    .tracking(0.8)
                    .foregroundStyle(StorageTheme.primaryBlue)
                    .padding(.bottom, 8)

                Text("Clearing storage data removes all uploaded files and clipboards stored on this device immediately.")
                    .font(.system(size: 13))
                    .foregroundStyle(StorageTheme.textMuted)
                    .lineSpacing(3)
                    .padding(.bottom, 16)

                Button {
                    openClearDialog()
                } label: {
                    Text("Clear Storage Data")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(StorageTheme.dangerRedText)
                        .frame(maxWidth: .infinity)
                        .frame(height: 48)
                        .background(StorageTheme.dangerRed)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .padding(.bottom, 22)

                // Automatic Storage Cleanup Section
                Text("AUTOMATIC STORAGE CLEANUP")
                    .font(.system(size: 11, weight: .bold))
                    .tracking(0.8)
                    .foregroundStyle(StorageTheme.primaryBlue)
                    .padding(.bottom, 8)

                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Auto-clear storage on shutdown")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(StorageTheme.textPrimary)
                        Text("Automatically purge uploaded files and clipboards whenever Lanvan stops")
                            .font(.system(size: 12))
                            .foregroundStyle(StorageTheme.textMuted)
                    }
                    Spacer()
                    Toggle("", isOn: $autoClearOnStop)
                        .labelsHidden()
                        .tint(StorageTheme.primaryBlue)
                }
                .padding(14)
                .background(StorageTheme.cardSurfaceSub)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))

                Spacer()
            }
            .padding(24)

            if showClearDialog {
                clearConfirmationOverlay
            }
        }
        .preferredColorScheme(.dark)
        .onAppear(perform: recalculate)
        .onDisappear {
            countdownTask?.cancel()
        }
    }

    private var clearConfirmationOverlay: some View {
        ZStack {
            Color.black.opacity(0.65)
                .ignoresSafeArea()
                .onTapGesture { cancelClearDialog() }

            VStack(spacing: 0) {
                ZStack {
                    Circle()
                        .fill(StorageTheme.dangerRedText.opacity(0.15))
                        .frame(width: 48, height: 48)
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 20))
                        .foregroundStyle(StorageTheme.dangerRedText)
                }
                .padding(.bottom, 16)

                Text("Clear Storage & Clipboard Data?")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(StorageTheme.textPrimary)
                    .multilineTextAlignment(.center)
                    .padding(.bottom, 8)

                Text("This will permanently delete all uploaded files and saved clipboard history. This action cannot be undone.")
                    .font(.system(size: 13))
                    .foregroundStyle(StorageTheme.textMuted)
                    .multilineTextAlignment(.center)
                    .lineSpacing(3)
                    .padding(.bottom, 24)

                HStack(spacing: 12) {
                    Button {
                        cancelClearDialog()
                    } label: {
                        Text("Cancel")
                            .font(.system(size: 14))
                            .foregroundStyle(StorageTheme.textPrimary)
                            .frame(maxWidth: .infinity)
                            .frame(height: 48)
                            .overlay(
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .stroke(StorageTheme.borderOutline, lineWidth: 1)
                            )
                    }

                    Button {
                        performClearAll()
                    } label: {
                        Text(countdownSeconds > 0 ? "Clear (\(countdownSeconds)s)" : "Clear Data")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(StorageTheme.dangerRedText)
                            .frame(maxWidth: .infinity)
                            .frame(height: 48)
                            .background(StorageTheme.dangerRed.opacity(countdownSeconds > 0 ? 0.55 : 1.0))
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .disabled(countdownSeconds > 0)
                }
            }
            .padding(24)
            .background(StorageTheme.cardSurface)
            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
            .padding(.horizontal, 24)
        }
    }

    private var formattedStorage: String {
        if totalBytes == 0 {
            return "0.00 MB"
        }
        return ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
    }

    private func recalculate() {
        totalBytes = server.storagePaths.totalStorageBytes()
    }

    private func openClearDialog() {
        countdownTask?.cancel()
        countdownSeconds = 3
        showClearDialog = true
        countdownTask = Task { @MainActor in
            while countdownSeconds > 0 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if Task.isCancelled { return }
                countdownSeconds -= 1
            }
        }
    }

    private func cancelClearDialog() {
        countdownTask?.cancel()
        showClearDialog = false
    }

    private func performClearAll() {
        countdownTask?.cancel()
        _ = server.fileService.clearAll()
        _ = server.clipboardStore.clearAll()
        showClearDialog = false
        recalculate()
        onRefresh()
    }
}
