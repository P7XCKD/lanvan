import XCTest
#if canImport(LanvanServerCore)
@testable import LanvanServerCore
#else
@testable import Lanvan
#endif

final class WebSocketStage4Tests: XCTestCase {
    private var tempRoot: URL!
    private var paths: StoragePaths!
    private var server: LanvanHTTPServer!
    private var port: Int = 0

    override func setUp() async throws {
        tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent("lanvan_stage4_\(UUID().uuidString)", isDirectory: true)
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

    private func httpURL(_ path: String) -> URL {
        URL(string: "http://127.0.0.1:\(port)\(path)")!
    }

    private func wsURL(_ path: String) -> URL {
        URL(string: "ws://127.0.0.1:\(port)\(path)")!
    }

    private func connectWS(_ path: String) async throws -> URLSessionWebSocketTask {
        let task = URLSession.shared.webSocketTask(with: wsURL(path))
        task.resume()
        // Wait briefly for handshake completion
        try await Task.sleep(nanoseconds: 100_000_000)
        return task
    }

    private func receiveText(_ task: URLSessionWebSocketTask, timeoutSeconds: Double = 3.0) async throws -> String {
        try await withThrowingTaskGroup(of: String.self) { group in
            group.addTask {
                let msg = try await task.receive()
                switch msg {
                case .string(let text): return text
                case .data(let data): return String(data: data, encoding: .utf8) ?? ""
                @unknown default: return ""
                }
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(timeoutSeconds * 1_000_000_000))
                task.cancel(with: .goingAway, reason: nil)
                throw URLError(.timedOut)
            }
            let result = try await group.next()!
            group.cancelAll()
            return result
        }
    }

    private func postForm(_ path: String, fields: [String: String]) async throws -> (Data, HTTPURLResponse) {
        var req = URLRequest(url: httpURL(path))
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

    private func postJSON(_ path: String, payload: [String: Any]) async throws -> (Data, HTTPURLResponse) {
        var req = URLRequest(url: httpURL(path))
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (data, resp) = try await URLSession.shared.data(for: req)
        return (data, resp as! HTTPURLResponse)
    }

    // MARK: - 1 & 2. Upgrade & Invalid Upgrade Requests

    func testWebSocketUpgradesAndInvalidUpgradeRejected() async throws {
        let ws1 = try await connectWS("/ws/file_events")
        let ws2 = try await connectWS("/ws/file-events")
        let ws3 = try await connectWS("/ws/clipboard")
        let ws4 = try await connectWS("/ws/upload-status")
        let ws5 = try await connectWS("/ws/ui-events?client_id=test-client")

        let stats = server.webSocketHub.connectionStats()
        XCTAssertEqual(stats["file_events"], 2)
        XCTAssertEqual(stats["clipboard"], 1)
        XCTAssertEqual(stats["upload_status"], 1)
        XCTAssertEqual(stats["ui_events"], 1)

        ws1.cancel(with: .normalClosure, reason: nil)
        ws2.cancel(with: .normalClosure, reason: nil)
        ws3.cancel(with: .normalClosure, reason: nil)
        ws4.cancel(with: .normalClosure, reason: nil)
        ws5.cancel(with: .normalClosure, reason: nil)

        // Plain HTTP GET to unknown WS path must return 404
        let (_, badResp) = try await URLSession.shared.data(from: httpURL("/ws/unknown"))
        XCTAssertEqual((badResp as! HTTPURLResponse).statusCode, 404)
    }

    // MARK: - 3 & 4. Multiple Simultaneous Clients & Disconnect Cleanup

    func testMultipleClientsAndDisconnectCleanup() async throws {
        let c1 = try await connectWS("/ws/file_events")
        let c2 = try await connectWS("/ws/file_events")
        XCTAssertEqual(server.webSocketHub.connectionStats()["file_events"], 2)

        c1.cancel(with: .goingAway, reason: nil)
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(server.webSocketHub.connectionStats()["file_events"], 1)

        c2.cancel(with: .goingAway, reason: nil)
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(server.webSocketHub.connectionStats()["file_events"], 0)
    }

    // MARK: - 5. Ping / Pong

    func testPingPongAcrossEndpoints() async throws {
        let fileWS = try await connectWS("/ws/file_events")
        try await fileWS.send(.string("ping"))
        let filePong = try await receiveText(fileWS)
        XCTAssertEqual(filePong, "pong")

        let uiWS = try await connectWS("/ws/ui-events")
        try await uiWS.send(.string("{\"type\":\"ping\"}"))
        let uiPongRaw = try await receiveText(uiWS)
        let uiPong = try JSONSerialization.jsonObject(with: Data(uiPongRaw.utf8)) as? [String: Any]
        XCTAssertEqual(uiPong?["version"] as? Int, 1)
        XCTAssertEqual(uiPong?["type"] as? String, "pong")

        // Native WebSocket control-frame ping/pong
        let exp = expectation(description: "WS control pong")
        fileWS.sendPing { error in
            XCTAssertNil(error)
            exp.fulfill()
        }
        await fulfillment(of: [exp], timeout: 3.0)

        fileWS.cancel(with: .normalClosure, reason: nil)
        uiWS.cancel(with: .normalClosure, reason: nil)
    }

    // MARK: - 6. File Event Broadcasting

    func testFileEventBroadcastingAndFailedOperationSilence() async throws {
        let c1 = try await connectWS("/ws/file_events")
        let c2 = try await connectWS("/ws/file_events")

        // Failed rename must NOT broadcast
        let (_, failResp) = try await postForm("/api/files/rename", fields: ["filename": "missing.txt", "new_name": "x.txt"])
        XCTAssertEqual(failResp.statusCode, 404)

        // Successful mkdir must broadcast to both clients
        let (_, mkResp) = try await postForm("/api/files/mkdir", fields: ["folder_name": "LiveDocs"])
        XCTAssertEqual(mkResp.statusCode, 200)

        let msg1 = try await receiveText(c1)
        let msg2 = try await receiveText(c2)
        let json1 = try JSONSerialization.jsonObject(with: Data(msg1.utf8)) as? [String: Any]
        let json2 = try JSONSerialization.jsonObject(with: Data(msg2.utf8)) as? [String: Any]

        XCTAssertEqual(json1?["type"] as? String, "file_change")
        XCTAssertEqual(json1?["action"] as? String, "mkdir")
        XCTAssertEqual(json1?["path"] as? String, "LiveDocs")
        XCTAssertEqual(json2?["action"] as? String, "mkdir")

        c1.cancel(with: .normalClosure, reason: nil)
        c2.cancel(with: .normalClosure, reason: nil)
    }

    // MARK: - 7. Clipboard Synchronization & Persistence

    func testClipboardSynchronizationCRUDAndPersistence() async throws {
        let clipWS = try await connectWS("/ws/clipboard")

        let unicodeText = "Hello Lanvan 🚀 — café & 日本語"
        let (addData, addResp) = try await postJSON("/api/clipboard/add", payload: ["data": unicodeText])
        XCTAssertEqual(addResp.statusCode, 200)
        let addJSON = try JSONSerialization.jsonObject(with: addData) as? [String: Any]
        let itemDict = addJSON?["item"] as? [String: Any]
        let itemId = try XCTUnwrap(itemDict?["id"] as? Int)

        let wsUpdate = try await receiveText(clipWS)
        XCTAssertEqual(wsUpdate, "refresh")

        // List & Get
        let (listData, listResp) = try await URLSession.shared.data(from: httpURL("/api/clipboard/list"))
        XCTAssertEqual((listResp as? HTTPURLResponse)?.statusCode, 200)
        let listJSON = try JSONSerialization.jsonObject(with: listData) as? [String: Any]
        XCTAssertEqual(listJSON?["count"] as? Int, 1)

        let (getData, getResp) = try await URLSession.shared.data(from: httpURL("/api/clipboard/get/\(itemId)"))
        XCTAssertEqual((getResp as? HTTPURLResponse)?.statusCode, 200)
        let getJSON = try JSONSerialization.jsonObject(with: getData) as? [String: Any]
        XCTAssertEqual((getJSON?["item"] as? [String: Any])?["data"] as? String, unicodeText)

        // Persistence across fresh ClipboardStore
        let reloaded = ClipboardStore(storagePaths: paths)
        XCTAssertEqual(reloaded.status()["count"] as? Int, 1)

        // ZIP download
        let (zipData, zipResp) = try await postJSON("/api/clipboard/download-zip", payload: ["item_ids": [itemId]])
        XCTAssertEqual(zipResp.statusCode, 200)
        XCTAssertEqual(zipData.prefix(2), Data([0x50, 0x4B])) // PK ZIP signature

        // Delete & Clear
        var delReq = URLRequest(url: httpURL("/api/clipboard/remove/\(itemId)"))
        delReq.httpMethod = "DELETE"
        let (_, delResp) = try await URLSession.shared.data(for: delReq)
        XCTAssertEqual((delResp as! HTTPURLResponse).statusCode, 200)
        let delUpdate = try await receiveText(clipWS)
        XCTAssertEqual(delUpdate, "refresh")

        var clrReq = URLRequest(url: httpURL("/api/clipboard/clear"))
        clrReq.httpMethod = "DELETE"
        let (_, clrResp) = try await URLSession.shared.data(for: clrReq)
        XCTAssertEqual((clrResp as! HTTPURLResponse).statusCode, 200)

        clipWS.cancel(with: .normalClosure, reason: nil)
    }

    // MARK: - 8. Upload Progress Notifications

    func testUploadStatusProgressAndCompletionEvents() async throws {
        let upWS = try await connectWS("/ws/upload-status")
        try await upWS.send(.string("{\"type\":\"subscribe\",\"upload_id\":\"live_up.bin\"}"))
        try await Task.sleep(nanoseconds: 50_000_000)

        let chunkData = Data(repeating: 0x4F, count: 512)
        let boundary = "Stage4UploadBoundary"
        var body = Data()
        for (k, v) in [("filename", "live_up.bin"), ("part_number", "1"), ("total_parts", "1"), ("file_size", "512"), ("chunk_size", "512")] {
            body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(k)\"\r\n\r\n\(v)\r\n".utf8))
        }
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"chunk\"; filename=\"blob\"\r\nContent-Type: application/octet-stream\r\n\r\n".utf8))
        body.append(chunkData)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        var req = URLRequest(url: httpURL("/upload_chunk"))
        req.httpMethod = "POST"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.httpBody = body
        let (_, cResp) = try await URLSession.shared.data(for: req)
        XCTAssertEqual((cResp as! HTTPURLResponse).statusCode, 200)

        let progressRaw = try await receiveText(upWS)
        let progressJSON = try JSONSerialization.jsonObject(with: Data(progressRaw.utf8)) as? [String: Any]
        XCTAssertEqual(progressJSON?["type"] as? String, "upload_progress")
        XCTAssertEqual(progressJSON?["upload_id"] as? String, "live_up.bin")

        let (_, finResp) = try await postForm("/finalize_upload", fields: ["filename": "live_up.bin", "total_parts": "1"])
        XCTAssertEqual(finResp.statusCode, 200)

        let completeRaw = try await receiveText(upWS)
        let completeJSON = try JSONSerialization.jsonObject(with: Data(completeRaw.utf8)) as? [String: Any]
        XCTAssertEqual(completeJSON?["type"] as? String, "upload_complete")

        let listUpdatedRaw = try await receiveText(upWS)
        let listUpdatedJSON = try JSONSerialization.jsonObject(with: Data(listUpdatedRaw.utf8)) as? [String: Any]
        XCTAssertEqual(listUpdatedJSON?["type"] as? String, "file_list_updated")

        upWS.cancel(with: .normalClosure, reason: nil)
    }

    // MARK: - 9 & 10. UI Events & Malformed Messages

    func testUIEventsAndMalformedMessagesHandledSafely() async throws {
        let uiWS = try await connectWS("/ws/ui-events?client_id=c1")

        // Malformed JSON must not close or break connection
        try await uiWS.send(.string("{not-json"))
        try await Task.sleep(nanoseconds: 50_000_000)

        server.webSocketHub.broadcastUIEvent(type: "ui.toast", payload: ["message": "Synced", "level": "info"])
        let raw = try await receiveText(uiWS)
        let json = try JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any]
        XCTAssertEqual(json?["version"] as? Int, 1)
        XCTAssertEqual(json?["type"] as? String, "ui.toast")
        XCTAssertEqual((json?["payload"] as? [String: Any])?["message"] as? String, "Synced")

        uiWS.cancel(with: .normalClosure, reason: nil)
    }

    // MARK: - 11. Server Shutdown With Active Connections

    func testServerShutdownClosesActiveWebSockets() async throws {
        let ws1 = try await connectWS("/ws/file_events")
        let ws2 = try await connectWS("/ws/clipboard")
        XCTAssertEqual(server.webSocketHub.connectionStats()["file_events"], 1)
        XCTAssertEqual(server.webSocketHub.connectionStats()["clipboard"], 1)

        await server.stop()
        XCTAssertEqual(server.webSocketHub.connectionStats()["file_events"], 0)
        XCTAssertEqual(server.webSocketHub.connectionStats()["clipboard"], 0)

        ws1.cancel(with: .normalClosure, reason: nil)
        ws2.cancel(with: .normalClosure, reason: nil)
    }

    // MARK: - 12. Deep Audit: Path-Based Upload Subscription, Isolation & Invalid IDs

    func testPathBasedUploadSubscriptionIsolationAndInvalidIDs() async throws {
        // Invalid upload_id subscription must not crash or leak
        let upWS = try await connectWS("/ws/upload-status")
        try await upWS.send(.string("{\"type\":\"subscribe\",\"upload_id\":\"../evil\"}"))
        try await upWS.send(.string("{\"type\":\"subscribe\",\"upload_id\":\"\(String(repeating: "a", count: 300))\"}"))

        // Subscribe to a different upload via path-based endpoint
        let otherWS = try await connectWS("/ws/upload-status/other_file.bin")
        let targetWS = try await connectWS("/ws/upload-status/target_file.bin")

        // Drain and verify initial upload_status snapshots sent on path-based connect
        let otherInitMsg = try await receiveText(otherWS)
        let otherInitJSON = try JSONSerialization.jsonObject(with: Data(otherInitMsg.utf8)) as? [String: Any]
        XCTAssertEqual(otherInitJSON?["type"] as? String, "upload_status")
        XCTAssertEqual(otherInitJSON?["upload_id"] as? String, "other_file.bin")

        let targetInitMsg = try await receiveText(targetWS)
        let targetInitJSON = try JSONSerialization.jsonObject(with: Data(targetInitMsg.utf8)) as? [String: Any]
        XCTAssertEqual(targetInitJSON?["type"] as? String, "upload_status")
        XCTAssertEqual(targetInitJSON?["upload_id"] as? String, "target_file.bin")

        server.webSocketHub.updateUploadProgress(uploadId: "target_file.bin", progressData: [
            "status": "uploading",
            "progress": 50.0,
            "uploaded_size": 256,
            "total_size": 512
        ])

        let targetMsg = try await receiveText(targetWS)
        let targetJSON = try JSONSerialization.jsonObject(with: Data(targetMsg.utf8)) as? [String: Any]
        XCTAssertEqual(targetJSON?["type"] as? String, "upload_progress")
        XCTAssertEqual(targetJSON?["upload_id"] as? String, "target_file.bin")

        // Verify otherWS does NOT receive target_file.bin's upload_progress
        do {
            _ = try await receiveText(otherWS, timeoutSeconds: 0.25)
            XCTFail("otherWS should not receive progress for target_file.bin")
        } catch {
            // Expected timeout
        }

        upWS.cancel(with: .normalClosure, reason: nil)
        otherWS.cancel(with: .normalClosure, reason: nil)
        targetWS.cancel(with: .normalClosure, reason: nil)
    }

    // MARK: - 13. Deep Audit: Clipboard File Upload, Download & Direct Write

    func testClipboardFileUploadDownloadAndDirectWrite() async throws {
        // Direct POST /api/clipboard JSON write
        let (_, directResp) = try await postJSON("/api/clipboard", payload: ["data": "direct-clip-text"])
        XCTAssertEqual(directResp.statusCode, 200)

        // Multipart file upload to /api/clipboard/add
        let boundary = "ClipFileBoundary"
        let fileBytes = Data("clipboard-file-payload".utf8)
        var body = Data()
        body.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"note.txt\"\r\nContent-Type: text/plain\r\n\r\n".utf8))
        body.append(fileBytes)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        var req = URLRequest(url: httpURL("/api/clipboard/add"))
        req.httpMethod = "POST"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.httpBody = body
        let (addData, addResp) = try await URLSession.shared.data(for: req)
        XCTAssertEqual((addResp as! HTTPURLResponse).statusCode, 200)
        let addJSON = try JSONSerialization.jsonObject(with: addData) as? [String: Any]
        let fileId = try XCTUnwrap((addJSON?["item"] as? [String: Any])?["id"] as? Int)

        let (dlData, dlResp) = try await URLSession.shared.data(from: httpURL("/api/clipboard/get/\(fileId)?download=1"))
        XCTAssertEqual((dlResp as! HTTPURLResponse).statusCode, 200)
        XCTAssertEqual(dlData, fileBytes)
    }

    // MARK: - 14. Deep Audit: File Rename & Delete Events

    func testRenameAndDeleteBroadcastExactEvents() async throws {
        let ws = try await connectWS("/ws/file_events")
        try Data("seed".utf8).write(to: paths.uploadsDir.appendingPathComponent("alpha.txt"))

        let (_, renResp) = try await postForm("/api/files/rename", fields: ["filename": "alpha.txt", "new_name": "beta.txt"])
        XCTAssertEqual(renResp.statusCode, 200)
        let renMsg = try await receiveText(ws)
        let renJSON = try JSONSerialization.jsonObject(with: Data(renMsg.utf8)) as? [String: Any]
        XCTAssertEqual(renJSON?["action"] as? String, "rename")
        XCTAssertEqual(renJSON?["path"] as? String, "beta.txt")

        let (_, delResp) = try await postForm("/api/files/delete", fields: ["filename": "beta.txt"])
        XCTAssertEqual(delResp.statusCode, 200)
        let delMsg = try await receiveText(ws)
        let delJSON = try JSONSerialization.jsonObject(with: Data(delMsg.utf8)) as? [String: Any]
        XCTAssertEqual(delJSON?["action"] as? String, "delete")
        XCTAssertEqual(delJSON?["path"] as? String, "beta.txt")

        ws.cancel(with: .normalClosure, reason: nil)
    }
}
