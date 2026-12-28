import XCTest
import CryptoKit
#if canImport(LanvanServerCore)
@testable import LanvanServerCore
#else
@testable import Lanvan
#endif

final class UploadStage3Tests: XCTestCase {
    private var tempRoot: URL!
    private var paths: StoragePaths!
    private var server: LanvanHTTPServer!
    private var port: Int = 0

    override func setUp() async throws {
        tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent("lanvan_stage3_\(UUID().uuidString)", isDirectory: true)
        paths = StoragePaths(dataRoot: tempRoot)
        try paths.ensureDirectoriesExist()
        server = LanvanHTTPServer(storagePaths: paths)
        try await server.start(port: 0, enableBonjour: false)
        port = server.boundPort
    }

    override func tearDown() async throws {
        await server.stop()
        try? FileManager.default.removeItem(at: tempRoot)
    }

    // MARK: - Helpers

    private func url(_ path: String) -> URL {
        URL(string: "http://127.0.0.1:\(port)\(path)")!
    }

    private func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func makeMultipartBody(
        boundary: String,
        fields: [(String, String)] = [],
        files: [(fieldName: String, filename: String, contentType: String, data: Data)] = []
    ) -> Data {
        var body = Data()
        for (name, value) in fields {
            body.append(Data("--\(boundary)\r\n".utf8))
            body.append(Data("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".utf8))
            body.append(Data("\(value)\r\n".utf8))
        }
        for file in files {
            body.append(Data("--\(boundary)\r\n".utf8))
            body.append(Data("Content-Disposition: form-data; name=\"\(file.fieldName)\"; filename=\"\(file.filename)\"\r\n".utf8))
            body.append(Data("Content-Type: \(file.contentType)\r\n\r\n".utf8))
            body.append(file.data)
            body.append(Data("\r\n".utf8))
        }
        body.append(Data("--\(boundary)--\r\n".utf8))
        return body
    }

    private func postMultipart(
        _ path: String,
        fields: [(String, String)] = [],
        files: [(fieldName: String, filename: String, contentType: String, data: Data)] = []
    ) async throws -> (Data, HTTPURLResponse) {
        let boundary = "LanvanBoundary-\(UUID().uuidString)"
        let body = makeMultipartBody(boundary: boundary, fields: fields, files: files)
        var req = URLRequest(url: url(path))
        req.httpMethod = "POST"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.httpBody = body
        let (data, resp) = try await URLSession.shared.data(for: req)
        return (data, resp as! HTTPURLResponse)
    }

    private func postForm(_ path: String, fields: [String: String]) async throws -> (Data, HTTPURLResponse) {
        var req = URLRequest(url: url(path))
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let encoded = fields.map { k, v in
            let ek = k.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? k
            let ev = v.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? v
            return "\(ek)=\(ev)"
        }.joined(separator: "&")
        req.httpBody = Data(encoded.utf8)
        let (data, resp) = try await URLSession.shared.data(for: req)
        return (data, resp as! HTTPURLResponse)
    }

    private func uploadChunk(
        filename: String,
        partNumber: Int,
        totalParts: Int,
        fileSize: Int,
        chunkSize: Int,
        data: Data,
        parentPath: String = ""
    ) async throws -> (Data, HTTPURLResponse) {
        var fields: [(String, String)] = [
            ("filename", filename),
            ("part_number", "\(partNumber)"),
            ("total_parts", "\(totalParts)"),
            ("file_size", "\(fileSize)"),
            ("chunk_size", "\(chunkSize)")
        ]
        if !parentPath.isEmpty {
            fields.append(("parent_path", parentPath))
        }
        return try await postMultipart(
            "/upload_chunk",
            fields: fields,
            files: [("chunk", "blob", "application/octet-stream", data)]
        )
    }

    // MARK: - 1. Small Multipart Upload

    func testSmallMultipartUpload() async throws {
        let payload = Data("hello lanvan stage 3".utf8)
        let (data, resp) = try await postMultipart(
            "/upload",
            files: [("files", "greeting.txt", "text/plain", payload)]
        )
        XCTAssertEqual(resp.statusCode, 200)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        XCTAssertEqual(json?["status"] as? String, "success")

        let savedURL = paths.uploadsDir.appendingPathComponent("greeting.txt")
        XCTAssertTrue(FileManager.default.fileExists(atPath: savedURL.path))
        XCTAssertEqual(try Data(contentsOf: savedURL), payload)
    }

    // MARK: - 2. Large Streamed Upload (Split Boundaries + Disk Streaming)

    func testLargeStreamedMultipartUpload() async throws {
        // 3.5 MB deterministic payload exceeding typical TCP/NIO chunk buffers
        let size = 3_500_000
        var largeData = Data(count: size)
        largeData.withUnsafeMutableBytes { rawBuf in
            guard let ptr = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            for i in 0..<size {
                ptr[i] = UInt8((i * 31 + 7) & 0xFF)
            }
        }

        let (data, resp) = try await postMultipart(
            "/upload",
            fields: [("parent_path", "BigUploads")],
            files: [("files", "large_stream.bin", "application/octet-stream", largeData)]
        )
        XCTAssertEqual(resp.statusCode, 200)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        XCTAssertEqual(json?["status"] as? String, "success")

        let savedURL = paths.uploadsDir.appendingPathComponent("BigUploads/large_stream.bin")
        XCTAssertTrue(FileManager.default.fileExists(atPath: savedURL.path))
        let diskData = try Data(contentsOf: savedURL)
        XCTAssertEqual(diskData.count, size)
        XCTAssertEqual(sha256Hex(diskData), sha256Hex(largeData))

        // Also verify MultipartStreamParser handles arbitrary 17-byte split boundaries directly
        let boundary = "SplitBoundaryTest"
        let sample = Data(repeating: 0xAB, count: 8192)
        let rawBody = makeMultipartBody(
            boundary: boundary,
            fields: [("parent_path", "Nested")],
            files: [("files", "split.bin", "application/octet-stream", sample)]
        )
        let parser = try MultipartStreamParser(boundary: boundary, tempDir: paths.tempChunksDir)
        var offset = 0
        while offset < rawBody.count {
            let end = min(offset + 17, rawBody.count)
            try parser.feed(rawBody.subdata(in: offset..<end))
            offset = end
        }
        let parsed = try parser.finish()
        XCTAssertEqual(parsed.fields["parent_path"], "Nested")
        XCTAssertEqual(parsed.files.count, 1)
        XCTAssertEqual(parsed.files[0].byteCount, Int64(sample.count))
        XCTAssertEqual(try Data(contentsOf: parsed.files[0].tempURL), sample)
        parser.cleanupTempFiles()
    }

    // MARK: - 3. Multiple Multipart Fields & Files

    func testMultipleMultipartFieldsAndFiles() async throws {
        let first = Data("first-file-content".utf8)
        let second = Data("second-file-content".utf8)
        let (data, resp) = try await postMultipart(
            "/upload",
            fields: [("parent_path", "MultiDir")],
            files: [
                ("files", "one.txt", "text/plain", first),
                ("files", "two.txt", "text/plain", second)
            ]
        )
        XCTAssertEqual(resp.statusCode, 200)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        XCTAssertEqual(json?["status"] as? String, "success")

        XCTAssertEqual(try Data(contentsOf: paths.uploadsDir.appendingPathComponent("MultiDir/one.txt")), first)
        XCTAssertEqual(try Data(contentsOf: paths.uploadsDir.appendingPathComponent("MultiDir/two.txt")), second)
    }

    // MARK: - 4, 5, 6, 8, 9, 10. Chunked Upload, Out-of-Order, Duplicates, Resume Status, Finalization, Idempotent Repeat

    func testChunkedUploadOutOfOrderDuplicatesResumeAndIdempotentFinalize() async throws {
        let chunkSize = 1024
        let part0 = Data(repeating: 0x41, count: chunkSize)
        let part1 = Data(repeating: 0x42, count: chunkSize)
        let part2 = Data(repeating: 0x43, count: 512)
        var fullData = Data()
        fullData.append(part0)
        fullData.append(part1)
        fullData.append(part2)
        let expectedHash = sha256Hex(fullData)

        // Check optimal chunk-size recommendation endpoint
        let (csData, csResp) = try await URLSession.shared.data(from: url("/api/upload/chunk-size/\(fullData.count)"))
        XCTAssertEqual((csResp as? HTTPURLResponse)?.statusCode, 200)
        let csJSON = try JSONSerialization.jsonObject(with: csData) as? [String: Any]
        XCTAssertNotNil(csJSON?["optimal_chunk_size"] as? Int)

        // Upload part 3 first (1-based, out-of-order)
        let (_, r3) = try await uploadChunk(
            filename: "chunked.bin",
            partNumber: 3,
            totalParts: 3,
            fileSize: fullData.count,
            chunkSize: chunkSize,
            data: part2,
            parentPath: "ChunkDir"
        )
        XCTAssertEqual(r3.statusCode, 200)

        // Upload part 1
        let (_, r1) = try await uploadChunk(
            filename: "chunked.bin",
            partNumber: 1,
            totalParts: 3,
            fileSize: fullData.count,
            chunkSize: chunkSize,
            data: part0,
            parentPath: "ChunkDir"
        )
        XCTAssertEqual(r1.statusCode, 200)

        // Query resume-status before part 2 arrives
        let (rsData, rsResp) = try await URLSession.shared.data(
            from: url("/api/upload/resume-status?filename=chunked.bin&parent_path=ChunkDir&total_parts=3&file_size=\(fullData.count)&chunk_size=\(chunkSize)")
        )
        XCTAssertEqual((rsResp as? HTTPURLResponse)?.statusCode, 200)
        let rsJSON = try JSONSerialization.jsonObject(with: rsData) as? [String: Any]
        XCTAssertEqual(rsJSON?["resumable"] as? Bool, true)
        XCTAssertEqual((rsJSON?["received_parts"] as? [Int])?.sorted(), [1, 3])

        // Upload part 2, then identical duplicate part 2
        let (_, r2) = try await uploadChunk(
            filename: "chunked.bin",
            partNumber: 2,
            totalParts: 3,
            fileSize: fullData.count,
            chunkSize: chunkSize,
            data: part1,
            parentPath: "ChunkDir"
        )
        XCTAssertEqual(r2.statusCode, 200)

        let (_, r2Dup) = try await uploadChunk(
            filename: "chunked.bin",
            partNumber: 2,
            totalParts: 3,
            fileSize: fullData.count,
            chunkSize: chunkSize,
            data: part1,
            parentPath: "ChunkDir"
        )
        XCTAssertEqual(r2Dup.statusCode, 200)

        // Finalize with expected_size and expected_sha256
        let (finData, finResp) = try await postForm("/finalize_upload", fields: [
            "filename": "chunked.bin",
            "parent_path": "ChunkDir",
            "total_parts": "3",
            "expected_size": "\(fullData.count)",
            "expected_sha256": expectedHash
        ])
        XCTAssertEqual(finResp.statusCode, 200)
        let finJSON = try JSONSerialization.jsonObject(with: finData) as? [String: Any]
        XCTAssertEqual(finJSON?["status"] as? String, "success")

        let finalURL = paths.uploadsDir.appendingPathComponent("ChunkDir/chunked.bin")
        XCTAssertEqual(try Data(contentsOf: finalURL), fullData)

        // Repeated finalization must remain idempotent
        let (fin2Data, fin2Resp) = try await postForm("/finalize_upload", fields: [
            "filename": "chunked.bin",
            "parent_path": "ChunkDir",
            "total_parts": "3",
            "expected_size": "\(fullData.count)",
            "expected_sha256": expectedHash
        ])
        XCTAssertEqual(fin2Resp.statusCode, 200)
        let fin2JSON = try JSONSerialization.jsonObject(with: fin2Data) as? [String: Any]
        XCTAssertEqual(fin2JSON?["status"] as? String, "success")
        XCTAssertEqual(try Data(contentsOf: finalURL), fullData)
    }

    // MARK: - 7. Missing Chunks Rejected on Finalize

    func testMissingChunksRejectedOnFinalize() async throws {
        let part0 = Data(repeating: 0x55, count: 512)
        let (_, r1) = try await uploadChunk(
            filename: "incomplete.bin",
            partNumber: 1,
            totalParts: 2,
            fileSize: 1024,
            chunkSize: 512,
            data: part0
        )
        XCTAssertEqual(r1.statusCode, 200)

        let (_, finResp) = try await postForm("/finalize_upload", fields: [
            "filename": "incomplete.bin",
            "total_parts": "2"
        ])
        XCTAssertEqual(finResp.statusCode, 400)
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.uploadsDir.appendingPathComponent("incomplete.bin").path))
    }

    // MARK: - 11. Interrupted Upload & Cancel Cleanup

    func testInterruptedUploadAndCancelCleanup() async throws {
        let part0 = Data(repeating: 0x77, count: 256)
        let (_, r1) = try await uploadChunk(
            filename: "cancelled.bin",
            partNumber: 1,
            totalParts: 3,
            fileSize: 768,
            chunkSize: 256,
            data: part0
        )
        XCTAssertEqual(r1.statusCode, 200)

        let (cancelData, cancelResp) = try await postForm("/api/cancel-upload", fields: [
            "filename": "cancelled.bin"
        ])
        XCTAssertEqual(cancelResp.statusCode, 200)
        let cancelJSON = try JSONSerialization.jsonObject(with: cancelData) as? [String: Any]
        XCTAssertEqual(cancelJSON?["status"] as? String, "success")

        let (rsData, rsResp) = try await URLSession.shared.data(
            from: url("/api/upload/resume-status?filename=cancelled.bin&total_parts=3&file_size=768&chunk_size=256")
        )
        XCTAssertEqual((rsResp as? HTTPURLResponse)?.statusCode, 200)
        let rsJSON = try JSONSerialization.jsonObject(with: rsData) as? [String: Any]
        XCTAssertEqual(rsJSON?["resumable"] as? Bool, false)
    }

    // MARK: - 12. Malformed Multipart Data

    func testMalformedMultipartDataRejectedAndCleaned() async throws {
        // Direct parser check with truncated stream
        let parser = try MultipartStreamParser(boundary: "BadBoundary", tempDir: paths.tempChunksDir)
        let partialBody = Data("--BadBoundary\r\nContent-Disposition: form-data; name=\"files\"; filename=\"bad.bin\"\r\nContent-Type: application/octet-stream\r\n\r\npartial-no-closing-boundary".utf8)
        try parser.feed(partialBody)
        XCTAssertThrowsError(try parser.finish())
        parser.cleanupTempFiles()

        // HTTP check with malformed multipart body
        var req = URLRequest(url: url("/upload"))
        req.httpMethod = "POST"
        req.setValue("multipart/form-data; boundary=BrokenBoundary", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data("not-valid-multipart-bytes".utf8)
        let (_, resp) = try await URLSession.shared.data(for: req)
        XCTAssertEqual((resp as! HTTPURLResponse).statusCode, 400)

        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: paths.tempChunksDir.path)) ?? []
        let partTemps = leftovers.filter { $0.hasSuffix(".parttmp") }
        XCTAssertTrue(partTemps.isEmpty)
    }

    // MARK: - 13. Invalid Filenames & Path Traversal

    func testInvalidFilenamesAndPathTraversalRejected() async throws {
        let payload = Data("evil".utf8)

        let (_, trav1) = try await postMultipart(
            "/upload",
            files: [("files", "../escape.txt", "text/plain", payload)]
        )
        XCTAssertEqual(trav1.statusCode, 400)

        let (_, trav2) = try await postMultipart(
            "/upload",
            fields: [("parent_path", "../../etc")],
            files: [("files", "passwd.txt", "text/plain", payload)]
        )
        XCTAssertEqual(trav2.statusCode, 400)

        let (_, trav3) = try await uploadChunk(
            filename: "/abs/evil.bin",
            partNumber: 1,
            totalParts: 1,
            fileSize: payload.count,
            chunkSize: payload.count,
            data: payload
        )
        XCTAssertEqual(trav3.statusCode, 400)

        XCTAssertFalse(FileManager.default.fileExists(atPath: tempRoot.appendingPathComponent("escape.txt").path))
    }

    // MARK: - 14. Concurrent Uploads

    func testConcurrentUploads() async throws {
        let count = 6
        try await withThrowingTaskGroup(of: Void.self) { group in
            for idx in 0..<count {
                group.addTask {
                    let content = Data("concurrent-payload-\(idx)-\(String(repeating: "x", count: 4096))".utf8)
                    let (_, resp) = try await self.postMultipart(
                        "/upload",
                        fields: [("parent_path", "Concurrent")],
                        files: [("files", "item_\(idx).txt", "text/plain", content)]
                    )
                    XCTAssertEqual(resp.statusCode, 200)
                }
            }
            try await group.waitForAll()
        }

        for idx in 0..<count {
            let fileURL = paths.uploadsDir.appendingPathComponent("Concurrent/item_\(idx).txt")
            XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
        }
    }

    // MARK: - 15. Temporary-File Cleanup

    func testTemporaryFileCleanupAfterUploads() async throws {
        let payload = Data(repeating: 0x33, count: 4096)
        let (_, resp) = try await postMultipart(
            "/upload",
            files: [("files", "clean_check.bin", "application/octet-stream", payload)]
        )
        XCTAssertEqual(resp.statusCode, 200)

        let tempEntries = (try? FileManager.default.contentsOfDirectory(atPath: paths.tempChunksDir.path)) ?? []
        XCTAssertTrue(tempEntries.isEmpty, "Expected tempChunksDir to be clean, found: \(tempEntries)")
    }

    // MARK: - 16. Deep Audit: Boundary-Like Sequences Inside Binary File Contents

    func testBoundaryLikeBytesInsideBinaryPayload() async throws {
        let boundary = "AuditBoundary123"
        var binaryPayload = Data("prefix-".utf8)
        binaryPayload.append(Data("\r\n--\(boundary)NOT_A_BOUNDARY\r\n".utf8))
        binaryPayload.append(Data("--\(boundary)ALSO_DATA".utf8))
        binaryPayload.append(Data(repeating: 0xEE, count: 2048))

        let rawBody = makeMultipartBody(
            boundary: boundary,
            fields: [("parent_path", "BinaryAudit")],
            files: [("files", "tricky.bin", "application/octet-stream", binaryPayload)]
        )
        let parser = try MultipartStreamParser(boundary: boundary, tempDir: paths.tempChunksDir)
        var offset = 0
        while offset < rawBody.count {
            let end = min(offset + 11, rawBody.count)
            try parser.feed(rawBody.subdata(in: offset..<end))
            offset = end
        }
        let parsed = try parser.finish()
        XCTAssertEqual(parsed.files.count, 1)
        XCTAssertEqual(try Data(contentsOf: parsed.files[0].tempURL), binaryPayload)
        parser.cleanupTempFiles()
    }

    // MARK: - 17. Deep Audit: Empty File Upload

    func testEmptyFileMultipartUpload() async throws {
        let (_, resp) = try await postMultipart(
            "/upload",
            files: [("files", "empty.txt", "text/plain", Data())]
        )
        XCTAssertEqual(resp.statusCode, 200)
        let saved = paths.uploadsDir.appendingPathComponent("empty.txt")
        XCTAssertTrue(FileManager.default.fileExists(atPath: saved.path))
        XCTAssertEqual(try Data(contentsOf: saved).count, 0)
    }

    // MARK: - 18. Deep Audit: Conflicting Duplicate Chunk Rejected (409)

    func testConflictingDuplicateChunkRejected() async throws {
        let original = Data(repeating: 0x11, count: 512)
        let conflicting = Data(repeating: 0x22, count: 512)

        let (_, okResp) = try await uploadChunk(
            filename: "conflict.bin",
            partNumber: 1,
            totalParts: 2,
            fileSize: 1024,
            chunkSize: 512,
            data: original
        )
        XCTAssertEqual(okResp.statusCode, 200)

        let (_, conflictResp) = try await uploadChunk(
            filename: "conflict.bin",
            partNumber: 1,
            totalParts: 2,
            fileSize: 1024,
            chunkSize: 512,
            data: conflicting
        )
        XCTAssertEqual(conflictResp.statusCode, 409)

        // Upload part 2 and finalize: original part 1 must remain intact
        let part2 = Data(repeating: 0x33, count: 512)
        let (_, p2Resp) = try await uploadChunk(
            filename: "conflict.bin",
            partNumber: 2,
            totalParts: 2,
            fileSize: 1024,
            chunkSize: 512,
            data: part2
        )
        XCTAssertEqual(p2Resp.statusCode, 200)

        let (_, finResp) = try await postForm("/finalize_upload", fields: [
            "filename": "conflict.bin",
            "total_parts": "2"
        ])
        XCTAssertEqual(finResp.statusCode, 200)
        XCTAssertEqual(try Data(contentsOf: paths.uploadsDir.appendingPathComponent("conflict.bin")), original + part2)
    }

    // MARK: - 19. Deep Audit: Manifest Recovery After Simulated Restart & Corrupted Manifest

    func testManifestRecoveryAfterRestartAndCorruptedManifest() async throws {
        let p1 = Data(repeating: 0xA1, count: 512)
        let p2 = Data(repeating: 0xB2, count: 512)
        let (_, r1) = try await uploadChunk(
            filename: "restart.bin",
            partNumber: 1,
            totalParts: 2,
            fileSize: 1024,
            chunkSize: 512,
            data: p1
        )
        XCTAssertEqual(r1.statusCode, 200)

        // Simulate app restart by stopping server and booting a fresh server on the same StoragePaths
        await server.stop()
        server = LanvanHTTPServer(storagePaths: paths)
        try await server.start(port: 0, enableBonjour: false)
        port = server.boundPort

        let (rsData, rsResp) = try await URLSession.shared.data(
            from: url("/api/upload/resume-status?filename=restart.bin&total_parts=2&file_size=1024&chunk_size=512")
        )
        XCTAssertEqual((rsResp as? HTTPURLResponse)?.statusCode, 200)
        let rsJSON = try JSONSerialization.jsonObject(with: rsData) as? [String: Any]
        XCTAssertEqual(rsJSON?["resumable"] as? Bool, true)
        XCTAssertEqual(rsJSON?["received_parts"] as? [Int], [1])

        // Upload part 2 and finalize after restart
        let (_, r2) = try await uploadChunk(
            filename: "restart.bin",
            partNumber: 2,
            totalParts: 2,
            fileSize: 1024,
            chunkSize: 512,
            data: p2
        )
        XCTAssertEqual(r2.statusCode, 200)
        let (_, finResp) = try await postForm("/finalize_upload", fields: [
            "filename": "restart.bin",
            "total_parts": "2"
        ])
        XCTAssertEqual(finResp.statusCode, 200)
        XCTAssertEqual(try Data(contentsOf: paths.uploadsDir.appendingPathComponent("restart.bin")), p1 + p2)

        // Corrupted manifest recovery
        let corruptManifestURL = paths.tempChunksDir.appendingPathComponent("corrupt.bin.manifest.json")
        try Data("{not-valid-json".utf8).write(to: corruptManifestURL)
        try Data("orphan".utf8).write(to: paths.tempChunksDir.appendingPathComponent("corrupt.bin.part1"))

        let (crsData, crsResp) = try await URLSession.shared.data(
            from: url("/api/upload/resume-status?filename=corrupt.bin&total_parts=2&file_size=1024&chunk_size=512")
        )
        XCTAssertEqual((crsResp as? HTTPURLResponse)?.statusCode, 200)
        let crsJSON = try JSONSerialization.jsonObject(with: crsData) as? [String: Any]
        XCTAssertEqual(crsJSON?["resumable"] as? Bool, false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: corruptManifestURL.path))
    }

    // MARK: - 20. Deep Audit: Failed Finalization Preserves Existing File & Blocks False Idempotency

    func testFailedFinalizationPreservesDestinationAndBlocksFalseAlreadyFinalized() async throws {
        let existingData = Data("original-file-content".utf8)
        let (_, upResp) = try await postMultipart(
            "/upload",
            files: [("files", "protected.txt", "text/plain", existingData)]
        )
        XCTAssertEqual(upResp.statusCode, 200)

        // Calling finalize_upload with NO chunks must NOT falsely succeed just because destination exists
        let (_, fakeFinResp) = try await postForm("/finalize_upload", fields: [
            "filename": "protected.txt",
            "total_parts": "1"
        ])
        XCTAssertEqual(fakeFinResp.statusCode, 400)

        // Upload a chunk, then fail expected_sha256 check: existing file and chunk must remain safe
        let newChunk = Data("new-bad-content".utf8)
        let (_, cResp) = try await uploadChunk(
            filename: "protected.txt",
            partNumber: 1,
            totalParts: 1,
            fileSize: newChunk.count,
            chunkSize: newChunk.count,
            data: newChunk
        )
        XCTAssertEqual(cResp.statusCode, 200)

        let (_, badFinResp) = try await postForm("/finalize_upload", fields: [
            "filename": "protected.txt",
            "total_parts": "1",
            "expected_sha256": String(repeating: "0", count: 64)
        ])
        XCTAssertEqual(badFinResp.statusCode, 400)
        XCTAssertEqual(try Data(contentsOf: paths.uploadsDir.appendingPathComponent("protected.txt")), existingData)
    }

    // MARK: - 21. Deep Audit: Concurrent Finalization & Disconnect Cleanup

    func testConcurrentFinalizationAndStaleCleanup() async throws {
        let part1 = Data(repeating: 0x5A, count: 512)
        let (_, cResp) = try await uploadChunk(
            filename: "race.bin",
            partNumber: 1,
            totalParts: 1,
            fileSize: part1.count,
            chunkSize: part1.count,
            data: part1
        )
        XCTAssertEqual(cResp.statusCode, 200)

        // Concurrent finalizations for the same upload ID
        try await withThrowingTaskGroup(of: Int.self) { group in
            for _ in 0..<4 {
                group.addTask {
                    let (_, resp) = try await self.postForm("/finalize_upload", fields: [
                        "filename": "race.bin",
                        "total_parts": "1",
                        "expected_size": "\(part1.count)",
                        "expected_sha256": self.sha256Hex(part1)
                    ])
                    return resp.statusCode
                }
            }
            for try await code in group {
                XCTAssertEqual(code, 200)
            }
        }

        // Verify stale cleanup helper removes expired manifests
        let assembler = UploadAssembler(storagePaths: paths, versionStore: VersionStore(storagePaths: paths))
        let staleManifest = paths.tempChunksDir.appendingPathComponent("stale.bin.manifest.json")
        let expiredJSON = "{\"file_id\":\"stale.bin\",\"filename\":\"stale.bin\",\"expected_parts\":1,\"total_size\":10,\"chunk_size\":10,\"received_parts\":[1],\"updated_at\":1.0}"
        try Data(expiredJSON.utf8).write(to: staleManifest)
        try Data("stale".utf8).write(to: paths.tempChunksDir.appendingPathComponent("stale.bin.part1"))
        let cleaned = assembler.cleanupStaleUploads(maxAgeSeconds: 60)
        XCTAssertGreaterThanOrEqual(cleaned, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: staleManifest.path))
    }
}
