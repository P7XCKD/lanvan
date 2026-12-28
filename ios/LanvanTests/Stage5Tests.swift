import XCTest
#if canImport(LanvanServerCore)
@testable import LanvanServerCore
#else
@testable import Lanvan
#endif

final class Stage5Tests: XCTestCase {
    private var tempRoot: URL!
    private var paths: StoragePaths!
    private var server: LanvanHTTPServer!
    private var port: Int = 0

    override func setUp() async throws {
        tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent("lanvan_stage5_\(UUID().uuidString)", isDirectory: true)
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

    func testPBKDF2KeyDerivationAndBytesRoundTrip() throws {
        let salt = try CryptoService.randomBytes(count: 16)
        let (k1, s1) = try CryptoService.deriveKey(password: "lanvan-secret", salt: salt)
        let (k2, _) = try CryptoService.deriveKey(password: "lanvan-secret", salt: s1)
        let (k3, _) = try CryptoService.deriveKey(password: "wrong-secret", salt: s1)

        XCTAssertEqual(k1.count, 32)
        XCTAssertEqual(k1, k2)
        XCTAssertNotEqual(k1, k3)

        let iv = try CryptoService.randomBytes(count: 16)
        let plain = Data("Lanvan AES-256-CBC payload 🚀".utf8)
        let cipher = try CryptoService.encryptData(plain, key: k1, iv: iv)
        XCTAssertNotEqual(cipher, plain)

        let decrypted = try CryptoService.decryptData(cipher, key: k1, iv: iv)
        XCTAssertEqual(decrypted, plain)
    }

    func testStreamingFileEncryptDecryptAndWrongPasswordRejection() throws {
        let src = tempRoot.appendingPathComponent("plain.bin")
        let enc = tempRoot.appendingPathComponent("plain.bin.enc")
        let dec = tempRoot.appendingPathComponent("plain.bin.dec")
        let bad = tempRoot.appendingPathComponent("plain.bin.bad")

        // 200 KB (> 3 * 64 KB streaming chunk size)
        var original = Data(count: 200_000)
        original.withUnsafeMutableBytes { buf in
            guard let ptr = buf.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            for i in 0..<200_000 {
                ptr[i] = UInt8((i * 17 + 3) & 0xFF)
            }
        }
        try original.write(to: src)

        try CryptoService.encryptFile(sourceURL: src, destinationURL: enc, password: "correct-horse-battery")
        try CryptoService.decryptFile(sourceURL: enc, destinationURL: dec, password: "correct-horse-battery")

        XCTAssertEqual(try Data(contentsOf: dec), original)

        do {
            try CryptoService.decryptFile(sourceURL: enc, destinationURL: bad, password: "wrong-password")
            // AES-256-CBC without a MAC has a ~1/256 chance of valid random PKCS7 padding on a wrong key;
            // if padding happens to match, the decrypted bytes must still never match the original plaintext.
            let badData = try Data(contentsOf: bad)
            XCTAssertNotEqual(badData, original)
        } catch {
            XCTAssertFalse(FileManager.default.fileExists(atPath: bad.path))
        }
    }

    func testAESConfigEndpointMatchesPythonContract() async throws {
        let url = URL(string: "http://127.0.0.1:\(port)/api/aes-config")!
        let (data, resp) = try await URLSession.shared.data(from: url)
        XCTAssertEqual((resp as? HTTPURLResponse)?.statusCode, 200)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        XCTAssertEqual(json?["ENABLED"] as? Bool, true)
        XCTAssertEqual(json?["MODE"] as? String, "AES-256-CBC")
        XCTAssertEqual(json?["KEY_SIZE"] as? Int, 32)
        XCTAssertEqual(json?["CHUNK_SIZE"] as? Int, 65536)
        XCTAssertEqual(json?["HTTPS_ONLY"] as? Bool, false)
    }

    func testQRCodePNGAndNetworkInfoMDNSSchema() async throws {
        let qrURL = URL(string: "http://127.0.0.1:\(port)/api/qr-code?text=http://192.168.1.52:5000&size=140")!
        let (qrData, qrResp) = try await URLSession.shared.data(from: qrURL)
        let httpQR = qrResp as? HTTPURLResponse
        XCTAssertEqual(httpQR?.statusCode, 200)
        XCTAssertEqual(httpQR?.value(forHTTPHeaderField: "Content-Type"), "image/png")
        XCTAssertEqual(qrData.prefix(4), Data([0x89, 0x50, 0x4E, 0x47])) // PNG signature

        let netURL = URL(string: "http://127.0.0.1:\(port)/api/network-info")!
        let (netData, netResp) = try await URLSession.shared.data(from: netURL)
        XCTAssertEqual((netResp as? HTTPURLResponse)?.statusCode, 200)
        let netJSON = try JSONSerialization.jsonObject(with: netData) as? [String: Any]
        let mdns = netJSON?["mdns"] as? [String: Any]
        XCTAssertNotNil(mdns?["status"] as? String)
        XCTAssertNotNil(mdns?["url"] as? String)
    }
}
