import Foundation
import Combine
import Network
import Darwin

public struct LanNetworkState: Sendable, Equatable {
    public let available: Bool
    public let ipAddress: String?
    public let interfaceName: String?
    public let transport: String
    public let reason: String

    public init(available: Bool, ipAddress: String?, interfaceName: String?, transport: String, reason: String) {
        self.available = available
        self.ipAddress = ipAddress
        self.interfaceName = interfaceName
        self.transport = transport
        self.reason = reason
    }
}

/// Monitors iOS network path changes and resolves the shareable local IPv4 address.
public final class NetworkMonitor: ObservableObject, @unchecked Sendable {
    @Published public private(set) var state: LanNetworkState = LanNetworkState(
        available: false,
        ipAddress: nil,
        interfaceName: nil,
        transport: "NONE",
        reason: "INITIALIZING"
    )

    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "com.probz.lanvan.network-monitor")
    private var onChange: ((LanNetworkState) -> Void)?

    public init() {}

    public func start(onChange: ((LanNetworkState) -> Void)? = nil) {
        self.onChange = onChange
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let detected = Self.detectShareableLanNetwork(path: path)
            DispatchQueue.main.async {
                self.state = detected
                self.onChange?(detected)
            }
        }
        monitor.start(queue: queue)
        let initial = Self.detectShareableLanNetwork(path: nil)
        DispatchQueue.main.async {
            self.state = initial
        }
    }

    public func stop() {
        monitor.cancel()
    }

    public func refreshNow() -> LanNetworkState {
        let detected = Self.detectShareableLanNetwork(path: monitor.currentPath)
        DispatchQueue.main.async {
            self.state = detected
        }
        return detected
    }

    /// Walks active BSD interfaces via `getifaddrs`, preferring Wi-Fi (`en0`), then Hotspot (`ap*`/`bridge*`), then Ethernet.
    public static func detectShareableLanNetwork(path: NWPath?) -> LanNetworkState {
        if let path, path.status != .satisfied {
            return LanNetworkState(available: false, ipAddress: nil, interfaceName: nil, transport: "NONE", reason: "NO_NETWORK")
        }

        let activeInterfaceNames = path.map { Set($0.availableInterfaces.map(\.name)) }
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let firstAddr = ifaddrPtr else {
            return LanNetworkState(available: false, ipAddress: nil, interfaceName: nil, transport: "NONE", reason: "IFADDR_FAILED")
        }
        defer { freeifaddrs(firstAddr) }

        var wifiIP: (String, String)?
        var hotspotIP: (String, String)?
        var wiredIP: (String, String)?
        var hasCellular = false

        var ptr: UnsafeMutablePointer<ifaddrs>? = firstAddr
        while let current = ptr {
            defer { ptr = current.pointee.ifa_next }

            let flags = Int32(current.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0
            guard isUp, !isLoopback, let sa = current.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else {
                continue
            }

            let name = String(cString: current.pointee.ifa_name)
            if let activeInterfaceNames, !activeInterfaceNames.contains(name) {
                continue
            }
            let lower = name.lowercased()
            if lower.hasPrefix("utun") || lower.hasPrefix("lo") || lower.hasPrefix("awdl") || lower.hasPrefix("llw") {
                continue
            }

            var hostBuffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let res = getnameinfo(
                sa,
                socklen_t(sa.pointee.sa_len),
                &hostBuffer,
                socklen_t(hostBuffer.count),
                nil,
                0,
                NI_NUMERICHOST
            )
            guard res == 0 else { continue }
            let ip = String(cString: hostBuffer)
            if ip == "127.0.0.1" || ip == "0.0.0.0" || ip.hasPrefix("169.254.") {
                continue
            }

            if lower == "en0" {
                wifiIP = (ip, name)
            } else if lower.hasPrefix("ap") || lower.hasPrefix("bridge") {
                hotspotIP = (ip, name)
            } else if lower.hasPrefix("en") {
                wiredIP = (ip, name)
            } else if lower.hasPrefix("pdp_ip") {
                hasCellular = true
            }
        }

        if let (ip, name) = wifiIP {
            return LanNetworkState(available: true, ipAddress: ip, interfaceName: name, transport: "WIFI", reason: "WIFI_CONNECTED")
        }
        if let (ip, name) = hotspotIP {
            return LanNetworkState(available: true, ipAddress: ip, interfaceName: name, transport: "HOTSPOT", reason: "HOTSPOT_ACTIVE")
        }
        if let (ip, name) = wiredIP {
            return LanNetworkState(available: true, ipAddress: ip, interfaceName: name, transport: "ETHERNET", reason: "ETHERNET_CONNECTED")
        }
        if hasCellular {
            return LanNetworkState(available: false, ipAddress: nil, interfaceName: nil, transport: "CELLULAR", reason: "CELLULAR_ONLY")
        }
        return LanNetworkState(available: false, ipAddress: nil, interfaceName: nil, transport: "NONE", reason: "NO_LAN_INTERFACE")
    }
}
