import Foundation
import CommonCrypto

public enum CryptoServiceError: Error, LocalizedError {
    case randomGenerationFailed
    case keyDerivationFailed(OSStatus)
    case invalidKeyOrIV
    case cipherFailed(CCCryptorStatus)
    case invalidEncryptedFormat
    case ioFailed(String)

    public var errorDescription: String? {
        switch self {
        case .randomGenerationFailed: return "Failed to generate cryptographically secure random bytes"
        case .keyDerivationFailed(let status): return "PBKDF2 key derivation failed (\(status))"
        case .invalidKeyOrIV: return "AES-256-CBC requires a 32-byte key and 16-byte IV"
        case .cipherFailed(let status): return "AES cipher operation failed (\(status))"
        case .invalidEncryptedFormat: return "Invalid or corrupted encrypted file header"
        case .ioFailed(let msg): return "Crypto file I/O failed: \(msg)"
        }
    }
}

/// Native CommonCrypto AES-256-CBC + PBKDF2-HMAC-SHA256 service matching `app/core/aes_utils.py`.
public enum CryptoService {
    public static let algorithm = "AES-256-CBC"
    public static let keySize = 32
    public static let ivSize = 16
    public static let saltSize = 16
    public static let pbkdf2Iterations: UInt32 = 100_000
    public static let streamChunkSize = 64 * 1024

    // Magic header for self-contained encrypted files: "LVENC1" (6 bytes) + 16-byte salt + 16-byte IV
    private static let magicHeader = Data("LVENC1".utf8)

    public static func randomBytes(count: Int) throws -> Data {
        var bytes = Data(count: count)
        let status = bytes.withUnsafeMutableBytes { buf -> Int32 in
            guard let ptr = buf.baseAddress else { return errSecParam }
            return SecRandomCopyBytes(kSecRandomDefault, count, ptr)
        }
        guard status == errSecSuccess else {
            throw CryptoServiceError.randomGenerationFailed
        }
        return bytes
    }

    /// Derives a 32-byte AES-256 key from `password` and 16-byte `salt` using PBKDF2-HMAC-SHA256 (100,000 iterations).
    public static func deriveKey(password: String, salt: Data? = nil) throws -> (key: Data, salt: Data) {
        let actualSalt = try salt ?? randomBytes(count: saltSize)
        var derived = Data(count: keySize)
        let passwordData = Data(password.utf8)

        let status = derived.withUnsafeMutableBytes { derivedBuf in
            actualSalt.withUnsafeBytes { saltBuf in
                passwordData.withUnsafeBytes { passBuf in
                    CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        passBuf.bindMemory(to: Int8.self).baseAddress,
                        passwordData.count,
                        saltBuf.bindMemory(to: UInt8.self).baseAddress,
                        actualSalt.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256),
                        pbkdf2Iterations,
                        derivedBuf.bindMemory(to: UInt8.self).baseAddress,
                        keySize
                    )
                }
            }
        }

        guard status == kCCSuccess else {
            throw CryptoServiceError.keyDerivationFailed(status)
        }
        return (derived, actualSalt)
    }

    public static func encryptData(_ data: Data, key: Data, iv: Data) throws -> Data {
        try cryptData(data, key: key, iv: iv, operation: CCOperation(kCCEncrypt))
    }

    public static func decryptData(_ data: Data, key: Data, iv: Data) throws -> Data {
        try cryptData(data, key: key, iv: iv, operation: CCOperation(kCCDecrypt))
    }

    private static func cryptData(_ data: Data, key: Data, iv: Data, operation: CCOperation) throws -> Data {
        guard key.count == keySize, iv.count == ivSize else {
            throw CryptoServiceError.invalidKeyOrIV
        }

        let outCapacity = data.count + kCCBlockSizeAES128
        var outData = Data(count: outCapacity)
        var outLength: size_t = 0

        let status = outData.withUnsafeMutableBytes { outBuf in
            data.withUnsafeBytes { inBuf in
                key.withUnsafeBytes { keyBuf in
                    iv.withUnsafeBytes { ivBuf in
                        CCCrypt(
                            operation,
                            CCAlgorithm(kCCAlgorithmAES),
                            CCOptions(kCCOptionPKCS7Padding),
                            keyBuf.baseAddress, key.count,
                            ivBuf.baseAddress,
                            inBuf.baseAddress, data.count,
                            outBuf.baseAddress, outCapacity,
                            &outLength
                        )
                    }
                }
            }
        }

        guard status == kCCSuccess else {
            throw CryptoServiceError.cipherFailed(status)
        }
        outData.count = outLength
        return outData
    }

    /// Streams `sourceURL` to `destinationURL` using AES-256-CBC in 64 KB chunks (bounded memory).
    public static func encryptFile(sourceURL: URL, destinationURL: URL, password: String) throws {
        let (key, salt) = try deriveKey(password: password)
        let iv = try randomBytes(count: ivSize)

        let fm = FileManager.default
        if fm.fileExists(atPath: destinationURL.path) {
            try fm.removeItem(at: destinationURL)
        }
        fm.createFile(atPath: destinationURL.path, contents: nil)

        let inHandle = try FileHandle(forReadingFrom: sourceURL)
        let outHandle = try FileHandle(forWritingTo: destinationURL)
        defer {
            try? inHandle.close()
            try? outHandle.close()
        }

        try outHandle.write(contentsOf: magicHeader)
        try outHandle.write(contentsOf: salt)
        try outHandle.write(contentsOf: iv)

        try streamCrypt(
            inHandle: inHandle,
            outHandle: outHandle,
            key: key,
            iv: iv,
            operation: CCOperation(kCCEncrypt)
        )
    }

    /// Streams and decrypts a file created by `encryptFile(sourceURL:destinationURL:password:)`.
    public static func decryptFile(sourceURL: URL, destinationURL: URL, password: String) throws {
        let fm = FileManager.default
        let inHandle = try FileHandle(forReadingFrom: sourceURL)
        defer { try? inHandle.close() }

        let headerSize = magicHeader.count + saltSize + ivSize
        guard let header = try inHandle.read(upToCount: headerSize), header.count == headerSize else {
            throw CryptoServiceError.invalidEncryptedFormat
        }
        guard header.prefix(magicHeader.count) == magicHeader else {
            throw CryptoServiceError.invalidEncryptedFormat
        }

        let saltStart = magicHeader.count
        let ivStart = saltStart + saltSize
        let salt = Data(header[saltStart..<ivStart])
        let iv = Data(header[ivStart..<headerSize])
        let (key, _) = try deriveKey(password: password, salt: salt)

        if fm.fileExists(atPath: destinationURL.path) {
            try fm.removeItem(at: destinationURL)
        }
        fm.createFile(atPath: destinationURL.path, contents: nil)
        let outHandle = try FileHandle(forWritingTo: destinationURL)
        defer { try? outHandle.close() }

        do {
            try streamCrypt(
                inHandle: inHandle,
                outHandle: outHandle,
                key: key,
                iv: iv,
                operation: CCOperation(kCCDecrypt)
            )
        } catch {
            try? outHandle.close()
            try? fm.removeItem(at: destinationURL)
            throw error
        }
    }

    private static func streamCrypt(
        inHandle: FileHandle,
        outHandle: FileHandle,
        key: Data,
        iv: Data,
        operation: CCOperation
    ) throws {
        var cryptor: CCCryptorRef?
        let createStatus = key.withUnsafeBytes { keyBuf in
            iv.withUnsafeBytes { ivBuf in
                CCCryptorCreate(
                    operation,
                    CCAlgorithm(kCCAlgorithmAES),
                    CCOptions(kCCOptionPKCS7Padding),
                    keyBuf.baseAddress, key.count,
                    ivBuf.baseAddress,
                    &cryptor
                )
            }
        }
        guard createStatus == kCCSuccess, let cryptorRef = cryptor else {
            throw CryptoServiceError.cipherFailed(createStatus)
        }
        defer { CCCryptorRelease(cryptorRef) }

        var outBuffer = Data(count: streamChunkSize + kCCBlockSizeAES128)
        var keepReading = true
        while keepReading {
            try autoreleasepool {
                guard let chunk = try inHandle.read(upToCount: streamChunkSize), !chunk.isEmpty else {
                    keepReading = false
                    return
                }
                let maxOut = CCCryptorGetOutputLength(cryptorRef, chunk.count, false)
                if outBuffer.count < maxOut {
                    outBuffer.count = maxOut
                }
                var moved: size_t = 0
                let updateStatus = outBuffer.withUnsafeMutableBytes { outBuf in
                    chunk.withUnsafeBytes { inBuf in
                        CCCryptorUpdate(
                            cryptorRef,
                            inBuf.baseAddress, chunk.count,
                            outBuf.baseAddress, outBuf.count,
                            &moved
                        )
                    }
                }
                guard updateStatus == kCCSuccess else {
                    throw CryptoServiceError.cipherFailed(updateStatus)
                }
                if moved > 0 {
                    try outHandle.write(contentsOf: outBuffer.prefix(moved))
                }
            }
        }

        let finalMax = CCCryptorGetOutputLength(cryptorRef, 0, true)
        if outBuffer.count < finalMax {
            outBuffer.count = finalMax
        }
        var finalMoved: size_t = 0
        let finalStatus = outBuffer.withUnsafeMutableBytes { outBuf in
            CCCryptorFinal(cryptorRef, outBuf.baseAddress, outBuf.count, &finalMoved)
        }
        guard finalStatus == kCCSuccess else {
            throw CryptoServiceError.cipherFailed(finalStatus)
        }
        if finalMoved > 0 {
            try outHandle.write(contentsOf: outBuffer.prefix(finalMoved))
        }
    }
}
