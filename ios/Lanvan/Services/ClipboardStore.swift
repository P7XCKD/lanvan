import Foundation

public enum ClipboardGetResult: Sendable {
    case notFound
    case json([String: Any])
    case download(data: Data, filename: String, mimeType: String, disposition: String)
}

public enum ClipboardZipResult: Sendable {
    case badRequest(String)
    case notFound(String)
    case archive(url: URL, size: Int64)
    case failure(String)
}

/// Thread-safe, sandbox-persisted clipboard history store matching Python's `app/routers/clipboard.py`.
public final class ClipboardStore: @unchecked Sendable {
    private struct StoredItem: Codable {
        var id: Int
        var type: String
        var content_type: String
        var filename: String?
        var size: Int
        var data: String?
        var data_encoding: String?
        var timestamp: Double
        var formatted_time: String
        var preview: String
        var is_image_preview: Bool?
    }

    private struct HistoryEnvelope: Codable {
        var items: [StoredItem]
        var last_id: Int
    }

    private let storagePaths: StoragePaths
    private let webSocketHub: WebSocketHub?
    private let lock = NSRecursiveLock()
    private var items: [StoredItem] = []
    private var lastId: Int = 0
    private let maxHistoryItems = 50
    private let maxClipboardFileBytes = 10 * 1024 * 1024

    public init(storagePaths: StoragePaths, webSocketHub: WebSocketHub? = nil) {
        self.storagePaths = storagePaths
        self.webSocketHub = webSocketHub
        loadHistory()
    }

    private var historyFileURL: URL {
        storagePaths.clipboardDir.appendingPathComponent("clipboard_history.json")
    }

    // MARK: - Persistence

    private func loadHistory() {
        lock.lock()
        defer { lock.unlock() }
        guard let data = try? Data(contentsOf: historyFileURL),
              let envelope = try? JSONDecoder().decode(HistoryEnvelope.self, from: data) else {
            items = []
            lastId = 0
            return
        }
        items = Array(envelope.items.prefix(maxHistoryItems))
        lastId = envelope.last_id
    }

    private func saveHistoryLocked() {
        try? FileManager.default.createDirectory(at: storagePaths.clipboardDir, withIntermediateDirectories: true)
        if items.count > maxHistoryItems {
            items = Array(items.prefix(maxHistoryItems))
        }
        let envelope = HistoryEnvelope(items: items, last_id: lastId)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted]
        guard let encoded = try? encoder.encode(envelope) else { return }

        let tmpURL = historyFileURL.appendingPathExtension("tmp")
        try? encoded.write(to: tmpURL, options: .atomic)
        let fm = FileManager.default
        if fm.fileExists(atPath: historyFileURL.path) {
            _ = try? fm.replaceItemAt(historyFileURL, withItemAt: tmpURL)
        } else {
            try? fm.moveItem(at: tmpURL, to: historyFileURL)
        }
    }

    // MARK: - Operations

    public func status() -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        return ["status": "success", "count": items.count]
    }

    public func addText(_ text: String) -> FileOperationResult {
        guard !text.isEmpty else {
            return FileOperationResult(statusCode: 400, payload: ["status": "error", "msg": "No content provided"])
        }

        let contentBytes = text.utf8.count
        let contentType: String
        let preview: String
        if text.hasPrefix("data:image/") {
            contentType = "image_base64"
            preview = "Base64 image data (no preview)"
        } else if text.hasPrefix("http://") || text.hasPrefix("https://") {
            contentType = "url"
            preview = text.count > 100 ? String(text.prefix(100)) + "..." : text
        } else {
            contentType = "text"
            preview = text.count > 200 ? String(text.prefix(200)) + "..." : text
        }

        let now = Date()
        let formatted = Self.formatTime(now)

        lock.lock()
        lastId += 1
        let item = StoredItem(
            id: lastId,
            type: "text",
            content_type: contentType,
            filename: nil,
            size: contentBytes,
            data: text,
            data_encoding: nil,
            timestamp: now.timeIntervalSince1970,
            formatted_time: formatted,
            preview: preview,
            is_image_preview: false
        )
        items.insert(item, at: 0)
        saveHistoryLocked()
        lock.unlock()

        webSocketHub?.broadcastClipboardRefresh()

        return FileOperationResult(payload: [
            "status": "success",
            "msg": "Added to clipboard: text",
            "item": [
                "id": item.id,
                "type": item.type,
                "content_type": item.content_type,
                "size": item.size,
                "timestamp": item.formatted_time,
                "preview": item.preview,
                "is_image_preview": false
            ]
        ])
    }

    public func addFile(filename rawFilename: String, fileURL: URL) -> FileOperationResult {
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let safeName = FileService.sanitizeFilename(rawFilename)
        let now = Date()
        let finalName = safeName.isEmpty ? "clipboard-image-\(Int(now.timeIntervalSince1970)).png" : safeName

        guard let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
              let sizeNum = attrs[.size] as? NSNumber else {
            return FileOperationResult(statusCode: 400, payload: ["status": "error", "msg": "No content provided"])
        }
        let fileSize = sizeNum.intValue
        if fileSize > maxClipboardFileBytes {
            return FileOperationResult(statusCode: 400, payload: ["status": "error", "msg": "File too large for clipboard (max 10MB)"])
        }
        guard let fileData = try? Data(contentsOf: fileURL) else {
            return FileOperationResult(statusCode: 500, payload: ["status": "error", "msg": "Failed to read uploaded clipboard file"])
        }

        let ext = URL(fileURLWithPath: finalName).pathExtension.lowercased()
        let contentType: String
        if ["jpg", "jpeg", "png", "gif", "bmp", "webp", "svg"].contains(ext) {
            contentType = "image"
        } else if ["txt", "md", "json", "csv", "xml"].contains(ext) {
            contentType = "text"
        } else if ["pdf", "doc", "docx"].contains(ext) {
            contentType = "document"
        } else {
            contentType = "other"
        }

        let preview = "\(finalName) (\(fileSize) bytes)"
        let formatted = Self.formatTime(now)

        lock.lock()
        lastId += 1
        let item = StoredItem(
            id: lastId,
            type: "file",
            content_type: contentType,
            filename: finalName,
            size: fileSize,
            data: fileData.base64EncodedString(),
            data_encoding: "base64",
            timestamp: now.timeIntervalSince1970,
            formatted_time: formatted,
            preview: preview,
            is_image_preview: false
        )
        items.insert(item, at: 0)
        saveHistoryLocked()
        lock.unlock()

        webSocketHub?.broadcastClipboardRefresh()

        return FileOperationResult(payload: [
            "status": "success",
            "msg": "Added to clipboard: file",
            "item": [
                "id": item.id,
                "type": item.type,
                "content_type": item.content_type,
                "size": item.size,
                "timestamp": item.formatted_time,
                "preview": item.preview,
                "is_image_preview": false
            ]
        ])
    }

    public func listItems() -> [String: Any] {
        lock.lock()
        let snapshot = items
        lock.unlock()

        let list: [[String: Any]] = snapshot.map { item in
            var dict: [String: Any] = [
                "id": item.id,
                "type": item.type,
                "content_type": item.content_type,
                "size": item.size,
                "timestamp": item.formatted_time,
                "preview": item.preview,
                "is_image_preview": item.is_image_preview ?? false
            ]
            if item.type == "file", let fname = item.filename {
                dict["filename"] = fname
            }
            return dict
        }

        return [
            "status": "success",
            "items": list,
            "count": list.count
        ]
    }

    public func getItem(id: Int, download: Bool) -> ClipboardGetResult {
        lock.lock()
        let found = items.first(where: { $0.id == id })
        lock.unlock()

        guard let item = found else {
            return .notFound
        }

        if item.type == "file" {
            let safeName = FileService.sanitizeFilename(item.filename ?? "file")
            let rawData = (item.data.flatMap { Data(base64Encoded: $0) }) ?? Data()
            let ext = URL(fileURLWithPath: safeName).pathExtension
            let mime = Router.mimeType(for: ext)
            let disposition = (download || !mime.hasPrefix("image/")) ? "attachment" : "inline"
            return .download(data: rawData, filename: safeName.isEmpty ? "file" : safeName, mimeType: mime, disposition: disposition)
        }

        if download {
            let textBytes = Data((item.data ?? "").utf8)
            return .download(data: textBytes, filename: "pasted-text-\(id).txt", mimeType: "text/plain; charset=utf-8", disposition: "attachment")
        }

        return .json([
            "status": "success",
            "item": [
                "id": item.id,
                "type": item.type,
                "content_type": item.content_type,
                "data": item.data ?? "",
                "size": item.size,
                "timestamp": item.formatted_time
            ]
        ])
    }

    public func downloadZip(itemIds: [Int]) -> ClipboardZipResult {
        guard !itemIds.isEmpty else {
            return .badRequest("No item_ids provided")
        }
        let idSet = Set(itemIds)

        lock.lock()
        let targets = items.filter { idSet.contains($0.id) }
        lock.unlock()

        guard !targets.isEmpty else {
            return .notFound("No matching clipboard items found")
        }

        try? storagePaths.ensureDirectoriesExist()
        let stagingDir = storagePaths.tempChunksDir.appendingPathComponent("clipzip_\(UUID().uuidString)", isDirectory: true)
        let zipURL = storagePaths.tempChunksDir.appendingPathComponent("clipboard_selection_\(UUID().uuidString).zip")
        defer { try? FileManager.default.removeItem(at: stagingDir) }

        do {
            try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true)
            var usedNames: Set<String> = []
            var entries: [ZipArchiveWriter.Entry] = []

            for item in targets {
                let rawName: String
                let fileBytes: Data
                if item.type == "file" {
                    rawName = FileService.sanitizeFilename(item.filename ?? "file-\(item.id)")
                    fileBytes = (item.data.flatMap { Data(base64Encoded: $0) }) ?? Data()
                } else {
                    rawName = "clipboard-text-\(item.id).txt"
                    fileBytes = Data((item.data ?? "").utf8)
                }

                var candidate = rawName.isEmpty ? "file-\(item.id)" : rawName
                let baseURL = URL(fileURLWithPath: candidate)
                let stem = baseURL.deletingPathExtension().lastPathComponent
                let ext = baseURL.pathExtension
                var counter = 1
                while usedNames.contains(candidate) {
                    candidate = ext.isEmpty ? "\(stem)_\(counter)" : "\(stem)_\(counter).\(ext)"
                    counter += 1
                }
                usedNames.insert(candidate)

                let tempFile = stagingDir.appendingPathComponent(candidate)
                try fileBytes.write(to: tempFile, options: .atomic)
                entries.append(ZipArchiveWriter.Entry(sourceURL: tempFile, archivePath: candidate))
            }

            try ZipArchiveWriter.writeArchive(entries: entries, to: zipURL)
            let size = VersionStore.fileSize(zipURL)
            return .archive(url: zipURL, size: size)
        } catch {
            try? FileManager.default.removeItem(at: zipURL)
            return .failure("Failed to create ZIP archive: \(error.localizedDescription)")
        }
    }

    public func clearAll() -> FileOperationResult {
        lock.lock()
        items.removeAll()
        saveHistoryLocked()
        lock.unlock()

        webSocketHub?.broadcastClipboardRefresh()
        return FileOperationResult(payload: ["status": "success", "msg": "Clipboard cleared", "message": "Clipboard cleared"])
    }

    public func deleteItem(id: Int) -> FileOperationResult {
        lock.lock()
        guard let idx = items.firstIndex(where: { $0.id == id }) else {
            lock.unlock()
            return FileOperationResult(statusCode: 404, payload: ["status": "error", "msg": "Item not found", "message": "Item not found"])
        }
        items.remove(at: idx)
        saveHistoryLocked()
        lock.unlock()

        webSocketHub?.broadcastClipboardRefresh()
        return FileOperationResult(payload: ["status": "success", "msg": "Item \(id) deleted", "message": "Item \(id) deleted"])
    }

    private static func formatTime(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "hh:mm:ss a"
        return formatter.string(from: date)
    }
}
