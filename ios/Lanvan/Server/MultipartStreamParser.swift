import Foundation

/// Incremental, bounded-memory `multipart/form-data` parser.
/// Streams file parts directly to temporary files on disk without buffering entire uploads in RAM,
/// and handles boundaries split across arbitrary TCP packet boundaries.
public final class MultipartStreamParser {
    public struct UploadedPart: Sendable {
        public let fieldName: String
        public let filename: String
        public let tempURL: URL
        public let byteCount: Int64
    }

    public struct ParseResult: Sendable {
        public let fields: [String: String]
        public let files: [UploadedPart]
    }

    public enum ParserError: Error, LocalizedError {
        case invalidBoundary
        case malformedHeaders
        case incompleteStream
        case fieldTooLarge(String)
        case ioFailure(String)
        case cancelled

        public var errorDescription: String? {
            switch self {
            case .invalidBoundary: return "Missing or invalid multipart boundary"
            case .malformedHeaders: return "Malformed multipart part headers"
            case .incompleteStream: return "Incomplete multipart upload stream"
            case .fieldTooLarge(let name): return "Multipart form field '\(name)' exceeds size limit"
            case .ioFailure(let msg): return "Multipart disk write error: \(msg)"
            case .cancelled: return "Multipart upload cancelled"
            }
        }
    }

    private enum State {
        case preamble
        case partHeaders
        case partBody
        case finished
    }

    private let tempDir: URL
    private let boundaryBytes: Data       // "--<boundary>"
    private let delimiterBytes: Data      // "\r\n--<boundary>"
    private let maxFieldBytes = 64 * 1024

    private var state: State = .preamble
    private var buffer = Data()

    private var currentFieldName: String = ""
    private var currentFilename: String?
    private var currentFieldData = Data()
    private var currentFileHandle: FileHandle?
    private var currentFileURL: URL?
    private var currentFileBytes: Int64 = 0

    private var fields: [String: String] = [:]
    private var files: [UploadedPart] = []
    private let stateLock = NSLock()
    private var isCancelled = false
    private var ownershipTransferred = false

    public init(boundary: String, tempDir: URL) throws {
        let trimmed = boundary.trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
        guard !trimmed.isEmpty else { throw ParserError.invalidBoundary }
        self.tempDir = tempDir
        self.boundaryBytes = Data("--\(trimmed)".utf8)
        self.delimiterBytes = Data("\r\n--\(trimmed)".utf8)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    public func cancel() {
        stateLock.lock()
        isCancelled = true
        stateLock.unlock()
    }

    public func markOwnershipTransferred() {
        stateLock.lock()
        ownershipTransferred = true
        stateLock.unlock()
    }

    public func feed(_ chunk: Data) throws {
        stateLock.lock()
        let cancelled = isCancelled
        stateLock.unlock()
        if cancelled {
            cleanupTempFiles()
            throw ParserError.cancelled
        }
        guard state != .finished else { return }
        buffer.append(chunk)

        var keepProcessing = true
        while keepProcessing && state != .finished {
            switch state {
            case .preamble:
                keepProcessing = try processPreamble()
            case .partHeaders:
                keepProcessing = try processPartHeaders()
            case .partBody:
                keepProcessing = try processPartBody()
            case .finished:
                keepProcessing = false
            }
        }
    }

    public func finish() throws -> ParseResult {
        stateLock.lock()
        let cancelled = isCancelled
        stateLock.unlock()
        if cancelled {
            cleanupTempFiles()
            throw ParserError.cancelled
        }
        if state != .finished {
            cleanupTempFiles()
            throw ParserError.incompleteStream
        }
        return ParseResult(fields: fields, files: files)
    }

    /// Closes any open file handle and deletes all temporary files created during this parse,
    /// unless file ownership has already been transferred to the router/assembler.
    public func cleanupTempFiles(force: Bool = false) {
        stateLock.lock()
        let transferred = ownershipTransferred
        stateLock.unlock()
        if transferred && !force {
            return
        }
        if let handle = currentFileHandle {
            try? handle.close()
            currentFileHandle = nil
        }
        if let url = currentFileURL {
            try? FileManager.default.removeItem(at: url)
            currentFileURL = nil
        }
        for file in files {
            try? FileManager.default.removeItem(at: file.tempURL)
        }
        files.removeAll()
    }

    // MARK: - State Machine

    private func processPreamble() throws -> Bool {
        guard let range = buffer.range(of: boundaryBytes) else {
            // Keep at most boundaryBytes.count bytes in case boundary spans chunks
            if buffer.count > boundaryBytes.count {
                buffer.removeFirst(buffer.count - boundaryBytes.count)
            }
            return false
        }

        let lowerOffset = buffer.distance(from: buffer.startIndex, to: range.lowerBound)
        let upperOffset = buffer.distance(from: buffer.startIndex, to: range.upperBound)
        // Need 2 more bytes to check "--" (empty) or "\r\n"
        guard buffer.count >= upperOffset + 2 else { return false }

        let markerEnd = buffer.index(range.upperBound, offsetBy: 2)
        let suffix = Data(buffer[range.upperBound..<markerEnd])
        if suffix == Data("--".utf8) {
            state = .finished
            buffer.removeAll(keepingCapacity: false)
            return false
        }
        if suffix == Data("\r\n".utf8) {
            buffer.removeFirst(upperOffset + 2)
            state = .partHeaders
            return true
        }
        // False boundary match inside preamble: advance past initial '-' and keep scanning
        buffer.removeFirst(lowerOffset + 1)
        return true
    }

    private func processPartHeaders() throws -> Bool {
        let headerSep = Data("\r\n\r\n".utf8)
        guard let sepRange = buffer.range(of: headerSep) else {
            if buffer.count > 16 * 1024 {
                throw ParserError.malformedHeaders
            }
            return false
        }

        let headerData = Data(buffer[buffer.startIndex..<sepRange.lowerBound])
        guard let headerStr = String(data: headerData, encoding: .utf8) else {
            throw ParserError.malformedHeaders
        }
        let upperOffset = buffer.distance(from: buffer.startIndex, to: sepRange.upperBound)
        buffer.removeFirst(upperOffset)

        let (fieldName, filename) = Self.parseContentDisposition(headerStr)
        guard let fieldName, !fieldName.isEmpty else {
            throw ParserError.malformedHeaders
        }

        currentFieldName = fieldName
        currentFilename = filename
        currentFieldData.removeAll(keepingCapacity: true)
        currentFileBytes = 0

        if filename != nil {
            let tempURL = tempDir.appendingPathComponent("mp_\(UUID().uuidString).parttmp")
            FileManager.default.createFile(atPath: tempURL.path, contents: nil)
            do {
                currentFileHandle = try FileHandle(forWritingTo: tempURL)
                currentFileURL = tempURL
            } catch {
                throw ParserError.ioFailure(error.localizedDescription)
            }
        }

        state = .partBody
        return true
    }

    private func processPartBody() throws -> Bool {
        if let delimRange = buffer.range(of: delimiterBytes) {
            let lowerOffset = buffer.distance(from: buffer.startIndex, to: delimRange.lowerBound)
            let upperOffset = buffer.distance(from: buffer.startIndex, to: delimRange.upperBound)
            // Need 2 bytes after delimiter to distinguish "\r\n" (next part) vs "--" (final boundary)
            guard buffer.count >= upperOffset + 2 else {
                // Flush everything safely before delimRange
                if lowerOffset > 0 {
                    let safeChunk = Data(buffer.prefix(lowerOffset))
                    try appendToCurrentPart(safeChunk)
                    buffer.removeFirst(lowerOffset)
                }
                return false
            }

            let markerEnd = buffer.index(delimRange.upperBound, offsetBy: 2)
            let marker = Data(buffer[delimRange.upperBound..<markerEnd])
            if marker == Data("--".utf8) {
                let partTail = Data(buffer.prefix(lowerOffset))
                try appendToCurrentPart(partTail)
                try finalizeCurrentPart()
                buffer.removeAll(keepingCapacity: false)
                state = .finished
                return false
            } else if marker == Data("\r\n".utf8) {
                let partTail = Data(buffer.prefix(lowerOffset))
                try appendToCurrentPart(partTail)
                try finalizeCurrentPart()
                buffer.removeFirst(upperOffset + 2)
                state = .partHeaders
                return true
            } else {
                // Boundary-like byte sequence inside file/field payload (not followed by \r\n or --).
                // Flush up through the leading byte so scanning resumes after it without corrupting data.
                let safeLen = lowerOffset + 1
                let safeBytes = Data(buffer.prefix(safeLen))
                try appendToCurrentPart(safeBytes)
                buffer.removeFirst(safeLen)
                return true
            }
        }

        // No delimiter yet: keep `delimiterBytes.count + 2` tail bytes in buffer in case delimiter is split
        let keepTail = delimiterBytes.count + 2
        if buffer.count > keepTail {
            let flushLen = buffer.count - keepTail
            let toFlush = Data(buffer.prefix(flushLen))
            try appendToCurrentPart(toFlush)
            buffer.removeFirst(flushLen)
        }
        return false
    }

    private func appendToCurrentPart(_ data: Data) throws {
        guard !data.isEmpty else { return }
        if let handle = currentFileHandle {
            do {
                try handle.write(contentsOf: data)
                currentFileBytes += Int64(data.count)
            } catch {
                throw ParserError.ioFailure(error.localizedDescription)
            }
        } else {
            if currentFieldData.count + data.count > maxFieldBytes {
                throw ParserError.fieldTooLarge(currentFieldName)
            }
            currentFieldData.append(data)
        }
    }

    private func finalizeCurrentPart() throws {
        if let handle = currentFileHandle, let url = currentFileURL, let fname = currentFilename {
            try? handle.close()
            currentFileHandle = nil
            currentFileURL = nil
            files.append(UploadedPart(fieldName: currentFieldName, filename: fname, tempURL: url, byteCount: currentFileBytes))
        } else {
            let text = String(data: currentFieldData, encoding: .utf8) ?? ""
            fields[currentFieldName] = text
        }
        currentFieldData.removeAll(keepingCapacity: false)
        currentFieldName = ""
        currentFilename = nil
        currentFileBytes = 0
    }

    private static func parseContentDisposition(_ headers: String) -> (fieldName: String?, filename: String?) {
        var fieldName: String?
        var filename: String?
        for line in headers.components(separatedBy: "\r\n") {
            if line.lowercased().hasPrefix("content-disposition:") {
                if let nameRange = line.range(of: #"name="([^"]*)""#, options: .regularExpression) {
                    let s = String(line[nameRange])
                    fieldName = String(s.dropFirst(6).dropLast(1))
                }
                if let fnRange = line.range(of: #"filename="([^"]*)""#, options: .regularExpression) {
                    let s = String(line[fnRange])
                    filename = String(s.dropFirst(10).dropLast(1))
                }
            }
        }
        return (fieldName, filename)
    }

    public static func extractBoundary(from contentType: String) -> String? {
        guard contentType.lowercased().contains("multipart/form-data"),
              let range = contentType.range(of: "boundary=", options: .caseInsensitive) else {
            return nil
        }
        var b = String(contentType[range.upperBound...])
        if let semi = b.firstIndex(of: ";") {
            b = String(b[..<semi])
        }
        b = b.trimmingCharacters(in: CharacterSet(charactersIn: "\" \r\n"))
        return b.isEmpty ? nil : b
    }
}
