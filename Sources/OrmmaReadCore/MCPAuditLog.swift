import Darwin
import Foundation

/// Append-only local audit log (`mcp-audit.jsonl`, mode 0600, excluded from backups)
/// recording every MCP tool call made by external AI assistants (P-1, P1-2).
/// Each entry is AES-256-GCM encrypted with the local index key (`ENC1:<base64>`) so queries
/// and filenames never sit on disk in plaintext. Uses POSIX `O_APPEND` writes for multi-process
/// atomicity, `fcntl`-guarded 5 MB rotation, and bounded 256 KB tail reads.
public struct MCPAuditLog: Sendable {
    public let logURL: URL
    private let databasePath: String
    private let crypto: IndexCryptoStore?
    private static let encryptedLinePrefix = "ENC1:"
    private static let maxLogBytes: off_t = 5 * 1024 * 1024
    private static let maxTailReadBytes: UInt64 = 256 * 1024

    public init(databasePath: String) {
        self.databasePath = databasePath
        if databasePath == ":memory:" {
            self.logURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("ormma-mcp-audit-\(ProcessInfo.processInfo.processIdentifier).jsonl")
            self.crypto = try? IndexCryptoStore(databasePath: ":memory:", readOnly: false)
        } else {
            let dir = URL(fileURLWithPath: databasePath).deletingLastPathComponent()
            self.logURL = dir.appendingPathComponent("mcp-audit.jsonl")
            self.crypto = (try? IndexCryptoStore(databasePath: databasePath, readOnly: true))
                ?? (try? IndexCryptoStore(databasePath: databasePath, readOnly: false))
        }
    }

    public func append(_ entry: MCPAccessLogEntry) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let jsonData = try? encoder.encode(entry),
              let jsonString = String(data: jsonData, encoding: .utf8) else { return }

        let activeCrypto = crypto ?? (try? IndexCryptoStore(databasePath: databasePath, readOnly: true))
        // S6: Never fall back to plaintext JSON on disk if encryption key cannot be opened.
        guard let activeCrypto,
              let encryptedBlob = try? activeCrypto.encryptText(jsonString, compress: false) else {
            return
        }
        var lineData = Data((Self.encryptedLinePrefix + encryptedBlob.base64EncodedString()).utf8)
        lineData.append(0x0A) // '\n'

        let fm = FileManager.default
        let dir = logURL.deletingLastPathComponent()
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

        let path = logURL.path
        let existed = fm.fileExists(atPath: path)
        let fd = Darwin.open(path, O_WRONLY | O_CREAT | O_APPEND, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { return }
        defer { Darwin.close(fd) }

        lineData.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var written = 0
            while written < rawBuf.count {
                let n = Darwin.write(fd, base.advanced(by: written), rawBuf.count - written)
                if n <= 0 { break }
                written += n
            }
        }

        if !existed {
            _ = Darwin.fchmod(fd, S_IRUSR | S_IWUSR)
            var url = logURL
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? url.setResourceValues(values)
        }

        // Rotate under non-blocking POSIX write lock if log exceeds 5 MB so it never grows unbounded.
        var st = stat()
        if Darwin.fstat(fd, &st) == 0, st.st_size > Self.maxLogBytes {
            var lock = Darwin.flock(l_start: 0, l_len: 0, l_pid: 0, l_type: Int16(F_WRLCK), l_whence: Int16(SEEK_SET))
            if Darwin.fcntl(fd, F_SETLK, &lock) == 0 {
                defer {
                    lock.l_type = Int16(F_UNLCK)
                    _ = Darwin.fcntl(fd, F_SETLK, &lock)
                }
                let backupPath = path + ".1"
                _ = Darwin.rename(path, backupPath)
            }
        }
    }

    public func readRecent(limit: Int = 100) -> [MCPAccessLogEntry] {
        guard limit > 0, let handle = try? FileHandle(forReadingFrom: logURL) else {
            return []
        }
        defer { try? handle.close() }

        let fileSize: UInt64
        do {
            fileSize = try handle.seekToEnd()
        } catch {
            return []
        }
        guard fileSize > 0 else { return [] }

        let startOffset: UInt64 = fileSize > Self.maxTailReadBytes ? (fileSize - Self.maxTailReadBytes) : 0
        do {
            try handle.seek(toOffset: startOffset)
        } catch {
            return []
        }

        let data = handle.readDataToEndOfFile()
        guard let content = String(data: data, encoding: .utf8) else {
            return []
        }

        var rawLines = content.split(separator: "\n", omittingEmptySubsequences: true)
        if startOffset > 0 && !rawLines.isEmpty {
            // Drop potentially truncated leading partial line when tail-seeking into the middle of the file.
            rawLines.removeFirst()
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let activeCrypto = crypto ?? (try? IndexCryptoStore(databasePath: databasePath, readOnly: true))

        var entries: [MCPAccessLogEntry] = []
        entries.reserveCapacity(min(limit, rawLines.count))
        for rawLine in rawLines.suffix(limit).reversed() {
            let lineStr = String(rawLine)
            let jsonData: Data?
            if lineStr.hasPrefix(Self.encryptedLinePrefix) {
                let b64 = String(lineStr.dropFirst(Self.encryptedLinePrefix.count))
                if let blob = Data(base64Encoded: b64),
                   let plain = activeCrypto?.decryptText(blob) {
                    jsonData = plain.data(using: .utf8)
                } else {
                    jsonData = nil
                }
            } else {
                // Backwards-compatible decoding for any legacy plaintext JSONL lines
                jsonData = lineStr.data(using: .utf8)
            }
            if let d = jsonData,
               let entry = try? decoder.decode(MCPAccessLogEntry.self, from: d) {
                entries.append(entry)
            }
        }
        return entries
    }

    public func clear() {
        try? FileManager.default.removeItem(at: logURL)
        try? FileManager.default.removeItem(atPath: logURL.path + ".1")
    }
}
