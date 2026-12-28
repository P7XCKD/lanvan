import XCTest
#if canImport(LanvanServerCore)
@testable import LanvanServerCore
#else
@testable import Lanvan
#endif

final class FileAndVersionStage2Tests: XCTestCase {
    private var tempRoot: URL!
    private var paths: StoragePaths!
    private var server: LanvanHTTPServer!
    private var port: Int = 0

    override func setUp() async throws {
        tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent("lanvan_stage2_\(UUID().uuidString)", isDirectory: true)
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

    private func url(_ path: String) -> URL {
        URL(string: "http://127.0.0.1:\(port)\(path)")!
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

    func testFileAndFolderCRUDAndPathTraversal() async throws {
        // 1. Create folder + duplicate auto-increment
        let (mk1Data, mk1Resp) = try await postForm("/api/files/mkdir", fields: ["folder_name": "Docs"])
        XCTAssertEqual(mk1Resp.statusCode, 200)
        let mk1JSON = try JSONSerialization.jsonObject(with: mk1Data) as? [String: Any]
        XCTAssertEqual(mk1JSON?["folder_name"] as? String, "Docs")

        let (mk2Data, mk2Resp) = try await postForm("/api/files/mkdir", fields: ["folder_name": "Docs"])
        XCTAssertEqual(mk2Resp.statusCode, 200)
        let mk2JSON = try JSONSerialization.jsonObject(with: mk2Data) as? [String: Any]
        XCTAssertEqual(mk2JSON?["folder_name"] as? String, "Docs (1)")

        // 2. Seed file and verify listing
        let sampleURL = paths.uploadsDir.appendingPathComponent("hello.txt")
        try Data("hello world".utf8).write(to: sampleURL)

        let (listData, listResp) = try await URLSession.shared.data(from: url("/api/files"))
        XCTAssertEqual((listResp as? HTTPURLResponse)?.statusCode, 200)
        let listJSON = try JSONSerialization.jsonObject(with: listData) as? [String: Any]
        let names = listJSON?["files"] as? [String] ?? []
        XCTAssertTrue(names.contains("hello.txt"))
        XCTAssertTrue(names.contains("Docs"))

        // 3. Rename + duplicate conflict (409) + missing source (404)
        let (_, renResp) = try await postForm("/api/files/rename", fields: ["filename": "hello.txt", "new_name": "renamed.txt"])
        XCTAssertEqual(renResp.statusCode, 200)

        let (_, missResp) = try await postForm("/api/files/rename", fields: ["filename": "nope.txt", "new_name": "x.txt"])
        XCTAssertEqual(missResp.statusCode, 404)

        try Data("dup".utf8).write(to: paths.uploadsDir.appendingPathComponent("dup.txt"))
        let (_, dupResp) = try await postForm("/api/files/rename", fields: ["filename": "renamed.txt", "new_name": "dup.txt"])
        XCTAssertEqual(dupResp.statusCode, 409)

        // 4. Move into Docs + self-move protection + folder listing
        let (_, movResp) = try await postForm("/api/files/move", fields: ["filename": "renamed.txt", "destination": "Docs"])
        XCTAssertEqual(movResp.statusCode, 200)

        let (_, selfMoveResp) = try await postForm("/api/files/move", fields: ["filename": "Docs", "destination": "Docs/Sub"])
        XCTAssertEqual(selfMoveResp.statusCode, 400)

        let (subListData, subListResp) = try await URLSession.shared.data(from: url("/api/folders/Docs/files"))
        XCTAssertEqual((subListResp as? HTTPURLResponse)?.statusCode, 200)
        let subJSON = try JSONSerialization.jsonObject(with: subListData) as? [String: Any]
        XCTAssertEqual(subJSON?["count"] as? Int, 1)

        // 5. Path traversal attempts
        let (_, travListResp) = try await URLSession.shared.data(from: url("/api/folders/../../etc/files"))
        XCTAssertEqual((travListResp as? HTTPURLResponse)?.statusCode, 403)

        let (_, travDelResp) = try await postForm("/api/files/delete", fields: ["filename": "../secret.txt"])
        XCTAssertEqual(travDelResp.statusCode, 400)

        // 6. Delete + idempotent delete
        let (_, del1Resp) = try await postForm("/delete/dup.txt", fields: [:])
        XCTAssertEqual(del1Resp.statusCode, 200)
        let (_, del2Resp) = try await postForm("/delete/dup.txt", fields: [:])
        XCTAssertEqual(del2Resp.statusCode, 200)
    }

    func testVersionStoreCreationHistoryAndRestore() async throws {
        let staging1 = tempRoot.appendingPathComponent("v1.tmp")
        try Data("version one".utf8).write(to: staging1)
        let (ok1, lf1) = server.versionStore.createVersionTransaction(targetDir: "", filename: "notes.txt", incomingFileURL: staging1)
        XCTAssertTrue(ok1)
        let lfId = try XCTUnwrap(lf1?.id)

        let staging2 = tempRoot.appendingPathComponent("v2.tmp")
        try Data("version two".utf8).write(to: staging2)
        let (ok2, lf2) = server.versionStore.createVersionTransaction(targetDir: "", filename: "notes.txt", incomingFileURL: staging2)
        XCTAssertTrue(ok2)
        XCTAssertEqual(lf2?.versionCount, 2)

        // Check /api/files/{id}/history
        let (histData, histResp) = try await URLSession.shared.data(from: url("/api/files/\(lfId)/history"))
        XCTAssertEqual((histResp as? HTTPURLResponse)?.statusCode, 200)
        let histJSON = try JSONSerialization.jsonObject(with: histData) as? [String: Any]
        let versions = histJSON?["versions"] as? [[String: Any]] ?? []
        XCTAssertEqual(versions.count, 2)
        let v1Id = versions.last?["id"] as? String ?? ""

        // Restore v1 as v3
        var restoreReq = URLRequest(url: url("/api/files/\(lfId)/restore"))
        restoreReq.httpMethod = "POST"
        restoreReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        restoreReq.httpBody = try JSONSerialization.data(withJSONObject: ["versionId": v1Id])
        let (_, restoreResp) = try await URLSession.shared.data(for: restoreReq)
        XCTAssertEqual((restoreResp as? HTTPURLResponse)?.statusCode, 200)

        let restoredBytes = try Data(contentsOf: paths.uploadsDir.appendingPathComponent("notes.txt"))
        XCTAssertEqual(String(decoding: restoredBytes, as: UTF8.self), "version one")
    }

    func testFullAndRangeAndLargeFileDownloads() async throws {
        // 3 MB payload to verify multi-chunk streaming off the event loop
        let size = 3 * 1024 * 1024 + 123
        var payload = Data(count: size)
        for i in stride(from: 0, to: size, by: 1024) {
            payload[i] = UInt8(i % 251)
        }
        let target = paths.uploadsDir.appendingPathComponent("large.bin")
        try payload.write(to: target)

        // 1. Full download
        let (fullData, fullResp) = try await URLSession.shared.data(from: url("/download/large.bin?download=1"))
        let httpFull = try XCTUnwrap(fullResp as? HTTPURLResponse)
        XCTAssertEqual(httpFull.statusCode, 200)
        XCTAssertEqual(httpFull.value(forHTTPHeaderField: "Accept-Ranges"), "bytes")
        XCTAssertEqual(fullData, payload)

        // 2. Explicit Range: bytes=100-1099
        var req1 = URLRequest(url: url("/download/large.bin"))
        req1.setValue("bytes=100-1099", forHTTPHeaderField: "Range")
        let (r1Data, r1Resp) = try await URLSession.shared.data(for: req1)
        let httpR1 = try XCTUnwrap(r1Resp as? HTTPURLResponse)
        XCTAssertEqual(httpR1.statusCode, 206)
        XCTAssertEqual(httpR1.value(forHTTPHeaderField: "Content-Range"), "bytes 100-1099/\(size)")
        XCTAssertEqual(r1Data, payload.subdata(in: 100..<1100))

        // 3. Suffix Range: bytes=-500
        var req2 = URLRequest(url: url("/download/large.bin"))
        req2.setValue("bytes=-500", forHTTPHeaderField: "Range")
        let (r2Data, r2Resp) = try await URLSession.shared.data(for: req2)
        XCTAssertEqual((r2Resp as? HTTPURLResponse)?.statusCode, 206)
        XCTAssertEqual(r2Data, payload.subdata(in: (size - 500)..<size))

        // 4. Invalid Range -> 416
        var reqBad = URLRequest(url: url("/download/large.bin"))
        reqBad.setValue("bytes=99999999-100000000", forHTTPHeaderField: "Range")
        let (_, badResp) = try await URLSession.shared.data(for: reqBad)
        let httpBad = try XCTUnwrap(badResp as? HTTPURLResponse)
        XCTAssertEqual(httpBad.statusCode, 416)
        XCTAssertEqual(httpBad.value(forHTTPHeaderField: "Content-Range"), "bytes */\(size)")

        // 5. HEAD request returns 200 with Content-Length and empty body
        var headReq = URLRequest(url: url("/download/large.bin"))
        headReq.httpMethod = "HEAD"
        let (headData, headResp) = try await URLSession.shared.data(for: headReq)
        let httpHead = try XCTUnwrap(headResp as? HTTPURLResponse)
        XCTAssertEqual(httpHead.statusCode, 200)
        XCTAssertEqual(httpHead.value(forHTTPHeaderField: "Content-Length"), "\(size)")
        XCTAssertTrue(headData.isEmpty)

        // 6. If-None-Match -> 304 Not Modified; If-Range mismatch -> 200 full body
        let etag = try XCTUnwrap(httpFull.value(forHTTPHeaderField: "ETag"))
        var inmReq = URLRequest(url: url("/download/large.bin"))
        inmReq.setValue(etag, forHTTPHeaderField: "If-None-Match")
        let (_, inmResp) = try await URLSession.shared.data(for: inmReq)
        XCTAssertEqual((inmResp as? HTTPURLResponse)?.statusCode, 304)

        var ifRangeReq = URLRequest(url: url("/download/large.bin"))
        ifRangeReq.setValue("bytes=0-99", forHTTPHeaderField: "Range")
        ifRangeReq.setValue("\"stale-etag\"", forHTTPHeaderField: "If-Range")
        let (ifRangeData, ifRangeResp) = try await URLSession.shared.data(for: ifRangeReq)
        XCTAssertEqual((ifRangeResp as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(ifRangeData.count, size)

        // 7. RFC 9110 end-clamping for Range exceeding fileSize
        var clampReq = URLRequest(url: url("/download/large.bin"))
        clampReq.setValue("bytes=\(size - 64)-\(size + 5000)", forHTTPHeaderField: "Range")
        let (clampData, clampResp) = try await URLSession.shared.data(for: clampReq)
        let httpClamp = clampResp as? HTTPURLResponse
        XCTAssertEqual(httpClamp?.statusCode, 206)
        XCTAssertEqual(clampData.count, 64)
        XCTAssertEqual(httpClamp?.value(forHTTPHeaderField: "Content-Range"), "bytes \(size - 64)-\(size - 1)/\(size)")
    }

    func testFolderRenameDeleteSyncsVersionStoreAndZipDownloads() async throws {
        // Create folder with a versioned file inside
        let (_, _) = try await postForm("/api/files/mkdir", fields: ["folder_name": "Proj"])
        let st = tempRoot.appendingPathComponent("spec.tmp")
        try Data("spec v1".utf8).write(to: st)
        let (ok, lf) = server.versionStore.createVersionTransaction(targetDir: "Proj", filename: "spec.txt", incomingFileURL: st)
        XCTAssertTrue(ok)
        let lfId = try XCTUnwrap(lf?.id)

        // Rename folder Proj -> ProjRenamed and verify VersionStore folder updated
        let (_, renResp) = try await postForm("/api/files/rename", fields: ["filename": "Proj", "new_name": "ProjRenamed"])
        XCTAssertEqual(renResp.statusCode, 200)
        XCTAssertEqual(server.versionStore.getLogicalFileById(lfId)?.folder, "ProjRenamed")

        // Download folder as ZIP and verify PKZIP local header signature
        let (zipData, zipResp) = try await URLSession.shared.data(from: url("/download-folder/ProjRenamed"))
        let httpZip = try XCTUnwrap(zipResp as? HTTPURLResponse)
        XCTAssertEqual(httpZip.statusCode, 200)
        XCTAssertEqual(httpZip.value(forHTTPHeaderField: "Content-Type"), "application/zip")
        XCTAssertTrue(zipData.starts(with: Data([0x50, 0x4B, 0x03, 0x04])))

        // Delete folder and verify VersionStore cleaned up
        let (_, delFolderResp) = try await postForm("/delete-folder/ProjRenamed", fields: [:])
        XCTAssertEqual(delFolderResp.statusCode, 200)
        XCTAssertNil(server.versionStore.getLogicalFileById(lfId))
    }
}
