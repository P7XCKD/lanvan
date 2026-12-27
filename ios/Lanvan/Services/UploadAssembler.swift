import Foundation
import CryptoKit

public struct UploadManifest: Codable, Sendable {
    public var file_id: String
    public var filename: String
    public var expected_parts: Int
    public var total_size: Int64
    public var chunk_size: Int
    public var received_parts: [Int]
    public var updated_at: Double
}

public struct ResolvedUploadDestination: Sendable {
    public let targetDirectory: URL
    public let filename: String
    public let fullPath: URL
    public let relativePath: String
    public let chunkPrefix: String
}

/// Manages streaming chunked uploads, persistent `.manifest.json` resumability,
/// buffered assembly, integrity verification, and direct `/upload` commits.
public final class UploadAssembler: @unchecked Sendable {
    public let storagePaths: StoragePaths
    public let versionStore: VersionStore
    private let webSocketHub: WebSocketHub?
    private let lock = NSRecursiveLock()
    private let maxSessionIdleSeconds: Double = 900

    public init(storagePaths: StoragePaths, versionStore: VersionStore, webSocketHub: WebSocketHub? = nil) {
        self.storagePaths = storagePaths
        self.versionStore = versionStore
        self.webSocketHub = webSocketHub
    }

    // MARK: - Path Resolution (Matches UploadPathResolver)

    public func resolveUploadPath(parentPath: String?, rawFilename: String) -> ResolvedUploadDestination? {
        let decodedParent = (parentPath?.removingPercentEncoding ?? parentPath ?? "").replacingOccurrences(of: "\\", with: "/")
        let decodedFilename = (rawFilename.removingPercentEncoding ?? rawFilename).replacingOccurrences(of: "\\", with: "/")

        guard !decodedFilename.isEmpty,
              !decodedFilename.hasPrefix("/"),
              !(decodedFilename.count >= 2 && decodedFilename[decodedFilename.index(decodedFilename.startIndex, offsetBy: 1)] == ":") else {
            return nil
        }

        let rawFileParts = decodedFilename.split(separator: "/").map(String.init).filter { !$0.isEmpty }
        let rawParentParts = decodedParent.split(separator: "/").map(String.init).filter { !$0.isEmpty }
        if rawFileParts.contains(".") || rawFileParts.contains("..") || rawParentParts.contains(".") || rawParentParts.contains("..") {
            return nil
        }

        var filenameParts = rawFileParts
        let parentParts = rawParentParts.filter { $0 != "Home" }

        if !parentParts.isEmpty && filenameParts.count > parentParts.count && Array(filenameParts.prefix(parentParts.count)) == parentParts {
            filenameParts = Array(filenameParts.dropFirst(parentParts.count))
        } else if !parentParts.isEmpty && filenameParts.count >= 2 && filenameParts.first == parentParts.first {
            filenameParts = Array(filenameParts.dropFirst())
        }

        let safeParent = parentParts.compactMap { p -> String? in
            let s = FileService.sanitizeFilename(p)
            return s.isEmpty ? nil : s
        }
        var safeFileParts = filenameParts.compactMap { p -> String? in
            let s = FileService.sanitizeFilename(p)
            return s.isEmpty ? nil : s
        }
        if safeFileParts.isEmpty {
            safeFileParts = ["unnamed_file"]
        }

        var targetDir = storagePaths.uploadsDir
        for p in safeParent {
            targetDir = targetDir.appendingPathComponent(p, isDirectory: true)
        }
        for p in safeFileParts.dropLast() {
            targetDir = targetDir.appendingPathComponent(p, isDirectory: true)
        }

        let finalFilename = safeFileParts.last ?? "unnamed_file"
        let fullPath = targetDir.appendingPathComponent(finalFilename)

        let rootStd = storagePaths.uploadsDir.resolvingSymlinksInPath().standardizedFileURL.path
        let targetStd = fullPath.resolvingSymlinksInPath().standardizedFileURL.path
        let prefix = rootStd.hasSuffix("/") ? rootStd : (rootStd + "/")
        guard targetStd.hasPrefix(prefix) else { return nil }

        let relParts = safeParent + safeFileParts
        let relPath = relParts.joined(separator: "/")
        let chunkPrefix = relPath.replacingOccurrences(of: "/", with: "__")

        return ResolvedUploadDestination(
            targetDirectory: targetDir,
            filename: finalFilename,
            fullPath: fullPath,
            relativePath: relPath,
            chunkPrefix: chunkPrefix
        )
    }

    // MARK: - Chunk Size Recommendation

    public func getOptimalChunkSizeResponse(fileSize: Int64) -> [String: Any] {
        let optimal: Int
        if fileSize < 10 * 1024 * 1024 {
            optimal = 256 * 1024
        } else if fileSize < 100 * 1024 * 1024 {
            optimal = 512 * 1024
        } else if fileSize < 500 * 1024 * 1024 {
            optimal = 1024 * 1024
        } else {
            optimal = 2 * 1024 * 1024
        }

        let physMemMB = Int(ProcessInfo.processInfo.physicalMemory / (1024 * 1024))
        let isLowMem = physMemMB <= 3072
        let estimated = max(1, Int(fileSize / Int64(optimal)))

        return [
            "status": "success",
            "optimal_chunk_size": optimal,
            "chunk_size_kb": optimal / 1024,
            "chunk_size_mb": round((Double(optimal) / (1024.0 * 1024.0)) * 100.0) / 100.0,
            "system_info": [
                "platform": "ios",
                "available_memory_mb": physMemMB,
                "is_low_memory": isLowMem,
                "cpu_usage": 0.0
            ],
            "recommendations": [
                "use_concurrent_uploads": fileSize > 100 * 1024 * 1024,
                "enable_progress_reporting": fileSize > 50 * 1024 * 1024,
                "estimated_chunks": estimated
            ]
        ]
    }

    // MARK: - Chunk Upload & Manifest Resumability

    public func handleUploadChunk(
        tempChunkURL: URL,
        chunkSize: Int64,
        filename: String,
        partNumber: Int,
        totalParts: Int?,
        parentPath: String?,
        fileSize: Int64?,
        chunkSizeParam: Int?
    ) -> FileOperationResult {
        guard !filename.isEmpty, partNumber >= 1 else {
            try? FileManager.default.removeItem(at: tempChunkURL)
            return FileOperationResult(statusCode: 400, payload: ["status": "error", "msg": "Invalid part number or filename"])
        }
        if let totalParts, partNumber > totalParts {
            try? FileManager.default.removeItem(at: tempChunkURL)
            return FileOperationResult(statusCode: 400, payload: ["status": "error", "msg": "Part number \(partNumber) exceeds total parts \(totalParts)."])
        }
        guard chunkSize > 0 else {
            try? FileManager.default.removeItem(at: tempChunkURL)
            return FileOperationResult(statusCode: 400, payload: ["status": "error", "msg": "Chunk \(partNumber) is empty"])
        }
        guard let resolved = resolveUploadPath(parentPath: parentPath, rawFilename: filename) else {
            try? FileManager.default.removeItem(at: tempChunkURL)
            return FileOperationResult(statusCode: 400, payload: ["status": "error", "msg": "Validation failed: invalid path or filename"])
        }

        try? storagePaths.ensureDirectoriesExist()
        let fm = FileManager.default
        let destPartURL = storagePaths.tempChunksDir.appendingPathComponent("\(resolved.chunkPrefix).part\(partNumber)")

        lock.lock()
        defer { lock.unlock() }

        // Clear any prior finalization receipt when a new chunk session starts
        try? fm.removeItem(at: finalizedReceiptURL(chunkPrefix: resolved.chunkPrefix))

        if let existingManifest = loadManifest(chunkPrefix: resolved.chunkPrefix) {
            if let totalParts, existingManifest.expected_parts != totalParts {
                try? fm.removeItem(at: tempChunkURL)
                return FileOperationResult(statusCode: 409, payload: [
                    "status": "error",
                    "msg": "Chunk session conflict: expected_parts mismatch (\(existingManifest.expected_parts) vs \(totalParts))"
                ])
            }
            if let fileSize, fileSize > 0, existingManifest.total_size > 0, existingManifest.total_size != fileSize {
                try? fm.removeItem(at: tempChunkURL)
                return FileOperationResult(statusCode: 409, payload: [
                    "status": "error",
                    "msg": "Chunk session conflict: file_size mismatch"
                ])
            }
        }

        if fm.fileExists(atPath: destPartURL.path) {
            let existingSize = VersionStore.fileSize(destPartURL)
            if existingSize == chunkSize &&
               VersionStore.computeSHA256(fileURL: destPartURL) == VersionStore.computeSHA256(fileURL: tempChunkURL) {
                try? fm.removeItem(at: tempChunkURL)
            } else {
                try? fm.removeItem(at: tempChunkURL)
                return FileOperationResult(statusCode: 409, payload: [
                    "status": "error",
                    "msg": "Conflicting duplicate chunk \(partNumber)"
                ])
            }
        } else {
            do {
                try fm.moveItem(at: tempChunkURL, to: destPartURL)
            } catch {
                try? fm.removeItem(at: tempChunkURL)
                return FileOperationResult(statusCode: 500, payload: ["status": "error", "msg": "Failed to save chunk \(partNumber): \(error.localizedDescription)"])
            }
        }

        var manifest = loadManifest(chunkPrefix: resolved.chunkPrefix) ?? UploadManifest(
            file_id: resolved.relativePath,
            filename: resolved.relativePath,
            expected_parts: totalParts ?? partNumber,
            total_size: fileSize ?? 0,
            chunk_size: chunkSizeParam ?? Int(chunkSize),
            received_parts: [],
            updated_at: Date().timeIntervalSince1970
        )
        if let totalParts { manifest.expected_parts = totalParts }
        if let fileSize, fileSize > 0 { manifest.total_size = fileSize }
        if let chunkSizeParam, chunkSizeParam > 0 { manifest.chunk_size = chunkSizeParam }
        if !manifest.received_parts.contains(partNumber) {
            manifest.received_parts.append(partNumber)
            manifest.received_parts.sort()
        }
        manifest.updated_at = Date().timeIntervalSince1970
        saveManifest(manifest, chunkPrefix: resolved.chunkPrefix)

        let pct = Double(manifest.received_parts.count) / Double(max(1, manifest.expected_parts)) * 100.0
        let approxUploaded = min(manifest.total_size > 0 ? manifest.total_size : Int64(manifest.received_parts.count) * chunkSize, Int64(manifest.received_parts.count) * Int64(max(1, manifest.chunk_size)))
        webSocketHub?.updateUploadProgress(uploadId: resolved.relativePath, progressData: [
            "status": "uploading",
            "filename": resolved.filename,
            "part_number": partNumber,
            "total_parts": manifest.expected_parts,
            "progress": pct,
            "uploaded_size": approxUploaded,
            "total_size": manifest.total_size
        ])

        let chunkMB = round((Double(chunkSize) / (1024.0 * 1024.0)) * 10.0) / 10.0
        return FileOperationResult(payload: [
            "status": "success",
            "msg": "Chunk \(partNumber) uploaded (\(chunkMB)MB)",
            "part_number": partNumber,
            "total_parts": totalParts as Any,
            "chunk_size_mb": chunkMB,
            "chunk_written_size": chunkSize,
            "protocol": "HTTP"
        ])
    }

    public func getResumeStatus(
        filename: String,
        totalParts: Int,
        fileSize: Int64,
        chunkSize: Int,
        parentPath: String?
    ) -> [String: Any] {
        guard let resolved = resolveUploadPath(parentPath: parentPath, rawFilename: filename) else {
            return ["resumable": false, "received_parts": []]
        }

        lock.lock()
        defer { lock.unlock() }

        let manifestFile = manifestURL(chunkPrefix: resolved.chunkPrefix)
        let manifestExists = FileManager.default.fileExists(atPath: manifestFile.path)
        let manifest = loadManifest(chunkPrefix: resolved.chunkPrefix)
        if manifestExists && manifest == nil {
            // Corrupted manifest on disk: clean up orphaned session rather than resuming mismatched chunks
            cleanupSessionArtifacts(chunkPrefix: resolved.chunkPrefix)
            return ["resumable": false, "received_parts": []]
        }
        if let manifest {
            if manifest.expected_parts != totalParts {
                return ["resumable": false, "received_parts": []]
            }
            if fileSize > 0 && manifest.total_size > 0 && manifest.total_size != fileSize {
                return ["resumable": false, "received_parts": []]
            }
            if chunkSize > 0 && manifest.chunk_size > 0 && manifest.chunk_size != chunkSize {
                return ["resumable": false, "received_parts": []]
            }
        }

        let received = scanDiskPartNumbers(chunkPrefix: resolved.chunkPrefix)
        if received.isEmpty {
            return ["resumable": false, "received_parts": []]
        }
        return [
            "resumable": true,
            "received_parts": received,
            "last_assembled_chunk": 0
        ]
    }

    // MARK: - Finalization (Buffered Streaming + Integrity Checks)

    public func finalizeUpload(
        filename: String,
        totalParts: Int,
        parentPath: String?,
        expectedSize: Int64?,
        expectedSHA256: String?
    ) -> FileOperationResult {
        guard totalParts >= 1, let resolved = resolveUploadPath(parentPath: parentPath, rawFilename: filename) else {
            return FileOperationResult(statusCode: 400, payload: ["status": "error", "msg": "Invalid filename or total_parts"])
        }

        lock.lock()
        defer { lock.unlock() }

        let fm = FileManager.default
        // Idempotent guard: only report already finalized when chunks are gone AND a matching finalization receipt exists.
        let diskParts = scanDiskPartNumbers(chunkPrefix: resolved.chunkPrefix)
        if diskParts.isEmpty,
           fm.fileExists(atPath: resolved.fullPath.path),
           let receipt = loadFinalizedReceipt(chunkPrefix: resolved.chunkPrefix) {
            if let expectedSize, expectedSize > 0, receipt.size != expectedSize {
                return FileOperationResult(statusCode: 409, payload: [
                    "status": "error",
                    "msg": "Finalized file size mismatch"
                ])
            }
            if let expectedSHA256, !expectedSHA256.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               receipt.sha256.lowercased() != expectedSHA256.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
                return FileOperationResult(statusCode: 409, payload: [
                    "status": "error",
                    "msg": "Finalized file SHA-256 mismatch"
                ])
            }
            return FileOperationResult(payload: [
                "status": "success",
                "msg": "File '\(resolved.filename)' already finalized",
                "filename": resolved.filename,
                "streaming_assembly": false,
                "assembly_method": "buffered chunk combination",
                "protocol": "HTTP",
                "security_validated": true
            ])
        }

        // Verify all parts 1...totalParts exist on disk and sum total size
        var partURLs: [URL] = []
        var totalPartBytes: Int64 = 0
        for p in 1...totalParts {
            let partURL = storagePaths.tempChunksDir.appendingPathComponent("\(resolved.chunkPrefix).part\(p)")
            guard fm.fileExists(atPath: partURL.path) else {
                DiagnosticLogger.shared.log("UPLOAD", "Finalize failed: missing chunk \(p) for \(resolved.relativePath)")
                return FileOperationResult(statusCode: 400, payload: ["status": "error", "msg": "Missing chunk \(p)"])
            }
            totalPartBytes += VersionStore.fileSize(partURL)
            partURLs.append(partURL)
        }

        if let freeBytes = storagePaths.freeDiskSpaceBytes(),
           freeBytes < totalPartBytes + 10 * 1024 * 1024 {
            DiagnosticLogger.shared.log("UPLOAD", "Insufficient free space for \(resolved.relativePath): need \(totalPartBytes), free \(freeBytes)")
            return FileOperationResult(statusCode: 507, payload: [
                "status": "error",
                "msg": "Insufficient device storage to assemble file (need \(totalPartBytes / (1024 * 1024)) MB free)"
            ])
        }

        DiagnosticLogger.shared.log("UPLOAD", "Assembling \(resolved.relativePath) (\(totalParts) parts, \(totalPartBytes) bytes)")

        try? fm.createDirectory(at: resolved.targetDirectory, withIntermediateDirectories: true)
        let stagingURL = resolved.targetDirectory.appendingPathComponent("\(resolved.filename).chunk.tmp")
        if fm.fileExists(atPath: stagingURL.path) {
            try? fm.removeItem(at: stagingURL)
        }

        var hasher = SHA256()
        var assembledBytes: Int64 = 0
        do {
            fm.createFile(atPath: stagingURL.path, contents: nil)
            let outHandle = try FileHandle(forWritingTo: stagingURL)
            defer { try? outHandle.close() }

            for partURL in partURLs {
                let inHandle = try FileHandle(forReadingFrom: partURL)
                defer { try? inHandle.close() }
                var keepReading = true
                while keepReading {
                    try autoreleasepool {
                        if let buf = try inHandle.read(upToCount: 512 * 1024), !buf.isEmpty {
                            try outHandle.write(contentsOf: buf)
                            hasher.update(data: buf)
                            assembledBytes += Int64(buf.count)
                        } else {
                            keepReading = false
                        }
                    }
                }
            }
        } catch {
            try? fm.removeItem(at: stagingURL)
            DiagnosticLogger.shared.log("UPLOAD", "File assembly failed for \(resolved.relativePath): \(error.localizedDescription)")
            return FileOperationResult(statusCode: 500, payload: ["status": "error", "msg": "File assembly failed: \(error.localizedDescription)"])
        }

        // Verify expected_size and expected_sha256 before committing
        let actualSize = assembledBytes
        if let expectedSize, expectedSize > 0, actualSize != expectedSize {
            try? fm.removeItem(at: stagingURL)
            DiagnosticLogger.shared.log("UPLOAD", "Size mismatch for \(resolved.relativePath): expected \(expectedSize), got \(actualSize)")
            return FileOperationResult(statusCode: 400, payload: [
                "status": "error",
                "msg": "Transfer integrity check failed: expected \(expectedSize) bytes, got \(actualSize) bytes"
            ])
        }

        let actualSHA256 = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        if let expectedSHA256, !expectedSHA256.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if actualSHA256.lowercased() != expectedSHA256.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
                try? fm.removeItem(at: stagingURL)
                DiagnosticLogger.shared.log("UPLOAD", "SHA-256 mismatch for \(resolved.relativePath)")
                return FileOperationResult(statusCode: 400, payload: [
                    "status": "error",
                    "msg": "Transfer integrity check failed: SHA-256 checksum mismatch"
                ])
            }
        }

        let parentRel = resolved.relativePath.contains("/")
            ? String(resolved.relativePath[..<resolved.relativePath.lastIndex(of: "/")!])
            : ""
        let (committed, _) = versionStore.createVersionTransaction(
            targetDir: parentRel,
            filename: resolved.filename,
            incomingFileURL: stagingURL,
            uploadedBy: "chunk_assembly",
            changeType: "uploaded",
            mimeType: Router.mimeType(for: URL(fileURLWithPath: resolved.filename).pathExtension),
            precomputedHash: actualSHA256
        )

        guard committed else {
            try? fm.removeItem(at: stagingURL)
            DiagnosticLogger.shared.log("UPLOAD", "Failed to commit assembled file \(resolved.relativePath)")
            webSocketHub?.failUpload(uploadId: resolved.relativePath, message: "Failed to commit assembled file")
            return FileOperationResult(statusCode: 500, payload: ["status": "error", "msg": "Failed to commit assembled file"])
        }

        DiagnosticLogger.shared.log("UPLOAD", "Finalized \(resolved.relativePath) (\(actualSize) bytes)")

        // Clean up temp chunks & manifest ONLY AFTER atomic commit succeeds
        for partURL in partURLs {
            try? fm.removeItem(at: partURL)
        }
        removeManifest(chunkPrefix: resolved.chunkPrefix)
        saveFinalizedReceipt(
            FinalizedReceipt(size: actualSize, sha256: actualSHA256, finalized_at: Date().timeIntervalSince1970),
            chunkPrefix: resolved.chunkPrefix
        )

        webSocketHub?.completeUpload(
            uploadId: resolved.relativePath,
            finalData: ["status": "success", "filename": resolved.filename],
            files: [resolved.filename]
        )
        webSocketHub?.broadcastFileEvent(action: "upload", targetDir: parentRel, path: resolved.filename)

        return FileOperationResult(payload: [
            "status": "success",
            "msg": "File '\(resolved.filename)' uploaded successfully via HTTP (buffered chunk combination)",
            "filename": resolved.filename,
            "streaming_assembly": false,
            "assembly_method": "buffered chunk combination",
            "protocol": "HTTP",
            "security_validated": true
        ])
    }

    // MARK: - Direct Multi-File Upload (/upload, /upload-auto)

    public func commitDirectUploads(
        uploadedParts: [MultipartStreamParser.UploadedPart],
        parentPath: String?
    ) -> FileOperationResult {
        guard !uploadedParts.isEmpty else {
            return FileOperationResult(statusCode: 400, payload: ["status": "error", "msg": "No files uploaded"])
        }

        var uploadedNames: [String] = []
        var failedCount = 0
        var invalidPathCount = 0

        for part in uploadedParts {
            guard let resolved = resolveUploadPath(parentPath: parentPath, rawFilename: part.filename) else {
                try? FileManager.default.removeItem(at: part.tempURL)
                failedCount += 1
                invalidPathCount += 1
                continue
            }

            let parentRel = resolved.relativePath.contains("/")
                ? String(resolved.relativePath[..<resolved.relativePath.lastIndex(of: "/")!])
                : ""
            let (ok, _) = versionStore.createVersionTransaction(
                targetDir: parentRel,
                filename: resolved.filename,
                incomingFileURL: part.tempURL,
                uploadedBy: "upload",
                changeType: "uploaded",
                mimeType: Router.mimeType(for: URL(fileURLWithPath: resolved.filename).pathExtension)
            )
            if ok {
                uploadedNames.append(resolved.filename)
            } else {
                try? FileManager.default.removeItem(at: part.tempURL)
                failedCount += 1
            }
        }

        if uploadedNames.isEmpty {
            let status = (invalidPathCount > 0 && invalidPathCount == failedCount) ? 400 : 500
            let msg = (status == 400) ? "Invalid filename or upload path" : "All uploads failed"
            return FileOperationResult(statusCode: status, payload: [
                "status": "error",
                "msg": msg,
                "protocol": "HTTP"
            ])
        }

        let cleanParent = FileService.cleanParentPath(parentPath)
        webSocketHub?.notifyFileListUpdated(files: uploadedNames)
        webSocketHub?.broadcastFileEvent(
            action: "upload",
            targetDir: cleanParent,
            path: uploadedNames.joined(separator: ", ")
        )

        return FileOperationResult(payload: [
            "status": "success",
            "msg": "\(uploadedNames.count) file(s) uploaded via HTTP",
            "files": uploadedNames,
            "protocol": "HTTP",
            "total_files_processed": uploadedParts.count,
            "files_uploaded": uploadedNames.count,
            "files_skipped": failedCount
        ])
    }

    // MARK: - Cancel & Stale Cleanup

    public func cancelUpload(filename: String, parentPath: String?) -> FileOperationResult {
        guard let resolved = resolveUploadPath(parentPath: parentPath, rawFilename: filename) else {
            return FileOperationResult(payload: ["status": "success", "msg": "Cleaned up 0 temporary file(s)", "deleted_files": 0])
        }

        lock.lock()
        defer { lock.unlock() }

        let fm = FileManager.default
        var deleted = 0
        if let files = try? fm.contentsOfDirectory(at: storagePaths.tempChunksDir, includingPropertiesForKeys: nil) {
            for f in files where f.lastPathComponent.hasPrefix("\(resolved.chunkPrefix).part") {
                try? fm.removeItem(at: f)
                deleted += 1
            }
        }
        removeManifest(chunkPrefix: resolved.chunkPrefix)
        let staging = resolved.targetDirectory.appendingPathComponent("\(resolved.filename).chunk.tmp")
        if fm.fileExists(atPath: staging.path) {
            try? fm.removeItem(at: staging)
            deleted += 1
        }

        webSocketHub?.failUpload(uploadId: resolved.relativePath, message: "Upload cancelled")

        return FileOperationResult(payload: [
            "status": "success",
            "msg": "Cleaned up \(deleted) temporary file(s)",
            "deleted_files": deleted
        ])
    }

    // MARK: - Manifest & Receipt Persistence Helpers

    private struct FinalizedReceipt: Codable {
        let size: Int64
        let sha256: String
        let finalized_at: Double
    }

    private func finalizedReceiptURL(chunkPrefix: String) -> URL {
        storagePaths.tempChunksDir.appendingPathComponent("\(chunkPrefix).finalized.json")
    }

    private func loadFinalizedReceipt(chunkPrefix: String) -> FinalizedReceipt? {
        let url = finalizedReceiptURL(chunkPrefix: chunkPrefix)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(FinalizedReceipt.self, from: data)
    }

    private func saveFinalizedReceipt(_ receipt: FinalizedReceipt, chunkPrefix: String) {
        guard let data = try? JSONEncoder().encode(receipt) else { return }
        try? data.write(to: finalizedReceiptURL(chunkPrefix: chunkPrefix), options: .atomic)
    }

    private func cleanupSessionArtifacts(chunkPrefix: String) {
        let fm = FileManager.default
        if let files = try? fm.contentsOfDirectory(at: storagePaths.tempChunksDir, includingPropertiesForKeys: nil) {
            for f in files where f.lastPathComponent.hasPrefix("\(chunkPrefix).part") {
                try? fm.removeItem(at: f)
            }
        }
        removeManifest(chunkPrefix: chunkPrefix)
    }

    public func cleanupStaleUploads(maxAgeSeconds: Double? = nil) -> Int {
        lock.lock()
        defer { lock.unlock() }
        let cutoff = Date().timeIntervalSince1970 - (maxAgeSeconds ?? maxSessionIdleSeconds)
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: storagePaths.tempChunksDir, includingPropertiesForKeys: [.contentModificationDateKey]) else {
            return 0
        }
        var removed = 0
        for entry in entries {
            let name = entry.lastPathComponent
            if name.hasSuffix(".manifest.json") {
                let prefix = String(name.dropLast(".manifest.json".count))
                if let m = loadManifest(chunkPrefix: prefix) {
                    if m.updated_at < cutoff {
                        cleanupSessionArtifacts(chunkPrefix: prefix)
                        removed += 1
                    }
                } else {
                    cleanupSessionArtifacts(chunkPrefix: prefix)
                    removed += 1
                }
            } else if name.hasSuffix(".finalized.json") || name.hasSuffix(".parttmp") {
                let attrs = try? entry.resourceValues(forKeys: [.contentModificationDateKey])
                if let mtime = attrs?.contentModificationDate, mtime.timeIntervalSince1970 < cutoff {
                    try? fm.removeItem(at: entry)
                    removed += 1
                }
            }
        }
        return removed
    }

    /// Removes leftover `*.chunk.tmp` staging files in `uploadsDir` from crashed/interrupted assembly runs.
    @discardableResult
    public func cleanupOrphanedStagingFiles() -> Int {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: storagePaths.uploadsDir, includingPropertiesForKeys: [.isRegularFileKey]) else {
            return 0
        }
        var removed = 0
        for case let fileURL as URL in enumerator {
            if fileURL.lastPathComponent.hasSuffix(".chunk.tmp") {
                try? fm.removeItem(at: fileURL)
                removed += 1
            }
        }
        if removed > 0 {
            DiagnosticLogger.shared.log("STORAGE", "Removed \(removed) orphaned .chunk.tmp file(s)")
        }
        return removed
    }

    private func manifestURL(chunkPrefix: String) -> URL {
        storagePaths.tempChunksDir.appendingPathComponent("\(chunkPrefix).manifest.json")
    }

    private func loadManifest(chunkPrefix: String) -> UploadManifest? {
        let url = manifestURL(chunkPrefix: chunkPrefix)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(UploadManifest.self, from: data)
    }

    private func saveManifest(_ manifest: UploadManifest, chunkPrefix: String) {
        let url = manifestURL(chunkPrefix: chunkPrefix)
        let tmp = url.appendingPathExtension("tmp")
        guard let data = try? JSONEncoder().encode(manifest) else { return }
        try? data.write(to: tmp, options: .atomic)
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) {
            _ = try? fm.replaceItemAt(url, withItemAt: tmp)
        } else {
            try? fm.moveItem(at: tmp, to: url)
        }
    }

    private func removeManifest(chunkPrefix: String) {
        let url = manifestURL(chunkPrefix: chunkPrefix)
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.removeItem(at: url.appendingPathExtension("tmp"))
    }

    private func scanDiskPartNumbers(chunkPrefix: String) -> [Int] {
        let prefix = "\(chunkPrefix).part"
        guard let entries = try? FileManager.default.contentsOfDirectory(at: storagePaths.tempChunksDir, includingPropertiesForKeys: nil) else {
            return []
        }
        return entries.compactMap { url -> Int? in
            let name = url.lastPathComponent
            guard name.hasPrefix(prefix) else { return nil }
            return Int(name.dropFirst(prefix.count))
        }.sorted()
    }
}
