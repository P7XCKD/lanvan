import XCTest
import NIOHTTP1
@testable import LanvanServerCore

final class HTTPServerStage1Tests: XCTestCase {
    private func repoAppURL(_ subdir: String) -> URL {
        // Resolves <repo>/app/<subdir> relative to ios/LanvanTests/HTTPServerStage1Tests.swift
        let testFile = URL(fileURLWithPath: #filePath)
        let repoRoot = testFile
            .deletingLastPathComponent() // LanvanTests
            .deletingLastPathComponent() // ios
            .deletingLastPathComponent() // repo root
        return repoRoot.appendingPathComponent("app").appendingPathComponent(subdir, isDirectory: true)
    }

    func testTemplateRendererRendersIndexAndClipboardWithoutRawJinjaTags() throws {
        let templatesDir = repoAppURL("templates")
        let renderer = TemplateRenderer(templatesDir: templatesDir, cacheVersion: "testver")

        let indexHTML = try renderer.render(
            templateName: "index.html",
            context: .init(defaultView: "file", showClipboardOnly: false)
        )
        XCTAssertTrue(indexHTML.contains("/static/css/lanvan.css?v=testver"))
        XCTAssertTrue(indexHTML.contains("window.LanvanConfig.showClipboardOnly = false;"))
        XCTAssertTrue(indexHTML.contains("window.LanvanConfig.defaultView = \"file\";"))
        XCTAssertFalse(indexHTML.contains("{{"))
        XCTAssertFalse(indexHTML.contains("{%"))

        let clipboardHTML = try renderer.render(
            templateName: "clipboard.html",
            context: .init(defaultView: "clipboard", showClipboardOnly: true)
        )
        XCTAssertTrue(clipboardHTML.contains("/static/css/clipboard.css?v=testver"))
        XCTAssertFalse(clipboardHTML.contains("{{"))
        XCTAssertFalse(clipboardHTML.contains("{%"))
    }

    func testServerStartStopAndAPICompatibility() async throws {
        let tempData = FileManager.default.temporaryDirectory.appendingPathComponent("lanvan_ios_test_\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempData) }

        let paths = StoragePaths(
            dataRoot: tempData,
            staticDir: repoAppURL("static"),
            templatesDir: repoAppURL("templates")
        )
        let server = LanvanHTTPServer(storagePaths: paths)

        try await server.start(port: 0, enableBonjour: false)
        XCTAssertEqual(server.lifecycleState, .running)
        let port = server.boundPort
        XCTAssertGreaterThan(port, 0)

        // 1. GET /
        let (homeData, homeResp) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)/")!)
        XCTAssertEqual((homeResp as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertTrue(String(decoding: homeData, as: UTF8.self).contains("Lanvan"))

        // 2. GET /static/css/lanvan.css
        let (cssData, cssResp) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)/static/css/lanvan.css")!)
        XCTAssertEqual((cssResp as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertGreaterThan(cssData.count, 100)

        // 3. Path traversal rejection
        let (_, travResp) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)/static/../main.py")!)
        let travCode = (travResp as? HTTPURLResponse)?.statusCode ?? 0
        XCTAssertTrue(travCode == 403 || travCode == 404)

        // 4. GET /api/server-status contract
        let (statusData, statusResp) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)/api/server-status")!)
        XCTAssertEqual((statusResp as? HTTPURLResponse)?.statusCode, 200)
        let statusJSON = try JSONSerialization.jsonObject(with: statusData) as? [String: Any]
        XCTAssertEqual(statusJSON?["status"] as? String, "online")
        XCTAssertEqual(statusJSON?["shutdown"] as? Bool, false)
        XCTAssertEqual(statusJSON?["server_lifecycle"] as? String, "RUNNING")
        XCTAssertNotNil(statusJSON?["server_info"] as? [String: Any])
        XCTAssertNotNil(statusJSON?["ios_optimizations"] as? [String: Any])

        // 5. GET /api/platform-status contract
        let (platData, platResp) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)/api/platform-status")!)
        XCTAssertEqual((platResp as? HTTPURLResponse)?.statusCode, 200)
        let platJSON = try JSONSerialization.jsonObject(with: platData) as? [String: Any]
        XCTAssertEqual(platJSON?["status"] as? String, "success")
        let platInfo = platJSON?["platform_info"] as? [String: Any]
        XCTAssertEqual(platInfo?["platform"] as? String, "ios")

        // 6. GET /api/network-info & /api/system/network-info contract
        for path in ["/api/network-info", "/api/system/network-info"] {
            let (netData, netResp) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)\(path)")!)
            XCTAssertEqual((netResp as? HTTPURLResponse)?.statusCode, 200)
            let netJSON = try JSONSerialization.jsonObject(with: netData) as? [String: Any]
            XCTAssertEqual(netJSON?["status"] as? String, "success")
            XCTAssertEqual(netJSON?["protocol"] as? String, "http")
            XCTAssertEqual(netJSON?["port"] as? Int, port)
            XCTAssertEqual(netJSON?["server_status"] as? String, "RUNNING")
            XCTAssertNotNil(netJSON?["mdns"] as? [String: Any])
        }

        // 7. GET /ios-check contract
        let (iosData, iosResp) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)/ios-check")!)
        XCTAssertEqual((iosResp as? HTTPURLResponse)?.statusCode, 200)
        let iosJSON = try JSONSerialization.jsonObject(with: iosData) as? [String: Any]
        XCTAssertNotNil(iosJSON?["is_ios"])
        XCTAssertNotNil(iosJSON?["suggestions"] as? [[String: Any]])

        // 8. Port conflict handling
        let secondServer = LanvanHTTPServer(storagePaths: paths)
        do {
            try await secondServer.start(port: port, enableBonjour: false)
            XCTFail("Expected portInUse error")
        } catch let err as LanvanServerError {
            if case .portInUse(let p) = err {
                XCTAssertEqual(p, port)
            } else {
                XCTFail("Unexpected LanvanServerError: \(err)")
            }
        }

        await server.stop()
        XCTAssertEqual(server.lifecycleState, .stopped)
    }
}
