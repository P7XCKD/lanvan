import Foundation
import NIOHTTP1

/// Represents the outgoing HTTP response produced by `Router`.
public enum RouteResponse: Sendable {
    case data(status: HTTPResponseStatus, contentType: String, body: Data, headers: [(String, String)] = [])
    case file(status: HTTPResponseStatus, contentType: String, url: URL, size: Int64, headers: [(String, String)] = [])
}

/// Dispatches Stage 1 HTTP requests while matching the Python backend's endpoints and JSON payloads.
public final class Router: @unchecked Sendable {
    private let storagePaths: StoragePaths
    private let templateRenderer: TemplateRenderer
    private let startTime: Date
    private let portProvider: () -> Int
    private let generationProvider: () -> Int
    private let networkProvider: () -> LanNetworkState

    public init(
        storagePaths: StoragePaths,
        templateRenderer: TemplateRenderer,
        startTime: Date = Date(),
        portProvider: @escaping () -> Int,
        generationProvider: @escaping () -> Int,
        networkProvider: @escaping () -> LanNetworkState
    ) {
        self.storagePaths = storagePaths
        self.templateRenderer = templateRenderer
        self.startTime = startTime
        self.portProvider = portProvider
        self.generationProvider = generationProvider
        self.networkProvider = networkProvider
    }

    public func handle(method: HTTPMethod, uri: String, headers: HTTPHeaders) -> RouteResponse {
        let pathOnly = uri.split(separator: "?", maxSplits: 1).first.map(String.init) ?? "/"

        guard method == .GET || method == .HEAD else {
            return jsonError(status: .methodNotAllowed, message: "Method not allowed in Stage 1")
        }

        switch pathOnly {
        case "/":
            return serveTemplate("index.html", context: .init(defaultView: "file", showClipboardOnly: false), headOnly: method == .HEAD)

        case "/clipboard":
            return serveTemplate("clipboard.html", context: .init(defaultView: "clipboard", showClipboardOnly: true), headOnly: method == .HEAD)

        case "/favicon.ico":
            return serveStatic(relativePath: "images/icon.png", headOnly: method == .HEAD)

        case "/api/server-status":
            return serveServerStatus(headers: headers)

        case "/api/platform-status":
            return servePlatformStatus()

        case "/api/network-info", "/api/system/network-info":
            return serveNetworkInfo()

        case "/ios-check":
            return serveIOSCheck(headers: headers)

        case "/api/mdns-info":
            return serveMDNSInfo()

        case "/api/aes-config":
            return serveAESConfig()

        default:
            if pathOnly.hasPrefix("/static/") {
                let rel = String(pathOnly.dropFirst("/static/".count))
                return serveStatic(relativePath: rel, headOnly: method == .HEAD)
            }
            if pathOnly.hasPrefix("/images/") {
                let rel = "images/" + String(pathOnly.dropFirst("/images/".count))
                return serveStatic(relativePath: rel, headOnly: method == .HEAD)
            }
            return jsonError(status: .notFound, message: "Not Found")
        }
    }

    // MARK: - Templates & Static Files

    private func serveTemplate(_ name: String, context: TemplateRenderer.Context, headOnly: Bool) -> RouteResponse {
        do {
            let html = try templateRenderer.render(templateName: name, context: context)
            let data = headOnly ? Data() : Data(html.utf8)
            return .data(
                status: .ok,
                contentType: "text/html; charset=utf-8",
                body: data,
                headers: [("Cache-Control", "no-cache")]
            )
        } catch {
            return jsonError(status: .internalServerError, message: "Template render failed: \(error.localizedDescription)")
        }
    }

    private func serveStatic(relativePath: String, headOnly: Bool) -> RouteResponse {
        guard let staticRoot = storagePaths.staticDir else {
            return jsonError(status: .notFound, message: "Static directory unavailable")
        }

        let decoded = relativePath.removingPercentEncoding ?? relativePath
        let cleanRel = decoded.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !cleanRel.isEmpty, !cleanRel.contains("..") else {
            return jsonError(status: .forbidden, message: "Invalid static path")
        }

        let candidate = staticRoot.appendingPathComponent(cleanRel).standardizedFileURL
        let rootStd = staticRoot.standardizedFileURL
        let rootPrefix = rootStd.path.hasSuffix("/") ? rootStd.path : (rootStd.path + "/")
        guard candidate.path.hasPrefix(rootPrefix) || candidate.path == rootStd.path else {
            return jsonError(status: .forbidden, message: "Path traversal denied")
        }

        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDir), !isDir.boolValue else {
            return jsonError(status: .notFound, message: "Static asset not found")
        }

        let attrs = try? FileManager.default.attributesOfItem(atPath: candidate.path)
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        let mime = Self.mimeType(for: candidate.pathExtension)
        let headers = [("Cache-Control", "public, max-age=3600")]

        if headOnly {
            return .data(status: .ok, contentType: mime, body: Data(), headers: headers + [("Content-Length", "\(size)")])
        }
        return .file(status: .ok, contentType: mime, url: candidate, size: size, headers: headers)
    }

    // MARK: - API Endpoints (Python Backend Contract)

    private func serveServerStatus(headers: HTTPHeaders) -> RouteResponse {
        let net = networkProvider()
        let port = portProvider()
        let gen = generationProvider()
        let host = headers.first(name: "host") ?? ""
        let ua = headers.first(name: "user-agent")?.lowercased() ?? ""
        let isIOSClient = ua.contains("iphone") || ua.contains("ipad") || ua.contains("ipod")
        let isSafari = ua.contains("safari") && !ua.contains("chrome") && !ua.contains("crios")
        let lanHost = net.ipAddress ?? "127.0.0.1"
        let baseURL = "http://\(lanHost):\(port)"
        let resourcesReady = Date().timeIntervalSince(startTime) > 1.0

        let payload: [String: Any] = [
            "status": "online",
            "message": "[OK] Server is running normally",
            "timestamp": Date().timeIntervalSince1970,
            "resources_ready": resourcesReady,
            "shutdown": false,
            "server_lifecycle": "RUNNING",
            "network_endpoint": baseURL,
            "qr_endpoint": "/api/qr-code?gen=\(gen)",
            "qr_network_consistency": "PASS",
            "port_\(port)": "BOUND",
            "mdns_refcount": 1,
            "mdns_resources": "ACTIVE",
            "event_loop_resources": "CLEAN",
            "duplicate_logger_handlers": 1,
            "server_generation": gen,
            "server_info": [
                "protocol": "http",
                "host": lanHost,
                "port": port,
                "version": "1.1.5",
                "features": ["file_transfer", "clipboard", "real_time_sync"]
            ],
            "ios_optimizations": [
                "detected": isIOSClient,
                "safari": isSafari,
                "mobile_safari": isIOSClient && isSafari,
                "device_type": isIOSClient ? (ua.contains("ipad") ? "iPad" : "iPhone") : "other"
            ],
            "host_header": host
        ]
        return jsonResponse(payload)
    }

    private func servePlatformStatus() -> RouteResponse {
        let physMemMB = Int(ProcessInfo.processInfo.physicalMemory / (1024 * 1024))
        let payload: [String: Any] = [
            "status": "success",
            "platform_info": [
                "platform": "ios",
                "is_android": false,
                "is_ios": true,
                "is_termux": false,
                "memory_mb": physMemMB,
                "lightweight_mode": true
            ]
        ]
        return jsonResponse(payload)
    }

    private func serveNetworkInfo() -> RouteResponse {
        let net = networkProvider()
        let port = portProvider()
        let gen = generationProvider()
        let ip = net.ipAddress ?? "127.0.0.1"
        let baseURL = "http://\(ip):\(port)"
        let mdnsURL = "http://Lanvan.local:\(port)"

        let payload: [String: Any] = [
            "status": "success",
            "lan_ip": net.ipAddress as Any,
            "lan_ip_url": baseURL,
            "is_docker": false,
            "docker_needs_host_env": false,
            "hostname": ProcessInfo.processInfo.hostName,
            "mdns": [
                "active": net.available,
                "service_name": "Lanvan",
                "mdns_url": mdnsURL,
                "ip_url": baseURL
            ],
            "hybrid_url": baseURL,
            "protocol": "http",
            "port": port,
            "platform": "ios",
            "server_generation": gen,
            "server_status": "RUNNING"
        ]
        return jsonResponse(payload)
    }

    private func serveIOSCheck(headers: HTTPHeaders) -> RouteResponse {
        let ua = headers.first(name: "user-agent")?.lowercased() ?? ""
        let host = headers.first(name: "host") ?? ""
        let isIOSClient = ua.contains("iphone") || ua.contains("ipad") || ua.contains("ipod")
        let isSafari = ua.contains("safari") && !ua.contains("chrome") && !ua.contains("crios")
        let payload: [String: Any] = [
            "is_ios": isIOSClient,
            "device_type": isIOSClient ? (ua.contains("ipad") ? "iPad" : "iPhone") : "other",
            "is_safari": isSafari,
            "current_protocol": "http",
            "current_host": host,
            "suggestions": []
        ]
        return jsonResponse(payload)
    }

    private func serveMDNSInfo() -> RouteResponse {
        let net = networkProvider()
        let port = portProvider()
        let ip = net.ipAddress ?? "127.0.0.1"
        return jsonResponse([
            "status": "success",
            "mdns_active": net.available,
            "service_name": "Lanvan",
            "mdns_url": "http://Lanvan.local:\(port)",
            "ip_url": "http://\(ip):\(port)"
        ])
    }

    private func serveAESConfig() -> RouteResponse {
        return jsonResponse([
            "ENABLED": true,
            "MODE": "AES-256-CBC",
            "KEY_SIZE": 32,
            "CHUNK_SIZE": 65536,
            "HTTPS_ONLY": false
        ])
    }

    // MARK: - Helpers

    private func jsonResponse(_ object: [String: Any], status: HTTPResponseStatus = .ok) -> RouteResponse {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
        return .data(status: status, contentType: "application/json; charset=utf-8", body: data)
    }

    private func jsonError(status: HTTPResponseStatus, message: String) -> RouteResponse {
        return jsonResponse(["status": "error", "msg": message], status: status)
    }

    public static func mimeType(for ext: String) -> String {
        switch ext.lowercased() {
        case "html", "htm": return "text/html; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "js", "mjs": return "application/javascript; charset=utf-8"
        case "json": return "application/json; charset=utf-8"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "gif": return "image/gif"
        case "svg": return "image/svg+xml"
        case "webp": return "image/webp"
        case "ico": return "image/x-icon"
        case "woff2": return "font/woff2"
        case "woff": return "font/woff"
        case "ttf": return "font/ttf"
        default: return "application/octet-stream"
        }
    }
}
