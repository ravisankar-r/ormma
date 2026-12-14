import Compression
import CryptoKit
import Darwin
import Foundation

/// Per-database at-rest encryption (AES-256-GCM), streaming compression (ZLIB), and keyed HMAC-SHA256
/// blind indexing for contentless FTS5 so zero plaintext document text exists in `index.sqlite` (PRIV-08, PERF-17).
public final class IndexCryptoStore: @unchecked Sendable {
    private let encryptionKey: SymmetricKey
    private let ftsHmacKey: SymmetricKey
    private let metadataHmacKey: SymmetricKey
    private let cacheLock = NSLock()
    private var blindTokenCache: [String: String] = [:]
    private static let hexUTF8: [UInt8] = Array("0123456789abcdef".utf8)
    /// True if this initializer generated a brand-new key file on disk (used by OrmmaDatabase to detect key loss on existing DBs).
    public let createdNewKeyFile: Bool

    private static let keyCanaryPlaintext = "ormma.key.canary.v1"
    private static let maxDecompressedBytes = 32 * 1024 * 1024 // 32 MB hard safety cap

    public init(databasePath: String, readOnly: Bool) throws {
        let masterKeyData: Data
        var didCreateNewKey = false

        if databasePath == ":memory:" {
            masterKeyData = Self.generateRandomKey()
            didCreateNewKey = true
        } else {
            let keyURL = Self.keyFileURL(for: databasePath)
            let fm = FileManager.default
            if fm.fileExists(atPath: keyURL.path) {
                let raw = try Data(contentsOf: keyURL)
                guard raw.count == 32 else {
                    throw OrmmaError.databaseOpenFailed("Corrupted encryption key at \(keyURL.lastPathComponent)")
                }
                masterKeyData = raw
            } else if readOnly {
                throw OrmmaError.databaseOpenFailed("Missing encryption key (\(keyURL.lastPathComponent)) for index database")
            } else {
                let generated = Self.generateRandomKey()
                let dir = keyURL.deletingLastPathComponent()
                try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

                // Atomic 0600 exclusive create (P0-3): never silently ignores failure and safely handles concurrent creation.
                let fd = Darwin.open(keyURL.path, O_WRONLY | O_CREAT | O_EXCL, S_IRUSR | S_IWUSR)
                if fd >= 0 {
                    defer { Darwin.close(fd) }
                    let written = generated.withUnsafeBytes { raw -> Int in
                        guard let base = raw.baseAddress else { return -1 }
                        return Darwin.write(fd, base, raw.count)
                    }
                    guard written == generated.count else {
                        unlink(keyURL.path)
                        throw OrmmaError.databaseOpenFailed("Failed to write encryption key file at \(keyURL.lastPathComponent)")
                    }
                    var mutableURL = keyURL
                    var values = URLResourceValues()
                    values.isExcludedFromBackup = true
                    try? mutableURL.setResourceValues(values)
                    masterKeyData = generated
                    didCreateNewKey = true
                } else if errno == EEXIST {
                    let raw = try Data(contentsOf: keyURL)
                    guard raw.count == 32 else {
                        throw OrmmaError.databaseOpenFailed("Corrupted encryption key at \(keyURL.lastPathComponent)")
                    }
                    masterKeyData = raw
                } else {
                    throw OrmmaError.databaseOpenFailed("Cannot create encryption key at \(keyURL.lastPathComponent): \(String(cString: strerror(errno)))")
                }
            }
        }

        self.createdNewKeyFile = didCreateNewKey

        // Derive independent subkeys for AES-GCM encryption and FTS5 blind-index HMAC using HKDF-SHA256.
        let rootKey = SymmetricKey(data: masterKeyData)
        self.encryptionKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: rootKey,
            info: Data("ormma.v3.aesgcm.content".utf8),
            outputByteCount: 32
        )
        self.ftsHmacKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: rootKey,
            info: Data("ormma.v3.hmac.fts5".utf8),
            outputByteCount: 32
        )
        self.metadataHmacKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: rootKey,
            info: Data("ormma.v4.hmac.metadata".utf8),
            outputByteCount: 32
        )
    }

    /// Computes a keyed HMAC-SHA256 hex digest for file content hashes or path uniqueness lookups (S4),
    /// preventing an attacker with a copy of `index.sqlite` from confirming known files by unkeyed SHA-256.
    public func keyedMetadataHash(_ input: String) -> String {
        let mac = HMAC<SHA256>.authenticationCode(for: Data(input.utf8), using: metadataHmacKey)
        var bytes = [UInt8]()
        bytes.reserveCapacity(64)
        for byte in mac {
            bytes.append(Self.hexUTF8[Int(byte >> 4)])
            bytes.append(Self.hexUTF8[Int(byte & 0x0F)])
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    public func keyedMetadataHash(_ data: Data) -> String {
        let mac = HMAC<SHA256>.authenticationCode(for: data, using: metadataHmacKey)
        var bytes = [UInt8]()
        bytes.reserveCapacity(64)
        for byte in mac {
            bytes.append(Self.hexUTF8[Int(byte >> 4)])
            bytes.append(Self.hexUTF8[Int(byte & 0x0F)])
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    public func clearBlindTokenCache() {
        cacheLock.lock()
        blindTokenCache.removeAll(keepingCapacity: false)
        cacheLock.unlock()
    }

    public static func keyFileURL(for databasePath: String) -> URL {
        let dbURL = URL(fileURLWithPath: databasePath)
        let dir = dbURL.deletingLastPathComponent()
        let name = ".\(dbURL.lastPathComponent).key"
        return dir.appendingPathComponent(name)
    }

    private static func generateRandomKey() -> Data {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status == errSecSuccess {
            return Data(bytes)
        }
        return Data(SymmetricKey(size: .bits256).withUnsafeBytes { Array($0) })
    }

    // MARK: - Key Verification Canary (P0-3)

    public func makeKeyCanary() throws -> String {
        let encrypted = try encryptText(Self.keyCanaryPlaintext, compress: false)
        return encrypted.base64EncodedString()
    }

    public func verifyKeyCanary(_ encoded: String) -> Bool {
        guard let blob = Data(base64Encoded: encoded),
              let plain = decryptText(blob) else {
            return false
        }
        return plain == Self.keyCanaryPlaintext
    }

    // MARK: - String & Compressed Blob Encryption (AES-256-GCM)

    /// Compresses (when beneficial) and encrypts a UTF-8 string using AES-256-GCM.
    /// Format: `[1-byte flag: 0=raw, 1=legacy-zlib, 2=len32+zlib][AES-GCM combined nonce(12)+ciphertext+tag(16)]`.
    public func encryptText(_ text: String, compress: Bool = false) throws -> Data {
        let plain = Data(text.utf8)
        let payload: Data
        let flag: UInt8
        if compress && plain.count > 128,
           let compressed = Self.zlibCompress(plain),
           compressed.count + 4 < plain.count {
            var framed = Data(capacity: 4 + compressed.count)
            var origLen = UInt32(clamping: plain.count).littleEndian
            withUnsafeBytes(of: &origLen) { framed.append(contentsOf: $0) }
            framed.append(compressed)
            payload = framed
            flag = 2
        } else {
            payload = plain
            flag = 0
        }
        let sealed = try AES.GCM.seal(payload, using: encryptionKey)
        guard let combined = sealed.combined else {
            throw OrmmaError.databaseQueryFailed("Encryption failed")
        }
        var out = Data(capacity: 1 + combined.count)
        out.append(flag)
        out.append(combined)
        return out
    }

    public func decryptText(_ blob: Data) -> String? {
        // Minimum valid AES-GCM blob for empty plaintext: 1 flag + 12 nonce + 0 ciphertext + 16 tag = 29 bytes (P2-3).
        guard blob.count >= 29 else { return nil }
        let flag = blob[blob.startIndex]
        let combined = blob.dropFirst()
        guard let box = try? AES.GCM.SealedBox(combined: combined),
              let decrypted = try? AES.GCM.open(box, using: encryptionKey) else {
            return nil
        }
        if flag == 2 {
            guard decrypted.count >= 4 else { return nil }
            let expectedLen = decrypted.prefix(4).withUnsafeBytes { ptr -> Int in
                Int(UInt32(littleEndian: ptr.loadUnaligned(as: UInt32.self)))
            }
            guard expectedLen >= 0 && expectedLen <= Self.maxDecompressedBytes else { return nil }
            guard let decompressed = Self.zlibDecompressStream(Data(decrypted.dropFirst(4)), expectedHint: expectedLen) else {
                return nil
            }
            return String(data: decompressed, encoding: .utf8)
        } else if flag == 1 {
            guard let decompressed = Self.zlibDecompressStream(decrypted, expectedHint: decrypted.count * 8) else {
                return nil
            }
            return String(data: decompressed, encoding: .utf8)
        }
        return String(data: decrypted, encoding: .utf8)
    }

    public func encryptOptionalText(_ text: String?) throws -> Data? {
        guard let text else { return nil }
        return try encryptText(text, compress: false)
    }

    // MARK: - Keyed HMAC-SHA256 Blind Indexing for Contentless FTS5 (Zero Plaintext Tokens)

    /// Maps a single normalized token (any language/script) into a deterministic ASCII blind-index token.
    /// Memoized in memory (F5) with a stack-style byte buffer to cut indexing HMAC overhead by ~5-8x.
    public func blindToken(for normalizedToken: String) -> String {
        cacheLock.lock()
        if let cached = blindTokenCache[normalizedToken] {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()

        let mac = HMAC<SHA256>.authenticationCode(for: Data(normalizedToken.utf8), using: ftsHmacKey)
        var bytes = [UInt8](repeating: 0, count: 13)
        bytes[0] = 0x6B // 'k'
        var idx = 1
        for byte in mac {
            bytes[idx] = Self.hexUTF8[Int(byte >> 4)]
            bytes[idx + 1] = Self.hexUTF8[Int(byte & 0x0F)]
            idx += 2
            if idx == 13 { break }
        }
        let token = String(decoding: bytes, as: UTF8.self)

        cacheLock.lock()
        if blindTokenCache.count >= 120_000 {
            blindTokenCache.removeAll(keepingCapacity: true)
        }
        blindTokenCache[normalizedToken] = token
        cacheLock.unlock()
        return token
    }

    /// Blind-indexed FTS5 scope tokens for in-index folder/kind filtering (P1-1).
    public func scopeToken(folderId: Int64) -> String {
        blindToken(for: "scope:folder:\(folderId)")
    }

    public func scopeToken(kind: SourceKind) -> String {
        blindToken(for: "scope:kind:\(kind.rawValue)")
    }

    public func scopeIndexString(folderId: Int64, kind: SourceKind) -> String {
        "\(scopeToken(folderId: folderId)) \(scopeToken(kind: kind))"
    }

    /// Converts free text (any language) into space-separated keyed blind tokens for contentless FTS5.
    /// Maps every inflected form of a word to a single canonical stemmed token so singular/plural/verb forms
    /// match symmetrically in both search and `fts5vocab` document-frequency counts.
    public func blindIndexString(for text: String) -> String {
        let tokens = TextTokenizer.allTokens(from: text)
        guard !tokens.isEmpty else { return "" }
        var out: [String] = []
        out.reserveCapacity(tokens.count)
        for token in tokens {
            let folded = Self.foldToken(token)
            guard !folded.isEmpty else { continue }
            let canonical = TextTokenizer.stem(folded)
            guard !canonical.isEmpty else { continue }
            out.append(blindToken(for: canonical))
        }
        return out.joined(separator: " ")
    }

    /// Generates keyed blind prefix and split-compound subword tokens (separate FTS5 `subword` column)
    /// so partial terms, hyphenated compounds, and minor PDF/OCR glitches match without polluting
    /// exact-stem `fts5vocab` frequencies or phrase positions.
    public func blindSubwordIndexString(for text: String) -> String {
        let tokens = TextTokenizer.allTokens(from: text)
        guard !tokens.isEmpty else { return "" }
        var seen = Set<String>()
        var out: [String] = []
        out.reserveCapacity(min(256, tokens.count))

        func addKey(_ rawKey: String) {
            if seen.insert(rawKey).inserted {
                out.append(blindToken(for: rawKey))
            }
        }

        for raw in tokens {
            let folded = Self.foldToken(raw)
            guard folded.count >= 5, !TextTokenizer.stopWords.contains(folded) else { continue }
            let chars = Array(folded)
            if chars.count >= 6 {
                addKey("pfx4:\(String(chars.prefix(4)))")
            }
            if chars.count >= 7 {
                addKey("pfx5:\(String(chars.prefix(5)))")
            }
            if raw.contains("-") || raw.contains("_") || raw.contains("/") {
                for part in raw.split(whereSeparator: { $0 == "-" || $0 == "_" || $0 == "/" }) {
                    let pf = Self.foldToken(String(part))
                    if pf.count >= 3 && !TextTokenizer.stopWords.contains(pf) {
                        addKey("part:\(TextTokenizer.stem(pf))")
                    }
                }
            }
            if out.count >= 320 { break }
        }
        return out.joined(separator: " ")
    }

    /// Blind subword query tokens corresponding to `blindSubwordIndexString(for:)`.
    public func blindSubwordQueryTokens(for rawTerm: String) -> [String] {
        let folded = Self.foldToken(rawTerm)
        guard folded.count >= 4, !TextTokenizer.stopWords.contains(folded) else { return [] }
        var out: [String] = []
        let chars = Array(folded)
        if chars.count >= 7 {
            out.append(blindToken(for: "pfx5:\(String(chars.prefix(5)))"))
        } else if chars.count >= 5 {
            out.append(blindToken(for: "pfx4:\(String(chars.prefix(4)))"))
        }
        if rawTerm.contains("-") || rawTerm.contains("_") || rawTerm.contains("/") {
            for part in rawTerm.split(whereSeparator: { $0 == "-" || $0 == "_" || $0 == "/" }) {
                let pf = Self.foldToken(String(part))
                if pf.count >= 3 && !TextTokenizer.stopWords.contains(pf) {
                    out.append(blindToken(for: "part:\(TextTokenizer.stem(pf))"))
                }
            }
        } else {
            out.append(blindToken(for: "part:\(TextTokenizer.stem(folded))"))
        }
        return out
    }

    public static func foldToken(_ raw: String) -> String {
        raw.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Streaming ZLIB Compression / Decompression (Zero 64x Cap Data Loss — P0-2)

    private static func zlibCompress(_ input: Data) -> Data? {
        guard !input.isEmpty else { return input }
        let dstCapacity = max(input.count + 64, 512)
        var dstBuffer = [UInt8](repeating: 0, count: dstCapacity)
        let compressedSize = input.withUnsafeBytes { srcPtr -> Int in
            guard let base = srcPtr.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return compression_encode_buffer(&dstBuffer, dstCapacity, base, input.count, nil, COMPRESSION_ZLIB)
        }
        guard compressedSize > 0 else { return nil }
        return Data(dstBuffer.prefix(compressedSize))
    }

    /// Streaming ZLIB decompressor handling arbitrary compression ratios (100x, 1000x+) up to `maxDecompressedBytes`.
    private static func zlibDecompressStream(_ input: Data, expectedHint: Int) -> Data? {
        guard !input.isEmpty else { return Data() }
        var stream = compression_stream(
            dst_ptr: UnsafeMutablePointer<UInt8>.allocate(capacity: 1),
            dst_size: 0,
            src_ptr: UnsafePointer<UInt8>(bitPattern: 1)!,
            src_size: 0,
            state: nil
        )
        stream.dst_ptr.deallocate()

        let initStatus = compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB)
        guard initStatus == COMPRESSION_STATUS_OK else { return nil }
        defer { compression_stream_destroy(&stream) }

        let chunkSize = 65_536
        var chunkBuf = [UInt8](repeating: 0, count: chunkSize)
        var output = Data()
        output.reserveCapacity(min(max(expectedHint, 4096), Self.maxDecompressedBytes))

        return input.withUnsafeBytes { rawSrc -> Data? in
            guard let srcBase = rawSrc.bindMemory(to: UInt8.self).baseAddress else { return nil }
            stream.src_ptr = srcBase
            stream.src_size = rawSrc.count

            while true {
                let status: compression_status = chunkBuf.withUnsafeMutableBufferPointer { dstBuf in
                    stream.dst_ptr = dstBuf.baseAddress!
                    stream.dst_size = chunkSize
                    return compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                }
                let produced = chunkSize - stream.dst_size
                if produced > 0 {
                    if output.count + produced > Self.maxDecompressedBytes {
                        return nil
                    }
                    output.append(contentsOf: chunkBuf.prefix(produced))
                }
                if status == COMPRESSION_STATUS_END {
                    return output
                } else if status == COMPRESSION_STATUS_OK {
                    if produced == 0 && stream.src_size == 0 {
                        return nil
                    }
                    continue
                } else {
                    return nil
                }
            }
        }
    }
}
