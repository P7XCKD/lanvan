import Foundation
import Network
import NIOCore
import NIOHTTP1
import NIOTransportServices

public enum ServerLifecycleState: String, Sendable {
    case stopped = "STOPPED"
    case starting = "STARTING"
    case running = "RUNNING"
    case stopping = "STOPPING"
    case error = "ERROR"
}

public enum LanvanServerError: Error, LocalizedError {
    case portInUse(Int)
    case localNetworkDenied
    case startupFailed(String)

    public var errorDescription: String? {
        switch self {
        case .portInUse(let port):
            return "Port \(port) is already in use. Choose a different port or stop the conflicting process."
        case .localNetworkDenied:
            return "Local Network permission was denied. Enable it in iOS Settings > Lanvan."
        case .startupFailed(let reason):
            return "Server failed to start: \(reason)"
        }
    }
}

/// Hosts the SwiftNIO (`NIOTransportServices`) HTTP/1.1 server and Bonjour advertisement on iOS.
public final class LanvanHTTPServer: ObservableObject, @unchecked Sendable {
    @Published public private(set) var lifecycleState: ServerLifecycleState = .stopped
    @Published public private(set) var boundPort: Int = 5000
    @Published public private(set) var lastError: String?
    @Published public private(set) var generation: Int = 0

    public let storagePaths: StoragePaths
    public let networkMonitor: NetworkMonitor

    private var eventLoopGroup: NIOTSEventLoopGroup?
    private var serverChannel: Channel?
    private var bonjourService: NetService?
    private let stateQueue = DispatchQueue(label: "com.probz.lanvan.server-lifecycle")

    public init(storagePaths: StoragePaths = StoragePaths(), networkMonitor: NetworkMonitor = NetworkMonitor()) {
        self.storagePaths = storagePaths
        self.networkMonitor = networkMonitor
    }

    public func start(port: Int = 5000, enableBonjour: Bool = true) async throws {
        try storagePaths.ensureDirectoriesExist()

        let alreadyRunning = stateQueue.sync { lifecycleState == .running || lifecycleState == .starting }
        if alreadyRunning { return }

        await MainActor.run {
            self.lifecycleState = .starting
            self.lastError = nil
            self.generation += 1
        }

        let group = NIOTSEventLoopGroup(loopCount: 1)
        let templateRenderer = TemplateRenderer(templatesDir: storagePaths.templatesDir)
        let router = Router(
            storagePaths: storagePaths,
            templateRenderer: templateRenderer,
            portProvider: { [weak self] in self?.boundPort ?? port },
            generationProvider: { [weak self] in self?.generation ?? 1 },
            networkProvider: { [weak self] in self?.networkMonitor.refreshNow() ?? LanNetworkState(available: false, ipAddress: nil, interfaceName: nil, transport: "NONE", reason: "UNKNOWN") }
        )

        let bootstrap = NIOTSListenerBootstrap(group: group)
            .childChannelInitializer { channel in
                channel.pipeline.configureHTTPServerPipeline(withErrorHandling: true).flatMap {
                    channel.pipeline.addHandler(HTTPServerHandler(router: router))
                }
            }

        do {
            let channel = try await bootstrap.bind(host: "0.0.0.0", port: port).get()
            let actualPort = channel.localAddress?.port ?? port

            self.eventLoopGroup = group
            self.serverChannel = channel

            await MainActor.run {
                self.boundPort = actualPort
                self.lifecycleState = .running
                if enableBonjour {
                    let service = NetService(domain: "local.", type: "_http._tcp.", name: "Lanvan", port: Int32(actualPort))
                    service.publish()
                    self.bonjourService = service
                }
            }
        } catch {
            try? await group.shutdownGracefully()
            let mapped = Self.mapBindError(error, port: port)
            await MainActor.run {
                self.lifecycleState = .error
                self.lastError = mapped.localizedDescription
            }
            throw mapped
        }
    }

    public func stop() async {
        let shouldStop = stateQueue.sync { lifecycleState == .running || lifecycleState == .starting }
        guard shouldStop || serverChannel != nil else { return }

        await MainActor.run {
            self.lifecycleState = .stopping
            self.bonjourService?.stop()
            self.bonjourService = nil
        }

        if let channel = serverChannel {
            try? await channel.close().get()
            self.serverChannel = nil
        }

        if let group = eventLoopGroup {
            try? await group.shutdownGracefully()
            self.eventLoopGroup = nil
        }

        await MainActor.run {
            self.lifecycleState = .stopped
        }
    }

    private static func mapBindError(_ error: Error, port: Int) -> LanvanServerError {
        if let nwErr = error as? NWError {
            switch nwErr {
            case .posix(let code) where code == .EADDRINUSE:
                return .portInUse(port)
            case .posix(let code) where code == .EACCES || code == .EPERM:
                return .localNetworkDenied
            default:
                return .startupFailed(nwErr.localizedDescription)
            }
        }
        let desc = error.localizedDescription.lowercased()
        if desc.contains("address already in use") || desc.contains("eaddrinuse") {
            return .portInUse(port)
        }
        if desc.contains("permission") || desc.contains("denied") {
            return .localNetworkDenied
        }
        return .startupFailed(error.localizedDescription)
    }
}
