import Foundation

/// Pure-Swift buffered ZIP archive builder (Store method) writing directly to disk in 512 KB chunks
/// so multi-file/folder downloads never load files into RAM.
public enum ZipArchiveWriter {
    public struct Entry: Sendable {
        public let sourceURL: URL
        public let archivePath: String

        public init(sourceURL: URL, archivePath: String) {
            self.sourceURL = sourceURL
            self.archivePath = archivePath
        }
    }

    private struct CentralRecord {
        let nameData: Data
        let crc32: UInt32
        let size: UInt32
        let localHeaderOffset: UInt32
    }

    public static func writeArchive(entries: [Entry], to destinationURL: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: destinationURL.path) {
            try fm.removeItem(at: destinationURL)
        }
        fm.createFile(atPath: destinationURL.path, contents: nil)
        let outHandle = try FileHandle(forWritingTo: destinationURL)
        defer { try? outHandle.close() }

        var centralRecords: [CentralRecord] = []
        var currentOffset: UInt64 = 0

        for entry in entries {
            let safeParts = entry.archivePath
                .replacingOccurrences(of: "\\", with: "/")
                .split(separator: "/")
                .map(String.init)
                .filter { !$0.isEmpty && $0 != "." && $0 != ".." }
            let cleanName = safeParts.joined(separator: "/")
            guard !cleanName.isEmpty, let nameData = cleanName.data(using: .utf8) else { continue }

            let attrs = try fm.attributesOfItem(atPath: entry.sourceURL.path)
            let fileSize64 = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
            guard fileSize64 <= UInt64(UInt32.max), currentOffset <= UInt64(UInt32.max) else {
                throw ZipError.fileTooLargeForStandardZip(cleanName)
            }
            let fileSize = UInt32(fileSize64)
            let crc = try computeCRC32(fileURL: entry.sourceURL)

            let localOffset = UInt32(currentOffset)
            var localHeader = Data()
            localHeader.appendLittleEndian(UInt32(0x04034B50)) // Local file header signature
            localHeader.appendLittleEndian(UInt16(20))         // Version needed
            localHeader.appendLittleEndian(UInt16(0x0800))     // UTF-8 flag
            localHeader.appendLittleEndian(UInt16(0))          // Compression: Store (0)
            localHeader.appendLittleEndian(UInt16(0))          // Mod time
            localHeader.appendLittleEndian(UInt16(0x5421))     // Mod date
            localHeader.appendLittleEndian(crc)
            localHeader.appendLittleEndian(fileSize)
            localHeader.appendLittleEndian(fileSize)
            localHeader.appendLittleEndian(UInt16(nameData.count))
            localHeader.appendLittleEndian(UInt16(0))          // Extra len
            localHeader.append(nameData)

            try outHandle.write(contentsOf: localHeader)
            currentOffset += UInt64(localHeader.count)

            let inHandle = try FileHandle(forReadingFrom: entry.sourceURL)
            defer { try? inHandle.close() }
            var keepReading = true
            while keepReading {
                try autoreleasepool {
                    if let chunk = try inHandle.read(upToCount: 512 * 1024), !chunk.isEmpty {
                        try outHandle.write(contentsOf: chunk)
                        currentOffset += UInt64(chunk.count)
                    } else {
                        keepReading = false
                    }
                }
            }

            centralRecords.append(CentralRecord(nameData: nameData, crc32: crc, size: fileSize, localHeaderOffset: localOffset))
        }

        guard currentOffset <= UInt64(UInt32.max) else {
            throw ZipError.fileTooLargeForStandardZip("Combined archive")
        }
        let centralDirOffset = UInt32(currentOffset)
        var centralDirSize: UInt32 = 0

        for rec in centralRecords {
            var cd = Data()
            cd.appendLittleEndian(UInt32(0x02014B50)) // Central directory signature
            cd.appendLittleEndian(UInt16(20))         // Version made by
            cd.appendLittleEndian(UInt16(20))         // Version needed
            cd.appendLittleEndian(UInt16(0x0800))     // UTF-8 flag
            cd.appendLittleEndian(UInt16(0))          // Store
            cd.appendLittleEndian(UInt16(0))          // Mod time
            cd.appendLittleEndian(UInt16(0x5421))     // Mod date
            cd.appendLittleEndian(rec.crc32)
            cd.appendLittleEndian(rec.size)
            cd.appendLittleEndian(rec.size)
            cd.appendLittleEndian(UInt16(rec.nameData.count))
            cd.appendLittleEndian(UInt16(0))          // Extra len
            cd.appendLittleEndian(UInt16(0))          // Comment len
            cd.appendLittleEndian(UInt16(0))          // Disk number
            cd.appendLittleEndian(UInt16(0))          // Internal attrs
            cd.appendLittleEndian(UInt32(0))          // External attrs
            cd.appendLittleEndian(rec.localHeaderOffset)
            cd.append(rec.nameData)

            try outHandle.write(contentsOf: cd)
            centralDirSize += UInt32(cd.count)
        }

        var eocd = Data()
        eocd.appendLittleEndian(UInt32(0x06054B50)) // End of central directory signature
        eocd.appendLittleEndian(UInt16(0))
        eocd.appendLittleEndian(UInt16(0))
        eocd.appendLittleEndian(UInt16(centralRecords.count))
        eocd.appendLittleEndian(UInt16(centralRecords.count))
        eocd.appendLittleEndian(centralDirSize)
        eocd.appendLittleEndian(centralDirOffset)
        eocd.appendLittleEndian(UInt16(0))
        try outHandle.write(contentsOf: eocd)
    }

    private static let crcTable: [UInt32] = {
        (0..<256).map { i -> UInt32 in
            var c = UInt32(i)
            for _ in 0..<8 {
                c = (c & 1) != 0 ? (0xEDB88320 ^ (c >> 1)) : (c >> 1)
            }
            return c
        }
    }()

    private static func computeCRC32(fileURL: URL) throws -> UInt32 {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var crc: UInt32 = 0xFFFFFFFF
        var keepReading = true
        while keepReading {
            autoreleasepool {
                if let chunk = try? handle.read(upToCount: 512 * 1024), !chunk.isEmpty {
                    for byte in chunk {
                        let idx = Int((crc ^ UInt32(byte)) & 0xFF)
                        crc = crcTable[idx] ^ (crc >> 8)
                    }
                } else {
                    keepReading = false
                }
            }
        }
        return crc ^ 0xFFFFFFFF
    }

    public enum ZipError: Error, LocalizedError {
        case fileTooLargeForStandardZip(String)

        public var errorDescription: String? {
            switch self {
            case .fileTooLargeForStandardZip(let name):
                return "File '\(name)' exceeds 4GB standard ZIP limit."
            }
        }
    }
}

private extension Data {
    mutating func appendLittleEndian<T: FixedWidthInteger>(_ value: T) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }
}
