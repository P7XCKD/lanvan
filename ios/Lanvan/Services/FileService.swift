import Foundation

public struct FileOperationResult: Sendable {
    public let statusCode: Int
    public let payload: [String: Any]

    public init(statusCode: Int = 200, payload: [String: Any]) {
        self.statusCode = statusCode
        self.payload = payload
    }
}

public enum DownloadResolution: Sendable {
    case notFound
    case redirectToFolder(String)
    case notModified(etag: String)
    case invalidRange(fileSize: Int64)
    case full(url: URL, safeName: String, mimeType: String, fileSize: Int64, etag: String, disposition: String)
    case partial(url: URL, safeName: String, mimeType: String, fileSize: Int64, start: Int64, end: Int64, etag: String, disposition: String)
}

/// Implements Lanvan's file, folder, and HTTP Range download semantics inside `uploadsDir`.
public final class FileService: @unchecked Sendable {
    public let storagePaths: StoragePaths
    public let versionStore: VersionStore
    private let onFileEvent: (@Sendable (String, String, String) -> Void)?

    public init(
        storagePaths: StoragePaths,
        versionStore: VersionStore,
        onFileEvent: (@Sendable (String, String, String) -> Void)? = nil
    ) {
        self.storagePaths = storagePaths
        self.versionStore = versionStore
        self.onFileEvent = onFileEvent
    }

    // MARK: - Validation & Path Resolution

    public static func sanitizeFilename(_ raw: String) -> String {
        let normalized = raw.replacingOccurrences(of: "\0", with: "")
            .replacingOccurrences(of: "\\", with: "/")
        let lastComponent = normalized.split(separator: "/").last.map(String.init) ?? ""
        let trimmed = lastComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "." || trimmed == ".." || trimmed.contains("..") {
            return ""
        }
        return trimmed
    }

    public static func cleanParentPath(_ raw: String?) -> String {
        guard let raw else { return "" }
        let decoded = raw.removingPercentEncoding ?? raw
        let parts = decoded
            .replacingOccurrences(of: "\\", with: "/")
            .split(separator: "/")
            .map(String.init)
            .filter { !$0.isEmpty && $0 != "." && $0 != "Home" }
        if parts.contains("..") { return "__TRAVERSAL__" }
        return parts.joined(separator: "/")
    }

    private func resolveTargetDir(_ parentPath: String?) -> URL? {
        let cleaned = Self.cleanParentPath(parentPath)
        if cleaned == "__TRAVERSAL__" { return nil }
        let candidate = cleaned.isEmpty
            ? storagePaths.uploadsDir
            : storagePaths.uploadsDir.appendingPathComponent(cleaned, isDirectory: true)
        return isWithinUploadsRoot(candidate) ? candidate : nil
    }

    private func isWithinUploadsRoot(_ url: URL) -> Bool {
        let rootStd = storagePaths.uploadsDir.resolvingSymlinksInPath().standardizedFileURL.path
        let targetStd = url.resolvingSymlinksInPath().standardizedFileURL.path
        let prefix = rootStd.hasSuffix("/") ? rootStd : (rootStd + "/")
        return targetStd == rootStd || targetStd.hasPrefix(prefix)
    }

    // MARK: - Listing

    public func listRootFiles() -> [[String: Any]] {
        try? storagePaths.ensureDirectoriesExist()
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: storagePaths.uploadsDir,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var items: [[String: Any]] = []
        for url in entries {
            let name = url.lastPathComponent
            if name.hasPrefix(".") || name.hasSuffix(".tmp") { continue }
            let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .fileSizeKey, .contentModificationDateKey])
            let mtime = vals?.contentModificationDate?.timeIntervalSince1970 ?? 0

            if vals?.isDirectory == true {
                items.append([
                    "name": name,
                    "size": "--",
                    "mtime": mtime,
                    "isFolder": true
                ])
            } else if vals?.isRegularFile == true {
                let lf = versionStore.getLogicalFileByPath(targetDir: "", filename: name)
                let vCount = lf?.versionCount ?? 1
                let lfId = lf?.id ?? "lf_\(name)"
                let sizeBytes = Int64(vals?.fileSize ?? 0)
                var row: [String: Any] = [
                    "name": name,
                    "identity": name,
                    "size": Self.formatSize(sizeBytes),
                    "mtime": mtime,
                    "isFolder": false,
                    "logicalFileId": lfId,
                    "versionCount": vCount,
                    "hasVersions": (vCount > 1)
                ]
                row["latestVersionId"] = lf?.latestVersionId as Any
                items.append(row)
            }
        }
        return items.sorted { (($0["mtime"] as? Double) ?? 0) > (($1["mtime"] as? Double) ?? 0) }
    }

    public func listFolders() -> [[String: Any]] {
        try? storagePaths.ensureDirectoriesExist()
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: storagePaths.uploadsDir,
            includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var folders: [[String: Any]] = []
        for url in entries {
            let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .contentModificationDateKey])
            guard vals?.isDirectory == true else { continue }
            let (count, totalSize) = folderStats(url)
            folders.append([
                "name": url.lastPathComponent,
                "file_count": count,
                "size": totalSize,
                "size_formatted": Self.formatSize(totalSize),
                "created": vals?.contentModificationDate?.timeIntervalSince1970 ?? 0
            ])
        }
        return folders.sorted { (($0["created"] as? Double) ?? 0) > (($1["created"] as? Double) ?? 0) }
    }

    public func listFolderContents(folderPath: String) -> FileOperationResult {
        let cleaned = Self.cleanParentPath(folderPath)
        if cleaned == "__TRAVERSAL__" {
            return FileOperationResult(statusCode: 403, payload: ["status": "error", "msg": "Access denied"])
        }
        if cleaned.isEmpty {
            let rootItems = listRootFiles()
            return FileOperationResult(payload: [
                "status": "success",
                "files": rootItems,
                "files_data": rootItems,
                "count": rootItems.count,
                "folder": ""
            ])
        }

        guard let folderURL = resolveTargetDir(cleaned) else {
            return FileOperationResult(statusCode: 403, payload: ["status": "error", "msg": "Access denied"])
        }

        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folderURL.path, isDirectory: &isDir), isDir.boolValue else {
            return FileOperationResult(payload: [
                "status": "success",
                "files": [],
                "count": 0,
                "folder": folderPath
            ])
        }

        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: folderURL,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return FileOperationResult(statusCode: 500, payload: ["status": "error", "msg": "Failed to list folder contents"])
        }

        var folderItems: [[String: Any]] = []
        var fileItems: [[String: Any]] = []

        for url in entries {
            let name = url.lastPathComponent
            if name.hasSuffix(".tmp") { continue }
            let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .fileSizeKey, .contentModificationDateKey])
            let mtime = vals?.contentModificationDate?.timeIntervalSince1970 ?? 0
            let identity = "\(cleaned)/\(name)"

            if vals?.isDirectory == true {
                let (_, totalSize) = folderStats(url)
                folderItems.append([
                    "name": name,
                    "identity": identity,
                    "size": Self.formatSize(totalSize),
                    "mtime": mtime,
                    "isFolder": true
                ])
            } else if vals?.isRegularFile == true {
                let lf = versionStore.getLogicalFileByPath(targetDir: cleaned, filename: name)
                let vCount = lf?.versionCount ?? 1
                let lfId = lf?.id ?? "lf_\(name)"
                let sizeBytes = Int64(vals?.fileSize ?? 0)
                var row: [String: Any] = [
                    "name": name,
                    "identity": identity,
                    "size": Self.formatSize(sizeBytes),
                    "mtime": mtime,
                    "isFolder": false,
                    "logicalFileId": lfId,
                    "versionCount": vCount,
                    "hasVersions": (vCount > 1)
                ]
                row["latestVersionId"] = lf?.latestVersionId as Any
                fileItems.append(row)
            }
        }

        folderItems.sort { (($0["mtime"] as? Double) ?? 0) > (($1["mtime"] as? Double) ?? 0) }
        fileItems.sort { (($0["mtime"] as? Double) ?? 0) > (($1["mtime"] as? Double) ?? 0) }
        let combined = folderItems + fileItems

        return FileOperationResult(payload: [
            "status": "success",
            "files": combined,
            "files_data": combined,
            "count": combined.count,
            "folder": folderPath
        ])
    }

    // MARK: - Folder & File Mutations

    public func createFolder(name: String, parentPath: String?) -> FileOperationResult {
        let safeName = Self.sanitizeFilename(name)
        guard !safeName.isEmpty else {
            return FileOperationResult(statusCode: 400, payload: ["status": "error", "msg": "Invalid folder name"])
        }
        guard let targetDir = resolveTargetDir(parentPath) else {
            return FileOperationResult(statusCode: 403, payload: ["status": "error", "msg": "Access denied"])
        }

        let fm = FileManager.default
        try? fm.createDirectory(at: targetDir, withIntermediateDirectories: true)

        var candidateName = safeName
        var counter = 1
        var newFolderURL = targetDir.appendingPathComponent(candidateName, isDirectory: true)
        while fm.fileExists(atPath: newFolderURL.path) {
            candidateName = "\(safeName) (\(counter))"
            newFolderURL = targetDir.appendingPathComponent(candidateName, isDirectory: true)
            counter += 1
        }

        do {
            try fm.createDirectory(at: newFolderURL, withIntermediateDirectories: false)
            onFileEvent?("mkdir", Self.cleanParentPath(parentPath), candidateName)
            return FileOperationResult(payload: [
                "status": "success",
                "msg": "Folder '\(candidateName)' created",
                "folder_name": candidateName
            ])
        } catch {
            return FileOperationResult(statusCode: 500, payload: ["status": "error", "msg": "Failed to create folder: \(error.localizedDescription)"])
        }
    }

    public func renameItem(filename: String, newName: String, parentPath: String?) -> FileOperationResult {
        let safeSource = Self.sanitizeFilename(filename)
        guard !safeSource.isEmpty else {
            return FileOperationResult(statusCode: 400, payload: ["status": "error", "msg": "Invalid source name"])
        }
        let safeNew = Self.sanitizeFilename(newName)
        guard !safeNew.isEmpty else {
            return FileOperationResult(statusCode: 400, payload: ["status": "error", "msg": "Invalid target name"])
        }
        guard let targetDir = resolveTargetDir(parentPath) else {
            return FileOperationResult(statusCode: 403, payload: ["status": "error", "msg": "Access denied"])
        }

        let fm = FileManager.default
        var isSrcDir: ObjCBool = false
        let srcURL = targetDir.appendingPathComponent(safeSource)
        guard fm.fileExists(atPath: srcURL.path, isDirectory: &isSrcDir) else {
            return FileOperationResult(statusCode: 404, payload: ["status": "error", "msg": "Source not found"])
        }

        let dstURL = targetDir.appendingPathComponent(safeNew)
        if fm.fileExists(atPath: dstURL.path) {
            return FileOperationResult(statusCode: 409, payload: ["status": "error", "msg": "'\(safeNew)' already exists"])
        }

        do {
            try fm.moveItem(at: srcURL, to: dstURL)
            if isSrcDir.boolValue {
                let baseParent = Self.cleanParentPath(parentPath)
                let oldPrefix = baseParent.isEmpty ? safeSource : "\(baseParent)/\(safeSource)"
                let newPrefix = baseParent.isEmpty ? safeNew : "\(baseParent)/\(safeNew)"
                versionStore.renameFolderPrefix(oldPrefix: oldPrefix, newPrefix: newPrefix)
            } else {
                versionStore.renameLogicalFile(targetDir: parentPath, oldName: safeSource, newName: safeNew)
            }
            onFileEvent?("rename", Self.cleanParentPath(parentPath), safeNew)
            return FileOperationResult(payload: [
                "status": "success",
                "msg": "Renamed to '\(safeNew)'",
                "old_name": safeSource,
                "new_name": safeNew
            ])
        } catch {
            return FileOperationResult(statusCode: 500, payload: ["status": "error", "msg": "Cannot rename '\(safeSource)': \(error.localizedDescription)"])
        }
    }

    public func moveItem(filename: String, destination: String, sourcePath: String?) -> FileOperationResult {
        let safeName = Self.sanitizeFilename(filename)
        guard !safeName.isEmpty else {
            return FileOperationResult(statusCode: 400, payload: ["status": "error", "msg": "Invalid source filename"])
        }
        if destination.contains("..") || destination.contains("//") {
            return FileOperationResult(statusCode: 400, payload: ["status": "error", "msg": "Invalid path"])
        }

        guard let sourceDir = resolveTargetDir(sourcePath),
              let destDir = resolveTargetDir(destination) else {
            return FileOperationResult(statusCode: 403, payload: ["status": "error", "msg": "Access denied"])
        }

        let fm = FileManager.default
        let srcURL = sourceDir.appendingPathComponent(safeName)
        var isSrcDir: ObjCBool = false
        guard fm.fileExists(atPath: srcURL.path, isDirectory: &isSrcDir) else {
            return FileOperationResult(statusCode: 404, payload: ["status": "error", "msg": "Source file or directory not found"])
        }

        let dstURL = destDir.appendingPathComponent(safeName)

        if isSrcDir.boolValue {
            let srcStd = srcURL.standardizedFileURL.path
            let dstStd = dstURL.standardizedFileURL.path
            let prefix = srcStd.hasSuffix("/") ? srcStd : (srcStd + "/")
            if dstStd == srcStd || dstStd.hasPrefix(prefix) {
                return FileOperationResult(statusCode: 400, payload: ["status": "error", "msg": "Cannot move a folder into itself or its subfolder"])
            }
        }

        if fm.fileExists(atPath: dstURL.path) {
            return FileOperationResult(statusCode: 409, payload: ["status": "error", "msg": "'\(safeName)' already exists in destination"])
        }

        try? fm.createDirectory(at: destDir, withIntermediateDirectories: true)

        do {
            try fm.moveItem(at: srcURL, to: dstURL)
            if isSrcDir.boolValue {
                let cleanSrc = Self.cleanParentPath(sourcePath)
                let cleanDest = Self.cleanParentPath(destination)
                let oldPrefix = cleanSrc.isEmpty ? safeName : "\(cleanSrc)/\(safeName)"
                let newPrefix = cleanDest.isEmpty ? safeName : "\(cleanDest)/\(safeName)"
                versionStore.renameFolderPrefix(oldPrefix: oldPrefix, newPrefix: newPrefix)
            } else {
                versionStore.moveLogicalFile(oldDir: sourcePath, newDir: destination, filename: safeName)
            }
            let cleanDest = Self.cleanParentPath(destination)
            let cleanSrc = Self.cleanParentPath(sourcePath)
            onFileEvent?("move", cleanDest, safeName)
            if cleanSrc != cleanDest {
                onFileEvent?("delete", cleanSrc, safeName)
            }
            return FileOperationResult(payload: [
                "status": "success",
                "msg": "Moved '\(safeName)'"
            ])
        } catch {
            return FileOperationResult(statusCode: 500, payload: ["status": "error", "msg": "Move failed: \(error.localizedDescription)"])
        }
    }

    public func deleteFile(filename: String, parentPath: String?) -> FileOperationResult {
        if filename.contains("..") || filename.contains("/") || filename.contains("\\") {
            return FileOperationResult(statusCode: 400, payload: ["status": "error", "msg": "Invalid filename"])
        }
        let safeName = Self.sanitizeFilename(filename)
        guard !safeName.isEmpty else {
            return FileOperationResult(statusCode: 400, payload: ["status": "error", "msg": "Invalid filename"])
        }
        guard let targetDir = resolveTargetDir(parentPath) else {
            return FileOperationResult(statusCode: 403, payload: ["status": "error", "msg": "Access denied"])
        }

        let fm = FileManager.default
        let targetURL = targetDir.appendingPathComponent(safeName)
        if !fm.fileExists(atPath: targetURL.path) {
            return FileOperationResult(payload: ["status": "success", "msg": "File deleted successfully"])
        }

        do {
            if let lf = versionStore.getLogicalFileByPath(targetDir: parentPath, filename: safeName) {
                versionStore.deleteLogicalFile(logicalFileId: lf.id)
            }
            if fm.fileExists(atPath: targetURL.path) {
                try fm.removeItem(at: targetURL)
            }
            onFileEvent?("delete", Self.cleanParentPath(parentPath), safeName)
            return FileOperationResult(payload: ["status": "success", "msg": "File deleted successfully"])
        } catch {
            return FileOperationResult(statusCode: 500, payload: ["status": "error", "msg": "Failed to delete file: \(error.localizedDescription)"])
        }
    }

    public func deleteFolder(folderPath: String) -> FileOperationResult {
        let cleaned = Self.cleanParentPath(folderPath)
        if cleaned == "__TRAVERSAL__" || cleaned.isEmpty {
            return FileOperationResult(statusCode: 403, payload: ["status": "error", "msg": "Access denied"])
        }
        guard let folderURL = resolveTargetDir(cleaned) else {
            return FileOperationResult(statusCode: 403, payload: ["status": "error", "msg": "Access denied"])
        }

        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: folderURL.path, isDirectory: &isDir), isDir.boolValue else {
            return FileOperationResult(payload: ["status": "success", "msg": "Folder deleted"])
        }

        do {
            try fm.removeItem(at: folderURL)
            versionStore.deleteFolderPrefix(folderPrefix: cleaned)
            onFileEvent?("delete_folder", cleaned, cleaned)
            return FileOperationResult(payload: ["status": "success", "msg": "Folder deleted"])
        } catch {
            return FileOperationResult(statusCode: 500, payload: ["status": "error", "msg": "Failed to delete folder: \(error.localizedDescription)"])
        }
    }

    public func clearAll() -> FileOperationResult {
        do {
            try storagePaths.clearAllData()
            versionStore.resetAllMetadata()
            onFileEvent?("clear", "", "")
            return FileOperationResult(payload: [
                "status": "success",
                "msg": "All files cleared successfully"
            ])
        } catch {
            return FileOperationResult(statusCode: 500, payload: ["status": "error", "msg": "Clear failed: \(error.localizedDescription)"])
        }
    }

    // MARK: - Downloads & HTTP Range

    public func resolveDownload(
        rawPath: String,
        rangeHeader: String?,
        ifNoneMatch: String?,
        ifRange: String? = nil,
        disposition: String
    ) -> DownloadResolution {
        let decoded = (rawPath.removingPercentEncoding ?? rawPath).trimmingCharacters(in: CharacterSet(charactersIn: "/\\"))
        let cleanedRel = Self.cleanParentPath(decoded)
        if cleanedRel == "__TRAVERSAL__" || cleanedRel.isEmpty {
            return .notFound
        }

        let candidate = storagePaths.uploadsDir.appendingPathComponent(cleanedRel)
        guard isWithinUploadsRoot(candidate) else {
            return .notFound
        }

        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: candidate.path, isDirectory: &isDir) else {
            return .notFound
        }
        if isDir.boolValue {
            return .redirectToFolder(cleanedRel)
        }

        let attrs = try? fm.attributesOfItem(atPath: candidate.path)
        let fileSize = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        let mtimeNS = Int64(((attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0) * 1_000_000_000)
        let etag = "\"\(String(mtimeNS, radix: 16))-\(String(fileSize, radix: 16))\""

        if let ifNoneMatch, ifNoneMatch.trimmingCharacters(in: .whitespacesAndNewlines) == etag {
            return .notModified(etag: etag)
        }

        let safeName = candidate.lastPathComponent
        let mimeType = Router.mimeType(for: candidate.pathExtension)

        // If-Range: if client provides a quoted ETag that doesn't match, serve full 200 OK instead of 206.
        let ifRangeClean = ifRange?.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "W/", with: "", options: .anchored)
        let shouldIgnoreRangeForIfRange = (ifRangeClean?.hasPrefix("\"") == true && ifRangeClean != etag)

        if let rangeHeader, !rangeHeader.isEmpty, !shouldIgnoreRangeForIfRange {
            guard let parsed = Self.parseByteRange(rangeHeader, fileSize: fileSize) else {
                return .invalidRange(fileSize: fileSize)
            }
            return .partial(
                url: candidate,
                safeName: safeName,
                mimeType: mimeType,
                fileSize: fileSize,
                start: parsed.start,
                end: parsed.end,
                etag: etag,
                disposition: disposition
            )
        }

        return .full(
            url: candidate,
            safeName: safeName,
            mimeType: mimeType,
            fileSize: fileSize,
            etag: etag,
            disposition: disposition
        )
    }

    public func buildBatchZip(filenames: [String], parentPath: String?) -> (zipURL: URL, zipName: String)? {
        guard let baseDir = resolveTargetDir(parentPath) else { return nil }
        let fm = FileManager.default
        var entries: [ZipArchiveWriter.Entry] = []
        var lastSafe = "files"

        for fn in filenames {
            let safe = Self.sanitizeFilename(fn)
            if safe.isEmpty { continue }
            lastSafe = safe
            let itemURL = baseDir.appendingPathComponent(safe)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: itemURL.path, isDirectory: &isDir) else { continue }
            if !isDir.boolValue {
                entries.append(.init(sourceURL: itemURL, archivePath: safe))
            } else {
                collectFolderEntries(folderURL: itemURL, prefix: safe, into: &entries)
            }
        }

        guard !entries.isEmpty else { return nil }
        let zipName = filenames.count > 1 ? "selected_files.zip" : "\(lastSafe).zip"
        let tempZip = storagePaths.tempChunksDir.appendingPathComponent("zip_\(UUID().uuidString).zip")
        try? storagePaths.ensureDirectoriesExist()
        do {
            try ZipArchiveWriter.writeArchive(entries: entries, to: tempZip)
            return (tempZip, zipName)
        } catch {
            try? fm.removeItem(at: tempZip)
            return nil
        }
    }

    public func buildFolderZip(folderPath: String) -> (zipURL: URL, zipName: String)? {
        let cleaned = Self.cleanParentPath(folderPath)
        guard cleaned != "__TRAVERSAL__", !cleaned.isEmpty, let folderURL = resolveTargetDir(cleaned) else {
            return nil
        }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folderURL.path, isDirectory: &isDir), isDir.boolValue else {
            return nil
        }
        var entries: [ZipArchiveWriter.Entry] = []
        let folderName = folderURL.lastPathComponent
        collectFolderEntries(folderURL: folderURL, prefix: folderName, into: &entries)
        guard !entries.isEmpty else { return nil }

        let tempZip = storagePaths.tempChunksDir.appendingPathComponent("zip_\(UUID().uuidString).zip")
        try? storagePaths.ensureDirectoriesExist()
        do {
            try ZipArchiveWriter.writeArchive(entries: entries, to: tempZip)
            return (tempZip, "\(folderName).zip")
        } catch {
            try? FileManager.default.removeItem(at: tempZip)
            return nil
        }
    }

    public func buildAllFilesZip() -> (zipURL: URL, zipName: String)? {
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(at: storagePaths.uploadsDir, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) else {
            return nil
        }
        let entries: [ZipArchiveWriter.Entry] = children.compactMap { url in
            let vals = try? url.resourceValues(forKeys: [.isRegularFileKey])
            guard vals?.isRegularFile == true, !url.lastPathComponent.hasSuffix(".tmp") else { return nil }
            return ZipArchiveWriter.Entry(sourceURL: url, archivePath: url.lastPathComponent)
        }
        guard !entries.isEmpty else { return nil }
        let tempZip = storagePaths.tempChunksDir.appendingPathComponent("zip_\(UUID().uuidString).zip")
        try? storagePaths.ensureDirectoriesExist()
        do {
            try ZipArchiveWriter.writeArchive(entries: entries, to: tempZip)
            return (tempZip, "all_files.zip")
        } catch {
            try? fm.removeItem(at: tempZip)
            return nil
        }
    }

    // MARK: - Helpers

    public static func parseByteRange(_ header: String, fileSize: Int64) -> (start: Int64, end: Int64)? {
        guard fileSize > 0 else { return nil }
        let parts = header.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "=", maxSplits: 1)
        guard parts.count == 2, parts[0].lowercased() == "bytes" else { return nil }

        let rangeSpec = String(parts[1]).split(separator: ",", maxSplits: 1).first.map(String.init) ?? ""
        let bounds = rangeSpec.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false).map {
            String($0).trimmingCharacters(in: .whitespaces)
        }
        guard bounds.count == 2 else { return nil }

        let startStr = bounds[0]
        let endStr = bounds[1]
        let start: Int64
        let end: Int64

        if !startStr.isEmpty && !endStr.isEmpty {
            guard let s = Int64(startStr), let e = Int64(endStr) else { return nil }
            start = s
            end = min(e, fileSize - 1)
        } else if !startStr.isEmpty {
            guard let s = Int64(startStr) else { return nil }
            start = s
            end = fileSize - 1
        } else if !endStr.isEmpty {
            guard let suffix = Int64(endStr), suffix > 0 else { return nil }
            start = max(0, fileSize - suffix)
            end = fileSize - 1
        } else {
            return nil
        }

        guard start >= 0, start < fileSize, end >= start, end < fileSize else { return nil }
        return (start, end)
    }

    private func collectFolderEntries(folderURL: URL, prefix: String, into entries: inout [ZipArchiveWriter.Entry]) {
        guard let enumerator = FileManager.default.enumerator(
            at: folderURL,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        let basePath = folderURL.standardizedFileURL.path
        for case let fileURL as URL in enumerator {
            let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey])
            guard vals?.isRegularFile == true, !fileURL.lastPathComponent.hasSuffix(".tmp") else { continue }
            let std = fileURL.standardizedFileURL.path
            guard std.hasPrefix(basePath) else { continue }
            let rel = String(std.dropFirst(basePath.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            entries.append(.init(sourceURL: fileURL, archivePath: "\(prefix)/\(rel)"))
        }
    }

    private func folderStats(_ folderURL: URL) -> (Int, Int64) {
        guard let enumerator = FileManager.default.enumerator(
            at: folderURL,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return (0, 0) }
        var count = 0
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            let vals = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            if vals?.isRegularFile == true {
                count += 1
                total += Int64(vals?.fileSize ?? 0)
            }
        }
        return (count, total)
    }

    public static func formatSize(_ sizeBytes: Int64) -> String {
        if sizeBytes == 0 { return "0 B" }
        let units = ["B", "KB", "MB", "GB", "TB"]
        var value = Double(sizeBytes)
        var idx = 0
        while value >= 1024.0 && idx < units.count - 1 {
            value /= 1024.0
            idx += 1
        }
        if idx == 0 {
            return "\(sizeBytes) B"
        }
        return String(format: "%.1f %@", value, units[idx])
    }
}
