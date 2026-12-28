import Foundation
import NIOHTTP1
#if canImport(CoreImage)
import CoreImage
#endif
#if canImport(ImageIO)
import ImageIO
#endif
#if canImport(UniformTypeIdentifiers)
import UniformTypeIdentifiers
#endif

/// Represents the outgoing HTTP response produced by `Router`.
public enum RouteResponse: Sendable {
    case data(status: HTTPResponseStatus, contentType: String, body: Data, headers: [(String, String)] = [])
    case file(status: HTTPResponseStatus, contentType: String, url: URL, size: Int64, headers: [(String, String)] = [])
    case fileRange(
        status: HTTPResponseStatus,
        contentType: String,
        url: URL,
        offset: Int64,
        length: Int64,
        headers: [(String, String)] = [],
        deleteAfterSend: URL? = nil
    )
}

/// Dispatches Stage 1 + Stage 2 HTTP requests matching the Python backend's routes and JSON contracts.
public final class Router: @unchecked Sendable {
    private let storagePaths: StoragePaths
    private let templateRenderer: TemplateRenderer
    private let fileService: FileService
    private let versionStore: VersionStore
    private let uploadAssembler: UploadAssembler
    private let clipboardStore: ClipboardStore
    private let startTime: Date
    private let portProvider: () -> Int
    private let generationProvider: () -> Int
    private let isTLSProvider: () -> Bool
    private let networkProvider: () -> LanNetworkState
    private let bonjourProvider: () -> Bool

    public init(
        storagePaths: StoragePaths,
        templateRenderer: TemplateRenderer,
        fileService: FileService? = nil,
        versionStore: VersionStore? = nil,
        uploadAssembler: UploadAssembler? = nil,
        clipboardStore: ClipboardStore? = nil,
        startTime: Date = Date(),
        portProvider: @escaping () -> Int,
        generationProvider: @escaping () -> Int,
        isTLSProvider: @escaping () -> Bool = { false },
        networkProvider: @escaping () -> LanNetworkState,
        bonjourProvider: @escaping () -> Bool = { false }
    ) {
        self.storagePaths = storagePaths
        self.templateRenderer = templateRenderer
        let resolvedVersionStore = versionStore ?? VersionStore(storagePaths: storagePaths)
        self.versionStore = resolvedVersionStore
        self.fileService = fileService ?? FileService(storagePaths: storagePaths, versionStore: resolvedVersionStore)
        self.uploadAssembler = uploadAssembler ?? UploadAssembler(storagePaths: storagePaths, versionStore: resolvedVersionStore)
        self.clipboardStore = clipboardStore ?? ClipboardStore(storagePaths: storagePaths)
        self.startTime = startTime
        self.portProvider = portProvider
        self.generationProvider = generationProvider
        self.isTLSProvider = isTLSProvider
        self.networkProvider = networkProvider
        self.bonjourProvider = bonjourProvider
    }

    public func handle(
        method: HTTPMethod,
        uri: String,
        headers: HTTPHeaders,
        body: Data = Data(),
        multipart: MultipartStreamParser.ParseResult? = nil
    ) -> RouteResponse {
        let parts = uri.split(separator: "?", maxSplits: 1)
        let pathOnly = parts.first.map(String.init) ?? "/"
        let queryString = parts.count > 1 ? String(parts[1]) : ""
        let queryParams = Self.parseFormURLEncoded(queryString)

        if method == .GET || method == .HEAD {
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
            case "/api/qr-code":
                return serveQRCode(query: queryParams, headOnly: method == .HEAD)
            case "/api/aes-config":
                return serveAESConfig()
            case "/api/certificate-status":
                let tls = isTLSProvider()
                return jsonResponse(["status": "success", "https_enabled": tls, "has_certificate": true])
            case "/api/logs":
                return jsonResponse(["status": "success", "logs": []])
            case "/api/task-stats":
                return jsonResponse(["status": "success", "active_tasks": 0])
            case "/api/upload/status":
                return jsonResponse(["status": "success", "active_uploads": 0])
            case "/api/files":
                return serveApiFiles()
            case "/api/folders":
                return serveListFolders()
            case "/api/clipboard":
                return jsonResponse(clipboardStore.status())
            case "/api/clipboard/list":
                return jsonResponse(clipboardStore.listItems())
            case "/api/upload/resume-status":
                let fn = queryParams["filename"] ?? ""
                let totalParts = Int(queryParams["total_parts"] ?? "") ?? 0
                let fileSize = Int64(queryParams["file_size"] ?? "") ?? 0
                let chunkSize = Int(queryParams["chunk_size"] ?? "") ?? 0
                let payload = uploadAssembler.getResumeStatus(
                    filename: fn,
                    totalParts: totalParts,
                    fileSize: fileSize,
                    chunkSize: chunkSize,
                    parentPath: queryParams["parent_path"]
                )
                return jsonResponse(payload)
            case "/download-all":
                return serveDownloadAllZip(headOnly: method == .HEAD)
            default:
                break
            }

            if pathOnly.hasPrefix("/api/clipboard/get/") {
                let rawId = String(pathOnly.dropFirst("/api/clipboard/get/".count))
                guard let itemId = Int(rawId) else {
                    return jsonError(status: .badRequest, message: "Invalid clipboard item id")
                }
                let dlFlag = (queryParams["download"] ?? "").lowercased()
                let isDownload = ["1", "true", "yes"].contains(dlFlag)
                return serveClipboardGet(itemId: itemId, download: isDownload, headOnly: method == .HEAD)
            }

            if pathOnly.hasPrefix("/api/upload/chunk-size/") {
                let rawSize = String(pathOnly.dropFirst("/api/upload/chunk-size/".count))
                let sizeVal = Int64(rawSize) ?? 0
                return jsonResponse(uploadAssembler.getOptimalChunkSizeResponse(fileSize: sizeVal))
            }

            if pathOnly.hasPrefix("/static/") {
                return serveStatic(relativePath: String(pathOnly.dropFirst("/static/".count)), headOnly: method == .HEAD)
            }
            if pathOnly.hasPrefix("/images/") {
                return serveStatic(relativePath: "images/" + String(pathOnly.dropFirst("/images/".count)), headOnly: method == .HEAD)
            }
            if pathOnly.hasPrefix("/api/folders/") && pathOnly.hasSuffix("/files") {
                let inner = String(pathOnly.dropFirst("/api/folders/".count).dropLast("/files".count))
                let res = fileService.listFolderContents(folderPath: inner)
                return jsonResponse(res.payload, status: HTTPResponseStatus(statusCode: res.statusCode))
            }
            if pathOnly.hasPrefix("/download/") {
                let rawFile = String(pathOnly.dropFirst("/download/".count))
                return serveDownloadFile(rawPath: rawFile, headers: headers, query: queryParams, headOnly: method == .HEAD)
            }
            if pathOnly.hasPrefix("/download-folder/") {
                let rawFolder = String(pathOnly.dropFirst("/download-folder/".count))
                return serveDownloadFolderZip(folderPath: rawFolder, headOnly: method == .HEAD)
            }
            if pathOnly.hasPrefix("/api/files/") && pathOnly.hasSuffix("/history") {
                let lfId = String(pathOnly.dropFirst("/api/files/".count).dropLast("/history".count))
                return serveVersionHistory(logicalFileId: lfId)
            }
            if pathOnly.hasPrefix("/api/files/") && pathOnly.hasSuffix("/download") {
                let lfId = String(pathOnly.dropFirst("/api/files/".count).dropLast("/download".count))
                return serveVersionDownload(logicalFileId: lfId, versionId: queryParams["version_id"], headOnly: method == .HEAD)
            }

            return jsonError(status: .notFound, message: "Not Found")
        }

        if method == .POST {
            let form = multipart?.fields ?? Self.parseRequestFields(headers: headers, body: body)

            switch pathOnly {
            case "/upload", "/upload-auto", "/upload-folder":
                let parts = multipart?.files ?? []
                let res = uploadAssembler.commitDirectUploads(uploadedParts: parts, parentPath: form["parent_path"])
                return jsonResponse(res.payload, status: HTTPResponseStatus(statusCode: res.statusCode))

            case "/upload_chunk":
                guard let chunkPart = multipart?.files.first else {
                    return jsonError(status: .badRequest, message: "Missing chunk file")
                }
                for extra in (multipart?.files.dropFirst() ?? []) {
                    try? FileManager.default.removeItem(at: extra.tempURL)
                }
                let fn = form["filename"] ?? chunkPart.filename
                let partNum = Int(form["part_number"] ?? "") ?? 0
                let totalParts = Int(form["total_parts"] ?? "")
                let fileSize = Int64(form["file_size"] ?? "")
                let chunkSizeParam = Int(form["chunk_size"] ?? "")
                let res = uploadAssembler.handleUploadChunk(
                    tempChunkURL: chunkPart.tempURL,
                    chunkSize: chunkPart.byteCount,
                    filename: fn,
                    partNumber: partNum,
                    totalParts: totalParts,
                    parentPath: form["parent_path"],
                    fileSize: fileSize,
                    chunkSizeParam: chunkSizeParam
                )
                return jsonResponse(res.payload, status: HTTPResponseStatus(statusCode: res.statusCode))

            case "/finalize_upload":
                let fn = form["filename"] ?? ""
                let totalParts = Int(form["total_parts"] ?? "") ?? 0
                let expectedSize = Int64(form["expected_size"] ?? "")
                let expectedSHA256 = form["expected_sha256"]
                let res = uploadAssembler.finalizeUpload(
                    filename: fn,
                    totalParts: totalParts,
                    parentPath: form["parent_path"],
                    expectedSize: expectedSize,
                    expectedSHA256: expectedSHA256
                )
                return jsonResponse(res.payload, status: HTTPResponseStatus(statusCode: res.statusCode))

            case "/api/cancel-upload", "/cancel-upload":
                let res = uploadAssembler.cancelUpload(filename: form["filename"] ?? "", parentPath: form["parent_path"])
                return jsonResponse(res.payload, status: HTTPResponseStatus(statusCode: res.statusCode))

            case "/api/files/mkdir", "/mkdir", "/files/mkdir":
                let name = form["folder_name"] ?? ""
                let res = fileService.createFolder(name: name, parentPath: form["parent_path"])
                return jsonResponse(res.payload, status: HTTPResponseStatus(statusCode: res.statusCode))

            case "/api/files/rename", "/rename", "/files/rename":
                let fn = form["filename"] ?? ""
                let newName = form["new_name"] ?? ""
                let res = fileService.renameItem(filename: fn, newName: newName, parentPath: form["parent_path"])
                return jsonResponse(res.payload, status: HTTPResponseStatus(statusCode: res.statusCode))

            case "/api/files/move", "/move", "/files/move":
                let fn = form["filename"] ?? ""
                let dest = form["destination"] ?? ""
                let srcParent = form["source_path"] ?? form["parent_path"]
                let res = fileService.moveItem(filename: fn, destination: dest, sourcePath: srcParent)
                return jsonResponse(res.payload, status: HTTPResponseStatus(statusCode: res.statusCode))

            case "/api/files/delete":
                let fn = form["filename"] ?? ""
                let res = fileService.deleteFile(filename: fn, parentPath: form["parent_path"])
                return jsonResponse(res.payload, status: HTTPResponseStatus(statusCode: res.statusCode))

            case "/clear", "/api/files/clear":
                let res = fileService.clearAll()
                return jsonResponse(res.payload, status: HTTPResponseStatus(statusCode: res.statusCode))

            case "/api/files/download-zip", "/download-zip":
                return serveBatchDownloadZip(body: body)

            case "/api/clipboard":
                return serveClipboardAdd(headers: headers, body: body, multipart: multipart, form: form)

            case "/api/clipboard/add":
                return serveClipboardAdd(headers: headers, body: body, multipart: multipart, form: form)

            case "/api/clipboard/download-zip":
                return serveClipboardDownloadZip(body: body)

            default:
                if pathOnly.hasPrefix("/delete/") {
                    let rawFn = String(pathOnly.dropFirst("/delete/".count))
                    let fn = rawFn.removingPercentEncoding ?? rawFn
                    let res = fileService.deleteFile(filename: fn, parentPath: form["parent_path"])
                    return jsonResponse(res.payload, status: HTTPResponseStatus(statusCode: res.statusCode))
                }
                if pathOnly.hasPrefix("/delete-folder/") {
                    let rawFolder = String(pathOnly.dropFirst("/delete-folder/".count))
                    let res = fileService.deleteFolder(folderPath: rawFolder)
                    return jsonResponse(res.payload, status: HTTPResponseStatus(statusCode: res.statusCode))
                }
                if pathOnly.hasPrefix("/api/files/") && pathOnly.hasSuffix("/restore") {
                    let lfId = String(pathOnly.dropFirst("/api/files/".count).dropLast("/restore".count))
                    return serveVersionRestore(logicalFileId: lfId, body: body)
                }
                return jsonError(status: .notFound, message: "Not Found")
            }
        }

        if method == .DELETE {
            if pathOnly == "/api/clipboard/clear" {
                let res = clipboardStore.clearAll()
                return jsonResponse(res.payload, status: HTTPResponseStatus(statusCode: res.statusCode))
            }
            if pathOnly.hasPrefix("/api/clipboard/remove/") {
                let rawId = String(pathOnly.dropFirst("/api/clipboard/remove/".count))
                guard let itemId = Int(rawId) else {
                    return jsonError(status: .badRequest, message: "Invalid item id")
                }
                let res = clipboardStore.deleteItem(id: itemId)
                return jsonResponse(res.payload, status: HTTPResponseStatus(statusCode: res.statusCode))
            }
            if pathOnly.hasPrefix("/api/clipboard/delete/") {
                let rawId = String(pathOnly.dropFirst("/api/clipboard/delete/".count))
                guard let itemId = Int(rawId) else {
                    return jsonError(status: .badRequest, message: "Invalid item id")
                }
                let res = clipboardStore.deleteItem(id: itemId)
                return jsonResponse(res.payload, status: HTTPResponseStatus(statusCode: res.statusCode))
            }
            return jsonError(status: .notFound, message: "Not Found")
        }

        return jsonError(status: .methodNotAllowed, message: "Method not allowed")
    }

    // MARK: - Stage 2 File, Folder & Download Handlers

    private func serveApiFiles() -> RouteResponse {
        let files = fileService.listRootFiles()
        let names = files.compactMap { $0["name"] as? String }
        return jsonResponse([
            "status": "success",
            "files": names,
            "files_data": files,
            "count": files.count
        ])
    }

    private func serveListFolders() -> RouteResponse {
        let folders = fileService.listFolders()
        return jsonResponse([
            "status": "success",
            "folders": folders
        ])
    }

    private func serveDownloadFile(rawPath: String, headers: HTTPHeaders, query: [String: String], headOnly: Bool) -> RouteResponse {
        let disposition = query["download"] == "1" ? "attachment" : "inline"
        let rangeHeader = headers.first(name: "Range") ?? headers.first(name: "range")
        let ifNoneMatch = headers.first(name: "If-None-Match") ?? headers.first(name: "if-none-match")
        let ifRange = headers.first(name: "If-Range") ?? headers.first(name: "if-range")

        switch fileService.resolveDownload(rawPath: rawPath, rangeHeader: rangeHeader, ifNoneMatch: ifNoneMatch, ifRange: ifRange, disposition: disposition) {
        case .notFound:
            return .data(status: .notFound, contentType: "text/plain; charset=utf-8", body: Data("File not found".utf8))

        case .redirectToFolder(let folder):
            let encoded = folder.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? folder
            return .data(
                status: .temporaryRedirect,
                contentType: "text/plain; charset=utf-8",
                body: Data(),
                headers: [("Location", "/download-folder/\(encoded)")]
            )

        case .notModified(let etag):
            return .data(
                status: .notModified,
                contentType: "application/octet-stream",
                body: Data(),
                headers: [("ETag", etag), ("Accept-Ranges", "bytes")]
            )

        case .invalidRange(let fileSize):
            return .data(
                status: .rangeNotSatisfiable,
                contentType: "text/plain; charset=utf-8",
                body: Data("Requested range not satisfiable".utf8),
                headers: [("Content-Range", "bytes */\(fileSize)")]
            )

        case .full(let url, let safeName, let mimeType, let fileSize, let etag, let disp):
            let respHeaders = [
                ("Content-Disposition", "\(disp); filename=\"\(safeName)\""),
                ("Accept-Ranges", "bytes"),
                ("ETag", etag),
                ("Cache-Control", "public, max-age=86400"),
                ("X-Accel-Buffering", "no")
            ]
            if headOnly {
                return .data(status: .ok, contentType: mimeType, body: Data(), headers: respHeaders + [("Content-Length", "\(fileSize)")])
            }
            return .fileRange(status: .ok, contentType: mimeType, url: url, offset: 0, length: fileSize, headers: respHeaders)

        case .partial(let url, let safeName, let mimeType, let fileSize, let start, let end, let etag, let disp):
            let chunkLen = (end - start) + 1
            var respHeaders = [
                ("Content-Range", "bytes \(start)-\(end)/\(fileSize)"),
                ("Accept-Ranges", "bytes"),
                ("ETag", etag),
                ("Cache-Control", "public, max-age=3600"),
                ("X-Accel-Buffering", "no")
            ]
            if disp == "attachment" {
                respHeaders.append(("Content-Disposition", "attachment; filename=\"\(safeName)\""))
            }
            if headOnly {
                return .data(status: .partialContent, contentType: mimeType, body: Data(), headers: respHeaders + [("Content-Length", "\(chunkLen)")])
            }
            return .fileRange(status: .partialContent, contentType: mimeType, url: url, offset: start, length: chunkLen, headers: respHeaders)
        }
    }

    private func serveBatchDownloadZip(body: Data) -> RouteResponse {
        guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let files = json["files"] as? [String] else {
            return jsonResponse(["error": "Invalid ZIP request payload"], status: .badRequest)
        }
        let parentPath = json["parent_path"] as? String
        guard let result = fileService.buildBatchZip(filenames: files, parentPath: parentPath) else {
            return jsonResponse(["error": "No valid files found for ZIP download"], status: .notFound)
        }
        let attrs = try? FileManager.default.attributesOfItem(atPath: result.zipURL.path)
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        return .fileRange(
            status: .ok,
            contentType: "application/zip",
            url: result.zipURL,
            offset: 0,
            length: size,
            headers: [("Content-Disposition", "attachment; filename=\"\(result.zipName)\"")],
            deleteAfterSend: result.zipURL
        )
    }

    private func serveDownloadAllZip(headOnly: Bool) -> RouteResponse {
        guard let result = fileService.buildAllFilesZip() else {
            return jsonResponse(["error": "No files available for download"], status: .notFound)
        }
        let attrs = try? FileManager.default.attributesOfItem(atPath: result.zipURL.path)
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        if headOnly {
            try? FileManager.default.removeItem(at: result.zipURL)
            return .data(status: .ok, contentType: "application/zip", body: Data(), headers: [("Content-Length", "\(size)")])
        }
        return .fileRange(
            status: .ok,
            contentType: "application/zip",
            url: result.zipURL,
            offset: 0,
            length: size,
            headers: [("Content-Disposition", "attachment; filename=\"\(result.zipName)\"")],
            deleteAfterSend: result.zipURL
        )
    }

    private func serveDownloadFolderZip(folderPath: String, headOnly: Bool) -> RouteResponse {
        guard let result = fileService.buildFolderZip(folderPath: folderPath) else {
            return jsonResponse(["error": "Folder not found or empty"], status: .notFound)
        }
        let attrs = try? FileManager.default.attributesOfItem(atPath: result.zipURL.path)
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        if headOnly {
            try? FileManager.default.removeItem(at: result.zipURL)
            return .data(status: .ok, contentType: "application/zip", body: Data(), headers: [("Content-Length", "\(size)")])
        }
        return .fileRange(
            status: .ok,
            contentType: "application/zip",
            url: result.zipURL,
            offset: 0,
            length: size,
            headers: [("Content-Disposition", "attachment; filename=\"\(result.zipName)\"")],
            deleteAfterSend: result.zipURL
        )
    }

    // MARK: - Versioning Routes

    private func serveVersionHistory(logicalFileId: String) -> RouteResponse {
        guard let lf = versionStore.getLogicalFileById(logicalFileId) else {
            return jsonResponse(["detail": "Logical file not found"], status: .notFound)
        }
        let versions = versionStore.getVersionHistory(logicalFileId)
        return jsonResponse([
            "status": "success",
            "logicalFileId": logicalFileId,
            "displayName": lf.displayName,
            "folder": lf.folder,
            "versionCount": lf.versionCount,
            "versions": versions
        ])
    }

    private func serveVersionRestore(logicalFileId: String, body: Data) -> RouteResponse {
        guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let versionId = json["versionId"] as? String, !versionId.isEmpty else {
            return jsonResponse(["detail": "Missing versionId in request body"], status: .badRequest)
        }
        let (ok, msg) = versionStore.restoreVersion(logicalFileId: logicalFileId, versionId: versionId)
        if !ok {
            return jsonResponse(["status": "error", "message": msg], status: .badRequest)
        }
        return jsonResponse([
            "status": "success",
            "message": msg,
            "logicalFileId": logicalFileId
        ])
    }

    private func serveVersionDownload(logicalFileId: String, versionId: String?, headOnly: Bool) -> RouteResponse {
        guard let resolved = versionStore.resolveVersionFileURL(logicalFileId: logicalFileId, versionId: versionId) else {
            return jsonResponse(["detail": "Logical file or version not found"], status: .notFound)
        }
        let attrs = try? FileManager.default.attributesOfItem(atPath: resolved.url.path)
        let size = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        let headers = [("Content-Disposition", "attachment; filename=\"\(resolved.displayName)\"")]
        if headOnly {
            return .data(status: .ok, contentType: resolved.mimeType, body: Data(), headers: headers + [("Content-Length", "\(size)")])
        }
        return .fileRange(status: .ok, contentType: resolved.mimeType, url: resolved.url, offset: 0, length: size, headers: headers)
    }

    // MARK: - Stage 1 Templates, Static & System Routes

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

    private func serveServerStatus(headers: HTTPHeaders) -> RouteResponse {
        let net = networkProvider()
        let port = portProvider()
        let gen = generationProvider()
        let bonjourActive = bonjourProvider()
        let host = headers.first(name: "host") ?? ""
        let ua = headers.first(name: "user-agent")?.lowercased() ?? ""
        let isIOSClient = ua.contains("iphone") || ua.contains("ipad") || ua.contains("ipod")
        let isSafari = ua.contains("safari") && !ua.contains("chrome") && !ua.contains("crios")
        let lanHost = Self.shareableIPAddress(in: net) ?? ""
        let scheme = isTLSProvider() ? "https" : "http"
        let baseURL = lanHost.isEmpty ? "" : "\(scheme)://\(lanHost):\(port)"
        let resourcesReady = Date().timeIntervalSince(startTime) > 1.0

        let payload: [String: Any] = [
            "status": "online",
            "message": "[OK] Server is running normally",
            "timestamp": Date().timeIntervalSince1970,
            "resources_ready": resourcesReady,
            "shutdown": false,
            "server_lifecycle": "RUNNING",
            "network_available": !lanHost.isEmpty,
            "network_endpoint": baseURL,
            "qr_endpoint": "/api/qr-code?gen=\(gen)",
            "qr_network_consistency": lanHost.isEmpty ? "UNAVAILABLE" : "PASS",
            "port_\(port)": "BOUND",
            "mdns_refcount": bonjourActive ? 1 : 0,
            "mdns_resources": bonjourActive ? "ACTIVE" : "INACTIVE",
            "event_loop_resources": "CLEAN",
            "duplicate_logger_handlers": 1,
            "server_generation": gen,
            "server_info": [
                "protocol": scheme,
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
        return jsonResponse([
            "status": "success",
            "platform_info": [
                "platform": "ios",
                "is_android": false,
                "is_ios": true,
                "is_termux": false,
                "memory_mb": physMemMB,
                "lightweight_mode": true
            ]
        ])
    }

    private func serveNetworkInfo() -> RouteResponse {
        let net = networkProvider()
        let port = portProvider()
        let gen = generationProvider()
        let tls = isTLSProvider()
        let scheme = tls ? "https" : "http"
        let defaultPort = tls ? 443 : 80
        let ip = Self.shareableIPAddress(in: net)
        let portSuffix = (port == defaultPort) ? "" : ":\(port)"
        let baseURL = ip.map { "\(scheme)://\($0)\(portSuffix)" } ?? ""
        let bonjourActive = bonjourProvider()

        return jsonResponse([
            "status": "success",
            "lan_ip": ip.map { $0 as Any } ?? NSNull(),
            "lan_ip_url": baseURL,
            "is_docker": false,
            "docker_needs_host_env": false,
            "hostname": ProcessInfo.processInfo.hostName,
            "mdns": [
                "status": bonjourActive ? "active" : "inactive",
                "active": bonjourActive,
                "service_name": "Lanvan",
                "url": "",
                "mdns_url": "",
                "ip_url": baseURL
            ],
            "hybrid_url": baseURL,
            "protocol": scheme,
            "port": port,
            "platform": "ios",
            "server_generation": gen,
            "server_status": "RUNNING"
        ])
    }

    private func serveIOSCheck(headers: HTTPHeaders) -> RouteResponse {
        let ua = headers.first(name: "user-agent")?.lowercased() ?? ""
        let host = headers.first(name: "host") ?? ""
        let isIOSClient = ua.contains("iphone") || ua.contains("ipad") || ua.contains("ipod")
        let isSafari = ua.contains("safari") && !ua.contains("chrome") && !ua.contains("crios")
        return jsonResponse([
            "is_ios": isIOSClient,
            "device_type": isIOSClient ? (ua.contains("ipad") ? "iPad" : "iPhone") : "other",
            "is_safari": isSafari,
            "current_protocol": "http",
            "current_host": host,
            "suggestions": []
        ])
    }

    private func serveMDNSInfo() -> RouteResponse {
        let net = networkProvider()
        let port = portProvider()
        let tls = isTLSProvider()
        let scheme = tls ? "https" : "http"
        let defaultPort = tls ? 443 : 80
        let ip = Self.shareableIPAddress(in: net)
        let portSuffix = (port == defaultPort) ? "" : ":\(port)"
        let bonjourActive = bonjourProvider()
        return jsonResponse([
            "status": bonjourActive ? "active" : "inactive",
            "mdns_active": bonjourActive,
            "service_name": "Lanvan",
            "hostname": "",
            "url": "",
            "mdns_url": "",
            "ip_url": ip.map { "\(scheme)://\($0)\(portSuffix)" } ?? ""
        ])
    }

    private func serveQRCode(query: [String: String], headOnly: Bool) -> RouteResponse {
        let net = networkProvider()
        let port = portProvider()
        let gen = generationProvider()
        let scheme = isTLSProvider() ? "https" : "http"
        let defaultURL = Self.shareableIPAddress(in: net).map { "\(scheme)://\($0):\(port)" }
        let text: String
        if let requestedText = query["text"], !requestedText.isEmpty {
            text = requestedText
        } else if let defaultURL {
            text = defaultURL
        } else {
            return jsonError(status: .serviceUnavailable, message: "No LAN address is available to create a connection QR code")
        }
        let requestedSize = min(max(Int(query["size"] ?? "") ?? 200, 64), 1024)

        guard let pngData = Self.renderQRCodePNG(text: text, targetSize: requestedSize) else {
            return jsonError(status: .internalServerError, message: "QR generation failed")
        }

        let headers = [
            ("Cache-Control", "no-cache, no-store, must-revalidate"),
            ("X-Server-Generation", "\(gen)")
        ]
        if headOnly {
            return .data(status: .ok, contentType: "image/png", body: Data(), headers: headers + [("Content-Length", "\(pngData.count)")])
        }
        return .data(status: .ok, contentType: "image/png", body: pngData, headers: headers)
    }

    private static func shareableIPAddress(in network: LanNetworkState) -> String? {
        guard network.available, let ipAddress = network.ipAddress, !ipAddress.isEmpty else {
            return nil
        }
        return ipAddress
    }

    private static func renderQRCodePNG(text: String, targetSize: Int) -> Data? {
        #if canImport(CoreImage) && canImport(ImageIO) && canImport(UniformTypeIdentifiers)
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(text.utf8), forKey: "inputMessage")
        filter.setValue("L", forKey: "inputCorrectionLevel")
        guard let outputImage = filter.outputImage else { return nil }

        let extent = outputImage.extent.integral
        guard extent.width > 0, extent.height > 0 else { return nil }
        let scale = max(1.0, floor(Double(targetSize) / Double(extent.width)))
        let scaled = outputImage.transformed(by: CGAffineTransform(scaleX: scale, y: scale))

        let context = CIContext(options: [.useSoftwareRenderer: false])
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }

        let mutableData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(mutableData, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return mutableData as Data
        #else
        return nil
        #endif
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

    // MARK: - Form & Query Parsing Helpers

    private static func parseRequestFields(headers: HTTPHeaders, body: Data) -> [String: String] {
        guard !body.isEmpty else { return [:] }
        let contentType = (headers.first(name: "content-type") ?? "").lowercased()

        if contentType.contains("multipart/form-data"),
           let boundaryRange = contentType.range(of: "boundary=") {
            var boundary = String(contentType[boundaryRange.upperBound...])
            if let semi = boundary.firstIndex(of: ";") {
                boundary = String(boundary[..<semi])
            }
            boundary = boundary.trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
            return parseMultipartFields(body: body, boundary: boundary)
        }

        if let text = String(data: body, encoding: .utf8) {
            return parseFormURLEncoded(text)
        }
        return [:]
    }

    public static func parseFormURLEncoded(_ text: String) -> [String: String] {
        var result: [String: String] = [:]
        for pair in text.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard kv.count == 2 else { continue }
            let k = String(kv[0]).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? String(kv[0])
            let v = String(kv[1]).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? String(kv[1])
            result[k] = v
        }
        return result
    }

    private static func parseMultipartFields(body: Data, boundary: String) -> [String: String] {
        guard let raw = String(data: body, encoding: .utf8) else { return [:] }
        var result: [String: String] = [:]
        let parts = raw.components(separatedBy: "--\(boundary)")
        for part in parts {
            guard let headerEnd = part.range(of: "\r\n\r\n") else { continue }
            let headerSection = String(part[..<headerEnd.lowerBound])
            var value = String(part[headerEnd.upperBound...])
            if value.hasSuffix("\r\n") {
                value.removeLast(2)
            }
            if let nameMatch = headerSection.range(of: #"name="([^"]+)""#, options: .regularExpression) {
                let matched = String(headerSection[nameMatch])
                let name = String(matched.dropFirst(6).dropLast(1))
                result[name] = value
            }
        }
        return result
    }

    private func jsonResponse(_ object: [String: Any], status: HTTPResponseStatus = .ok) -> RouteResponse {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
        return .data(status: status, contentType: "application/json; charset=utf-8", body: data)
    }

    // MARK: - Stage 4 Clipboard HTTP Handlers

    private func serveClipboardAdd(
        headers: HTTPHeaders,
        body: Data,
        multipart: MultipartStreamParser.ParseResult?,
        form: [String: String]
    ) -> RouteResponse {
        if let filePart = multipart?.files.first {
            for extra in (multipart?.files.dropFirst() ?? []) {
                try? FileManager.default.removeItem(at: extra.tempURL)
            }
            let res = clipboardStore.addFile(filename: filePart.filename, fileURL: filePart.tempURL)
            return jsonResponse(res.payload, status: HTTPResponseStatus(statusCode: res.statusCode))
        }

        let ct = (headers.first(name: "content-type") ?? "").lowercased()
        if ct.contains("application/json"),
           let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
            if let text = (json["data"] as? String) ?? (json["text"] as? String) {
                let res = clipboardStore.addText(text)
                return jsonResponse(res.payload, status: HTTPResponseStatus(statusCode: res.statusCode))
            }
            return jsonError(status: .badRequest, message: "JSON clipboard writes must include a text 'data' field")
        }

        if let text = form["data"] ?? form["text"], !text.isEmpty {
            let res = clipboardStore.addText(text)
            return jsonResponse(res.payload, status: HTTPResponseStatus(statusCode: res.statusCode))
        }

        return jsonError(status: .badRequest, message: "No content provided")
    }

    private func serveClipboardGet(itemId: Int, download: Bool, headOnly: Bool) -> RouteResponse {
        switch clipboardStore.getItem(id: itemId, download: download) {
        case .notFound:
            return jsonError(status: .notFound, message: "Clipboard item not found")
        case .json(let payload):
            return jsonResponse(payload)
        case .download(let data, let filename, let mimeType, let disposition):
            let encoded = filename.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? filename
            let headers = [
                ("Content-Disposition", "\(disposition); filename=\"\(filename)\"; filename*=UTF-8''\(encoded)"),
                ("Content-Length", "\(data.count)")
            ]
            if headOnly {
                return .data(status: .ok, contentType: mimeType, body: Data(), headers: headers)
            }
            return .data(status: .ok, contentType: mimeType, body: data, headers: headers)
        }
    }

    private func serveClipboardDownloadZip(body: Data) -> RouteResponse {
        guard let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let rawIds = json["item_ids"] as? [Any], !rawIds.isEmpty else {
            return jsonError(status: .badRequest, message: "No item_ids provided")
        }
        let ids: [Int] = rawIds.compactMap { val in
            if let i = val as? Int { return i }
            if let s = val as? String { return Int(s) }
            return nil
        }
        guard !ids.isEmpty else {
            return jsonError(status: .badRequest, message: "Invalid item_ids")
        }

        switch clipboardStore.downloadZip(itemIds: ids) {
        case .badRequest(let msg):
            return jsonError(status: .badRequest, message: msg)
        case .notFound(let msg):
            return jsonError(status: .notFound, message: msg)
        case .failure(let msg):
            return jsonError(status: .internalServerError, message: msg)
        case .archive(let zipURL, let size):
            let headers = [
                ("Content-Disposition", "attachment; filename=\"clipboard_selection.zip\"; filename*=UTF-8''clipboard_selection.zip")
            ]
            return .fileRange(
                status: .ok,
                contentType: "application/zip",
                url: zipURL,
                offset: 0,
                length: size,
                headers: headers,
                deleteAfterSend: zipURL
            )
        }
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
        case "mp4", "m4v": return "video/mp4"
        case "mov": return "video/quicktime"
        case "pdf": return "application/pdf"
        case "zip": return "application/zip"
        default: return "application/octet-stream"
        }
    }
}
