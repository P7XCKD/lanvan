import Foundation
import Network
import Security
import NIOCore
import NIOHTTP1
import NIOWebSocket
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
    @Published public private(set) var isHTTPS: Bool = false
    @Published public private(set) var lastError: String?
    @Published public private(set) var generation: Int = 0

    public let storagePaths: StoragePaths
    public let networkMonitor: NetworkMonitor
    public let versionStore: VersionStore
    public let webSocketHub: WebSocketHub
    public let fileService: FileService
    public let uploadAssembler: UploadAssembler
    public let clipboardStore: ClipboardStore

    private var eventLoopGroup: NIOTSEventLoopGroup?
    private var serverChannel: Channel?
    private var bonjourService: NetService?
    private let stateQueue = DispatchQueue(label: "com.probz.lanvan.server-lifecycle")
    private let ioQueue = DispatchQueue(label: "com.probz.lanvan.file-io", qos: .userInitiated, attributes: .concurrent)

    public init(storagePaths: StoragePaths = StoragePaths(), networkMonitor: NetworkMonitor = NetworkMonitor()) {
        self.storagePaths = storagePaths
        self.networkMonitor = networkMonitor
        let vStore = VersionStore(storagePaths: storagePaths)
        let wsHub = WebSocketHub()
        self.versionStore = vStore
        self.webSocketHub = wsHub
        self.fileService = FileService(
            storagePaths: storagePaths,
            versionStore: vStore,
            onFileEvent: { [weak wsHub] action, targetDir, path in
                wsHub?.broadcastFileEvent(action: action, targetDir: targetDir, path: path)
            }
        )
        self.uploadAssembler = UploadAssembler(storagePaths: storagePaths, versionStore: vStore, webSocketHub: wsHub)
        self.clipboardStore = ClipboardStore(storagePaths: storagePaths, webSocketHub: wsHub)
    }

    public func start(port: Int = 5000, useTLS: Bool = false, enableBonjour: Bool = true) async throws {
        try storagePaths.ensureDirectoriesExist()
        _ = networkMonitor.refreshNow()
        ioQueue.async { [versionStore] in
            versionStore.autoMigrateExistingFiles()
        }

        let alreadyRunning = stateQueue.sync { lifecycleState == .running || lifecycleState == .starting }
        if alreadyRunning { return }

        var resolvedTLSOptions: NWProtocolTLS.Options?
        if useTLS {
            guard let opts = Self.loadTLSOptions() else {
                let err = LanvanServerError.startupFailed("TLS certificate (lanvan.p12) could not be loaded from app bundle.")
                await MainActor.run {
                    self.lifecycleState = .error
                    self.lastError = err.localizedDescription
                }
                throw err
            }
            resolvedTLSOptions = opts
        }

        await MainActor.run {
            self.lifecycleState = .starting
            self.isHTTPS = useTLS
            self.lastError = nil
            self.generation += 1
        }

        let group = NIOTSEventLoopGroup(loopCount: 1)
        let templateRenderer = TemplateRenderer(templatesDir: storagePaths.templatesDir)
        let router = Router(
            storagePaths: storagePaths,
            templateRenderer: templateRenderer,
            fileService: fileService,
            versionStore: versionStore,
            uploadAssembler: uploadAssembler,
            clipboardStore: clipboardStore,
            portProvider: { [weak self] in self?.boundPort ?? port },
            generationProvider: { [weak self] in self?.generation ?? 1 },
            isTLSProvider: { [weak self] in self?.isHTTPS ?? useTLS },
            networkProvider: { [weak self] in self?.networkMonitor.refreshNow() ?? LanNetworkState(available: false, ipAddress: nil, interfaceName: nil, transport: "NONE", reason: "UNKNOWN") }
        )

        let sharedIOQueue = self.ioQueue
        let tempDir = self.storagePaths.tempChunksDir
        let wsHub = self.webSocketHub
        var bootstrap = NIOTSListenerBootstrap(group: group)
        if let resolvedTLSOptions {
            bootstrap = bootstrap.tlsOptions(resolvedTLSOptions)
        }
        bootstrap = bootstrap
            .childChannelInitializer { channel in
                let httpHandler = HTTPServerHandler(router: router, tempChunksDir: tempDir, ioQueue: sharedIOQueue)
                let upgrader = wsHub.makeServerUpgrader { upgradedChannel in
                    _ = upgradedChannel.pipeline.removeHandler(httpHandler)
                }
                let upgradeConfig: NIOHTTPServerUpgradeConfiguration = (
                    upgraders: [upgrader],
                    completionHandler: { _ in }
                )
                return channel.pipeline.configureHTTPServerPipeline(
                    withServerUpgrade: upgradeConfig,
                    withErrorHandling: true
                ).flatMap {
                    channel.pipeline.addHandler(httpHandler)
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
                    let serviceType = useTLS ? "_https._tcp." : "_http._tcp."
                    let service = NetService(domain: "local.", type: serviceType, name: "Lanvan", port: Int32(actualPort))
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

        await webSocketHub.shutdown()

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

    private static func loadTLSOptions() -> NWProtocolTLS.Options? {
        guard let p12URL = Bundle.main.url(forResource: "lanvan", withExtension: "p12")
                ?? Bundle(for: LanvanHTTPServer.self).url(forResource: "lanvan", withExtension: "p12"),
              let p12Data = try? Data(contentsOf: p12URL) else {
            return nil
        }

        let options: [String: Any] = [kSecImportExportPassphrase as String: "lanvan"]
        var rawItems: CFArray?
        let status = SecPKCS12Import(p12Data as CFData, options as CFDictionary, &rawItems)
        guard status == errSecSuccess,
              let items = rawItems as? [[String: Any]],
              let first = items.first,
              let identityObj = first[kSecImportItemIdentity as String] else {
            return nil
        }

        let secIdentity = identityObj as! SecIdentity
        guard let nwIdentity = sec_identity_create(secIdentity) else {
            return nil
        }

        let tlsOptions = NWProtocolTLS.Options()
        sec_protocol_options_set_local_identity(tlsOptions.securityProtocolOptions, nwIdentity)
        return tlsOptions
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
