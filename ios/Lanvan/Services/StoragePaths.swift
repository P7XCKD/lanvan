import Foundation

/// Resolves and initializes Lanvan's sandboxed data directories and bundled frontend asset roots.
public struct StoragePaths: Sendable {
    public let dataRoot: URL
    public let uploadsDir: URL
    public let tempChunksDir: URL
    public let versionsDir: URL
    public let clipboardDir: URL
    public let staticDir: URL?
    public let templatesDir: URL?

    public init(
        dataRoot: URL? = nil,
        staticDir: URL? = nil,
        templatesDir: URL? = nil
    ) {
        let baseDocuments = dataRoot ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first!
        let resolvedDataRoot = dataRoot ?? baseDocuments.appendingPathComponent("data", isDirectory: true)

        self.dataRoot = resolvedDataRoot
        self.uploadsDir = resolvedDataRoot.appendingPathComponent("uploads", isDirectory: true)
        self.tempChunksDir = resolvedDataRoot.appendingPathComponent("temp_chunks", isDirectory: true)
        self.versionsDir = resolvedDataRoot.appendingPathComponent("versions", isDirectory: true)
        self.clipboardDir = resolvedDataRoot.appendingPathComponent("clipboard", isDirectory: true)

        self.staticDir = staticDir ?? Self.discoverBundledDirectory(named: "static")
        self.templatesDir = templatesDir ?? Self.discoverBundledDirectory(named: "templates")
    }

    public func ensureDirectoriesExist() throws {
        let fm = FileManager.default
        for dir in [dataRoot, uploadsDir, tempChunksDir, versionsDir, clipboardDir] {
            if !fm.fileExists(atPath: dir.path) {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            }
        }
    }

    /// Calculates total bytes currently used in uploads, versions, and clipboard directories.
    public func totalStorageBytes() -> Int64 {
        return directoryBytes(uploadsDir) + directoryBytes(versionsDir) + directoryBytes(clipboardDir)
    }

    public func directoryBytes(_ dir: URL) -> Int64 {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: dir,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }

        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            if values?.isRegularFile == true {
                total += Int64(values?.fileSize ?? 0)
            }
        }
        return total
    }

    public func freeDiskSpaceBytes() -> Int64? {
        let values = try? dataRoot.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey])
        if let important = values?.volumeAvailableCapacityForImportantUsage, important > 0 {
            return important
        }
        if let basic = values?.volumeAvailableCapacity {
            return Int64(basic)
        }
        return nil
    }

    public func clearAllData() throws {
        let fm = FileManager.default
        for dir in [uploadsDir, tempChunksDir, versionsDir, clipboardDir] {
            if fm.fileExists(atPath: dir.path) {
                try fm.removeItem(at: dir)
            }
        }
        try ensureDirectoriesExist()
    }

    private static func discoverBundledDirectory(named folderName: String) -> URL? {
        if let resourceURL = Bundle.main.resourceURL {
            let direct = resourceURL.appendingPathComponent(folderName, isDirectory: true)
            if FileManager.default.fileExists(atPath: direct.path) {
                return direct
            }
            let nested = resourceURL.appendingPathComponent("app/\(folderName)", isDirectory: true)
            if FileManager.default.fileExists(atPath: nested.path) {
                return nested
            }
        }
        return nil
    }
}
