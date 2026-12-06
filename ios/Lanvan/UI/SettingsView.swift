import SwiftUI

struct SettingsView: View {
    @Binding var portText: String
    @Binding var autoClearOnStop: Bool
    let isServerRunning: Bool
    let onClearStorage: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var showClearConfirm = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Server Configuration") {
                    HStack {
                        Text("HTTP Port")
                        Spacer()
                        TextField("5000", text: $portText)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .disabled(isServerRunning)
                    }
                    if isServerRunning {
                        Text("Stop the server before changing the port.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("Storage") {
                    Toggle("Auto-clear files when server stops", isOn: $autoClearOnStop)
                    Button("Clear All Files Now", role: .destructive) {
                        showClearConfirm = true
                    }
                    .disabled(isServerRunning)
                }

                Section("iOS Background Behavior") {
                    Text("iOS suspends apps shortly after they move to the background. Keep Lanvan open in the foreground during large transfers; the screen stays awake automatically while the server is running.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("Support Lanvan") {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Lanvan is free & open-source.")
                            .font(.subheadline.weight(.semibold))
                        Text("Every star represents trust and appreciation for Lanvan.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Button {
                            if let url = URL(string: "https://github.com/p7xckd/lanvan") {
                                openURL(url)
                            }
                        } label: {
                            Label("Star on GitHub", systemImage: "star.fill")
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .alert("Clear All Data?", isPresented: $showClearConfirm) {
                Button("Cancel", role: .cancel) {}
                Button("Clear", role: .destructive) { onClearStorage() }
            } message: {
                Text("This permanently deletes all uploaded files, versions, and clipboard items inside Lanvan.")
            }
        }
    }
}
