import Foundation
import CryptoKit

public struct LogicalFileRecord: Codable, Sendable {
    public var id: String
    public var folder: String
    public var displayName: String
    public var latestVersionId: String
    public var versionCount: Int
    public var createdAt: String
    public var updatedAt: String
}

public struct FileVersionRecord: Codable, Sendable {
    public var id: String
    public var logicalFileId: String
    public var versionNumber: Int
    public var storagePath: String
    public var size: Int64
    public var hash: String
    public var mimeType: String
    public var uploadedAt: String
    public var uploadedBy: String
    public var changeType: String
    public var restoredFromVersion: Int?
    public var comment: String?
    public var pinned: Bool
    public var labels: [String]
}

public struct VersionMetadataFile: Codable, Sendable {
    public var logicalFiles: [String: LogicalFileRecord]
    public var versions: [String: FileVersionRecord]

    public init(logicalFiles: [String: LogicalFileRecord] = [:], versions: [String: FileVersionRecord] = [:]) {
        self.logicalFiles = logicalFiles
        self.versions = versions
    }
}

/// Thread-safe Swift implementation of Lanvan's `VersionManager` using `data/version_metadata.json`.
public final class VersionStore: @unchecked Sendable {
    public let storagePaths: StoragePaths
    private let metadataURL: URL
    private let lock = NSRecursiveLock()
    private var cachedMeta: VersionMetadataFile?
    private var cachedMtime: Date?

    public init(storagePaths: StoragePaths) {
        self.storagePaths = storagePaths
        self.metadataURL = storagePaths.dataRoot.appendingPathComponent("version_metadata.json")
    }

    // MARK: - Metadata I/O

    public func loadMetadata() -> VersionMetadataFile {
        lock.lock()
        defer { lock.unlock() }

        try? storagePaths.ensureDirectoriesExist()
        let fm = FileManager.default
        if !fm.fileExists(atPath: metadataURL.path) {
            let empty = VersionMetadataFile()
            saveMetadata(empty)
            return empty
        }

        let attrs = try? fm.attributesOfItem(atPath: metadataURL.path)
        let mtime = attrs?[.modificationDate] as? Date
        if let cached = cachedMeta, let mtime, mtime == cachedMtime {
            return cached
        }

        do {
            let data = try Data(contentsOf: metadataURL)
            let decoded = try JSONDecoder().decode(VersionMetadataFile.self, from: data)
            cachedMeta = decoded
            cachedMtime = mtime
            return decoded
        } catch {
            return cachedMeta ?? VersionMetadataFile()
        }
    }

    @discardableResult
    public func saveMetadata(_ meta: VersionMetadataFile) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        do {
            try storagePaths.ensureDirectoriesExist()
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(meta)
            let tmpURL = metadataURL.appendingPathExtension("tmp")
            try data.write(to: tmpURL, options: .atomic)
            if FileManager.default.fileExists(atPath: metadataURL.path) {
                _ = try FileManager.default.replaceItemAt(metadataURL, withItemAt: tmpURL)
            } else {
                try FileManager.default.moveItem(at: tmpURL, to: metadataURL)
            }
            cachedMeta = meta
            cachedMtime = (try? FileManager.default.attributesOfItem(atPath: metadataURL.path)[.modificationDate]) as? Date
            return true
        } catch {
            return false
        }
    }

    // MARK: - Queries

    public func getLogicalFileById(_ id: String) -> LogicalFileRecord? {
        loadMetadata().logicalFiles[id]
    }

    public func getLogicalFileByPath(targetDir: String?, filename: String) -> LogicalFileRecord? {
        let cleanDir = Self.cleanDir(targetDir)
        let meta = loadMetadata()
        return meta.logicalFiles.values.first { $0.folder == cleanDir && $0.displayName == filename }
    }

    public func getVersionHistory(_ logicalFileId: String) -> [[String: Any]] {
        let meta = loadMetadata()
        guard let lf = meta.logicalFiles[logicalFileId] else { return [] }
        let latestId = lf.latestVersionId

        let matching = meta.versions.values
            .filter { $0.logicalFileId == logicalFileId }
            .sorted { $0.versionNumber > $1.versionNumber }

        return matching.map { v in
            var dict: [String: Any] = [
                "id": v.id,
                "logicalFileId": v.logicalFileId,
                "versionNumber": v.versionNumber,
                "storagePath": v.storagePath,
                "size": v.size,
                "hash": v.hash,
                "mimeType": v.mimeType,
                "uploadedAt": v.uploadedAt,
                "uploadedBy": v.uploadedBy,
                "changeType": v.changeType,
                "pinned": v.pinned,
                "labels": v.labels,
                "isLatest": (v.id == latestId)
            ]
            dict["restoredFromVersion"] = v.restoredFromVersion as Any
            dict["comment"] = v.comment as Any
            return dict
        }
    }

    public func resolveVersionFileURL(logicalFileId: String, versionId: String?) -> (url: URL, displayName: String, mimeType: String)? {
        let meta = loadMetadata()
        guard let lf = meta.logicalFiles[logicalFileId] else { return nil }
        let targetVId = versionId ?? lf.latestVersionId
        guard let v = meta.versions[targetVId], v.logicalFileId == logicalFileId else { return nil }
        let fileURL = storagePaths.dataRoot.appendingPathComponent(v.storagePath)
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
        return (fileURL, lf.displayName, v.mimeType)
    }

    // MARK: - Transactions

    @discardableResult
    public func createVersionTransaction(
        targetDir: String?,
        filename: String,
        incomingFileURL: URL,
        uploadedBy: String = "local",
        changeType: String = "uploaded",
        restoredFrom: Int? = nil,
        mimeType: String? = nil,
        precomputedHash: String? = nil
    ) -> (Bool, LogicalFileRecord?) {
        lock.lock()
        defer { lock.unlock() }

        let fm = FileManager.default
        var meta = loadMetadata()
        let cleanDir = Self.cleanDir(targetDir)

        let activeDir = cleanDir.isEmpty
            ? storagePaths.uploadsDir
            : storagePaths.uploadsDir.appendingPathComponent(cleanDir, isDirectory: true)
        try? fm.createDirectory(at: activeDir, withIntermediateDirectories: true)
        let activeFileURL = activeDir.appendingPathComponent(filename)

        let timestampISO = Self.isoTimestamp(Date())
        let incomingSize = Self.fileSize(incomingFileURL)
        let incomingHash = (precomputedHash?.isEmpty == false) ? precomputedHash! : Self.computeSHA256(fileURL: incomingFileURL)

        if var existingLF = meta.logicalFiles.values.first(where: { $0.folder == cleanDir && $0.displayName == filename }) {
            let lfId = existingLF.id
            let versionStoreDir = storagePaths.versionsDir.appendingPathComponent(lfId, isDirectory: true)
            try? fm.createDirectory(at: versionStoreDir, withIntermediateDirectories: true)

            let currentVCount = existingLF.versionCount
            let newVNumber = currentVCount + 1
            let archivedURL = versionStoreDir.appendingPathComponent("v\(currentVCount).bin")

            do {
                if fm.fileExists(atPath: activeFileURL.path) {
                    if fm.fileExists(atPath: archivedURL.path) {
                        try? fm.removeItem(at: archivedURL)
                    }
                    try fm.copyItem(at: activeFileURL, to: archivedURL)
                    if incomingFileURL.standardizedFileURL != activeFileURL.standardizedFileURL {
                        try fm.removeItem(at: activeFileURL)
                        try fm.moveItem(at: incomingFileURL, to: activeFileURL)
                    }
                    if var latestV = meta.versions[existingLF.latestVersionId] {
                        latestV.storagePath = "versions/\(lfId)/v\(currentVCount).bin"
                        meta.versions[existingLF.latestVersionId] = latestV
                    }
                } else if fm.fileExists(atPath: incomingFileURL.path),
                          incomingFileURL.standardizedFileURL != activeFileURL.standardizedFileURL {
                    try fm.moveItem(at: incomingFileURL, to: activeFileURL)
                }
            } catch {
                return (false, nil)
            }

            let newVId = "ver_\(Self.shortUUID())"
            let storageRel = cleanDir.isEmpty ? "uploads/\(filename)" : "uploads/\(cleanDir)/\(filename)"
            let vRecord = FileVersionRecord(
                id: newVId,
                logicalFileId: lfId,
                versionNumber: newVNumber,
                storagePath: storageRel,
                size: incomingSize,
                hash: incomingHash,
                mimeType: mimeType ?? "application/octet-stream",
                uploadedAt: timestampISO,
                uploadedBy: uploadedBy,
                changeType: changeType,
                restoredFromVersion: restoredFrom,
                comment: nil,
                pinned: false,
                labels: []
            )

            existingLF.latestVersionId = newVId
            existingLF.versionCount = newVNumber
            existingLF.updatedAt = timestampISO
            meta.logicalFiles[lfId] = existingLF
            meta.versions[newVId] = vRecord
            saveMetadata(meta)
            return (true, existingLF)
        } else {
            let lfId = "lf_\(Self.shortUUID())"
            let vId = "ver_\(Self.shortUUID())"

            if incomingFileURL.standardizedFileURL != activeFileURL.standardizedFileURL {
                do {
                    if fm.fileExists(atPath: activeFileURL.path) {
                        try fm.removeItem(at: activeFileURL)
                    }
                    try fm.moveItem(at: incomingFileURL, to: activeFileURL)
                } catch {
                    return (false, nil)
                }
            }

            let storageRel = cleanDir.isEmpty ? "uploads/\(filename)" : "uploads/\(cleanDir)/\(filename)"
            let lfRecord = LogicalFileRecord(
                id: lfId,
                folder: cleanDir,
                displayName: filename,
                latestVersionId: vId,
                versionCount: 1,
                createdAt: timestampISO,
                updatedAt: timestampISO
            )
            let vRecord = FileVersionRecord(
                id: vId,
                logicalFileId: lfId,
                versionNumber: 1,
                storagePath: storageRel,
                size: incomingSize,
                hash: incomingHash,
                mimeType: mimeType ?? "application/octet-stream",
                uploadedAt: timestampISO,
                uploadedBy: uploadedBy,
                changeType: changeType,
                restoredFromVersion: restoredFrom,
                comment: nil,
                pinned: false,
                labels: []
            )

            meta.logicalFiles[lfId] = lfRecord
            meta.versions[vId] = vRecord
            saveMetadata(meta)
            return (true, lfRecord)
        }
    }

    public func restoreVersion(logicalFileId: String, versionId: String) -> (Bool, String) {
        lock.lock()
        defer { lock.unlock() }

        let meta = loadMetadata()
        guard let lf = meta.logicalFiles[logicalFileId] else {
            return (false, "Logical file not found")
        }
        guard let targetV = meta.versions[versionId], targetV.logicalFileId == logicalFileId else {
            return (false, "Target version not found")
        }

        let vFileURL = storagePaths.dataRoot.appendingPathComponent(targetV.storagePath)
        let fm = FileManager.default
        guard fm.fileExists(atPath: vFileURL.path) else {
            return (false, "Version binary file missing: \(targetV.storagePath)")
        }

        let tempCopy = storagePaths.dataRoot.appendingPathComponent("temp_restore_\(UUID().uuidString).tmp")
        defer { try? fm.removeItem(at: tempCopy) }

        do {
            try fm.copyItem(at: vFileURL, to: tempCopy)
        } catch {
            return (false, "Failed to stage version copy: \(error.localizedDescription)")
        }

        let (ok, updated) = createVersionTransaction(
            targetDir: lf.folder,
            filename: lf.displayName,
            incomingFileURL: tempCopy,
            uploadedBy: "restore",
            changeType: "restored",
            restoredFrom: targetV.versionNumber,
            mimeType: targetV.mimeType
        )
        if ok, let updated {
            return (true, "Successfully restored Version \(targetV.versionNumber) as Version \(updated.versionCount)")
        }
        return (false, "Failed to create restored version transaction")
    }

    @discardableResult
    public func renameLogicalFile(targetDir: String?, oldName: String, newName: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        let cleanDir = Self.cleanDir(targetDir)
        var meta = loadMetadata()
        guard var lf = meta.logicalFiles.values.first(where: { $0.folder == cleanDir && $0.displayName == oldName }) else {
            return false
        }
        lf.displayName = newName
        lf.updatedAt = Self.isoTimestamp(Date())
        meta.logicalFiles[lf.id] = lf
        return saveMetadata(meta)
    }

    @discardableResult
    public func moveLogicalFile(oldDir: String?, newDir: String?, filename: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        let cleanOld = Self.cleanDir(oldDir)
        let cleanNew = Self.cleanDir(newDir)
        var meta = loadMetadata()
        guard var lf = meta.logicalFiles.values.first(where: { $0.folder == cleanOld && $0.displayName == filename }) else {
            return false
        }
        lf.folder = cleanNew
        lf.updatedAt = Self.isoTimestamp(Date())
        meta.logicalFiles[lf.id] = lf
        return saveMetadata(meta)
    }

    @discardableResult
    public func renameFolderPrefix(oldPrefix: String?, newPrefix: String?) -> Int {
        lock.lock()
        defer { lock.unlock() }

        let cleanOld = Self.cleanDir(oldPrefix)
        let cleanNew = Self.cleanDir(newPrefix)
        guard !cleanOld.isEmpty else { return 0 }

        var meta = loadMetadata()
        var updatedCount = 0
        let nowISO = Self.isoTimestamp(Date())

        for (id, var lf) in meta.logicalFiles {
            if lf.folder == cleanOld {
                lf.folder = cleanNew
                lf.updatedAt = nowISO
                meta.logicalFiles[id] = lf
                updatedCount += 1
            } else if lf.folder.hasPrefix(cleanOld + "/") {
                let suffix = String(lf.folder.dropFirst(cleanOld.count))
                lf.folder = cleanNew.isEmpty ? String(suffix.dropFirst()) : (cleanNew + suffix)
                lf.updatedAt = nowISO
                meta.logicalFiles[id] = lf
                updatedCount += 1
            }
        }
        if updatedCount > 0 {
            saveMetadata(meta)
        }
        return updatedCount
    }

    @discardableResult
    public func deleteFolderPrefix(folderPrefix: String?) -> Int {
        lock.lock()
        defer { lock.unlock() }

        let cleanPrefix = Self.cleanDir(folderPrefix)
        guard !cleanPrefix.isEmpty else { return 0 }

        var meta = loadMetadata()
        let matchingIds = meta.logicalFiles.values
            .filter { $0.folder == cleanPrefix || $0.folder.hasPrefix(cleanPrefix + "/") }
            .map { $0.id }

        guard !matchingIds.isEmpty else { return 0 }
        let fm = FileManager.default
        for lfId in matchingIds {
            let versionDir = storagePaths.versionsDir.appendingPathComponent(lfId, isDirectory: true)
            try? fm.removeItem(at: versionDir)
            for (vid, v) in meta.versions where v.logicalFileId == lfId {
                meta.versions.removeValue(forKey: vid)
            }
            meta.logicalFiles.removeValue(forKey: lfId)
        }
        saveMetadata(meta)
        return matchingIds.count
    }

    @discardableResult
    public func deleteLogicalFile(logicalFileId: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }

        let fm = FileManager.default
        var meta = loadMetadata()
        guard let lf = meta.logicalFiles[logicalFileId] else { return false }

        let activeDir = lf.folder.isEmpty
            ? storagePaths.uploadsDir
            : storagePaths.uploadsDir.appendingPathComponent(lf.folder, isDirectory: true)
        let activeURL = activeDir.appendingPathComponent(lf.displayName)
        try? fm.removeItem(at: activeURL)

        let versionDir = storagePaths.versionsDir.appendingPathComponent(logicalFileId, isDirectory: true)
        try? fm.removeItem(at: versionDir)

        for (vid, v) in meta.versions where v.logicalFileId == logicalFileId {
            meta.versions.removeValue(forKey: vid)
        }
        meta.logicalFiles.removeValue(forKey: logicalFileId)
        return saveMetadata(meta)
    }

    @discardableResult
    public func resetAllMetadata() -> Bool {
        lock.lock()
        defer { lock.unlock() }

        let fm = FileManager.default
        if let children = try? fm.contentsOfDirectory(at: storagePaths.versionsDir, includingPropertiesForKeys: nil) {
            for child in children {
                try? fm.removeItem(at: child)
            }
        }
        return saveMetadata(VersionMetadataFile())
    }

    @discardableResult
    public func autoMigrateExistingFiles() -> Int {
        lock.lock()
        defer { lock.unlock() }

        let fm = FileManager.default
        var meta = loadMetadata()
        guard fm.fileExists(atPath: storagePaths.uploadsDir.path),
              let enumerator = fm.enumerator(
                at: storagePaths.uploadsDir,
                includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
              ) else {
            return 0
        }

        let basePath = storagePaths.uploadsDir.standardizedFileURL.path
        var migrated = 0

        for case let fileURL as URL in enumerator {
            let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey])
            guard values?.isRegularFile == true else { continue }
            let name = fileURL.lastPathComponent
            if name.hasPrefix(".") || name.hasSuffix(".tmp") || name.hasSuffix(".chunk") {
                continue
            }

            let stdParent = fileURL.deletingLastPathComponent().standardizedFileURL.path
            var parentDir = ""
            if stdParent.count > basePath.count, stdParent.hasPrefix(basePath) {
                parentDir = String(stdParent.dropFirst(basePath.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            }

            if meta.logicalFiles.values.contains(where: { $0.folder == parentDir && $0.displayName == name }) {
                continue
            }

            let lfId = "lf_\(Self.shortUUID())"
            let vId = "ver_\(Self.shortUUID())"
            let ts = Self.isoTimestamp(values?.contentModificationDate ?? Date())
            let size = Int64(values?.fileSize ?? 0)
            let storageRel = parentDir.isEmpty ? "uploads/\(name)" : "uploads/\(parentDir)/\(name)"

            meta.logicalFiles[lfId] = LogicalFileRecord(
                id: lfId,
                folder: parentDir,
                displayName: name,
                latestVersionId: vId,
                versionCount: 1,
                createdAt: ts,
                updatedAt: ts
            )
            meta.versions[vId] = FileVersionRecord(
                id: vId,
                logicalFileId: lfId,
                versionNumber: 1,
                storagePath: storageRel,
                size: size,
                hash: "",
                mimeType: Router.mimeType(for: fileURL.pathExtension),
                uploadedAt: ts,
                uploadedBy: "migration",
                changeType: "migrated",
                restoredFromVersion: nil,
                comment: nil,
                pinned: false,
                labels: []
            )
            migrated += 1
        }

        if migrated > 0 {
            saveMetadata(meta)
        }
        return migrated
    }

    // MARK: - Helpers

    public static func cleanDir(_ dir: String?) -> String {
        let cleaned = (dir ?? "")
            .replacingOccurrences(of: "\\", with: "/")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return cleaned == "Home" ? "" : cleaned
    }

    public static func computeSHA256(fileURL: URL) -> String {
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else { return "" }
        defer { try? handle.close() }
        var hasher = SHA256()
        var keepReading = true
        while keepReading {
            autoreleasepool {
                if let chunk = try? handle.read(upToCount: 256 * 1024), !chunk.isEmpty {
                    hasher.update(data: chunk)
                } else {
                    keepReading = false
                }
            }
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    public static func fileSize(_ url: URL) -> Int64 {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attrs?[.size] as? NSNumber)?.int64Value ?? 0
    }

    private static func shortUUID() -> String {
        UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(12).description
    }

    private static func isoTimestamp(_ date: Date) -> String {
        let fmt = ISO8601DateFormatter()
        fmt.formatOptions = [.withInternetDateTime]
        return fmt.string(from: date)
    }
}
