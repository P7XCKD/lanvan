import SwiftUI
import UIKit
#if canImport(LanvanServerCore)
import LanvanServerCore
#endif

@main
struct LanvanApp: App {
    @Environment(\.scenePhase) private var scenePhase

    @StateObject private var networkMonitor: NetworkMonitor
    @StateObject private var server: LanvanHTTPServer
    @State private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid

    init() {
        let monitor = NetworkMonitor()
        let srv = LanvanHTTPServer(storagePaths: StoragePaths(), networkMonitor: monitor)
        _networkMonitor = StateObject(wrappedValue: monitor)
        _server = StateObject(wrappedValue: srv)
    }

    var body: some Scene {
        WindowGroup {
            DashboardView(server: server, networkMonitor: networkMonitor)
                .onAppear {
                    networkMonitor.start()
                }
                .onChange(of: server.lifecycleState) { state in
                    // Keep screen awake only while the server is actively running in foreground.
                    UIApplication.shared.isIdleTimerDisabled = (state == .running)
                }
                .onChange(of: scenePhase) { phase in
                    handleScenePhase(phase)
                }
        }
    }

    private func handleScenePhase(_ phase: ScenePhase) {
        switch phase {
        case .active:
            endBackgroundGraceTask()
            UIApplication.shared.isIdleTimerDisabled = (server.lifecycleState == .running)

        case .background:
            UIApplication.shared.isIdleTimerDisabled = false
            // Short iOS grace period (~30s) to flush in-flight responses; NOT a persistent background server.
            guard server.lifecycleState == .running, backgroundTaskID == .invalid else { return }
            backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "LanvanGracefulFlush") {
                endBackgroundGraceTask()
            }

        case .inactive:
            break

        @unknown default:
            break
        }
    }

    private func endBackgroundGraceTask() {
        if backgroundTaskID != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTaskID)
            backgroundTaskID = .invalid
        }
    }
}
