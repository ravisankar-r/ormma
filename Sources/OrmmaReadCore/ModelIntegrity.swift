import CryptoKit
import Foundation

/// SHA-256 manifest for the Core ML model files, read from `manifest.json` next to the models.
///
/// The hashes are data, not source code. `scripts/export-models.sh` writes them, `scripts/fetch-models.sh`
/// and `scripts/build-app.sh` check them, and the app checks its bundled copy at run time.
public struct BundledModelIntegrity: Sendable, Equatable {
    /// Relative path inside the models directory -> lowercase hex SHA-256.
    public let expectedFileSHA256: [String: String]
    /// First 16 hex characters of SHA-256 over the sorted `path:hash` lines. Part of the embedding model id,
    /// so changing a model file makes existing indexes re-embed.
    public let bundleDigestShort: String

    public static let manifestFilename = "manifest.json"
    /// Shown when no manifest could be read.
    public static let missingDigest = "no-manifest"

    public init(expectedFileSHA256: [String: String]) {
        self.expectedFileSHA256 = expectedFileSHA256
        let lines = expectedFileSHA256.sorted { $0.key < $1.key }.map { "\($0.key):\($0.value)" }
        let digest = SHA256.hash(data: Data(lines.joined(separator: "\n").utf8))
        self.bundleDigestShort = String(digest.map { String(format: "%02x", $0) }.joined().prefix(16))
    }

    /// Reads `<dir>/manifest.json`. Returns nil when the file is missing, is not JSON, or has no `files` table.
    public static func load(from dir: URL) -> BundledModelIntegrity? {
        let url = dir.appendingPathComponent(manifestFilename)
        guard let data = try? Data(contentsOf: url),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let files = object["files"] as? [String: String], !files.isEmpty else { return nil }
        for (path, hex) in files {
            // Refuse path tricks and malformed digests: a manifest must only describe files inside its directory.
            guard !path.hasPrefix("/"), !path.split(separator: "/").contains(".."),
                  hex.count == 64, hex.allSatisfy({ $0.isHexDigit && !$0.isUppercase }) else { return nil }
        }
        return BundledModelIntegrity(expectedFileSHA256: files)
    }

    private static let cacheLock = NSLock()
    nonisolated(unsafe) private static var cache: [String: BundledModelIntegrity?] = [:]

    /// Manifest for the models directory the app or tool actually loads from. Cached per directory.
    public static func current() -> BundledModelIntegrity? {
        guard let dir = CoreMLModelLocator.modelsDirectory() else { return nil }
        cacheLock.lock()
        defer { cacheLock.unlock() }
        if let hit = cache[dir.path] { return hit }
        let loaded = load(from: dir)
        cache[dir.path] = .some(loaded)
        return loaded
    }

    /// Digest used in model identifiers. See `bundleDigestShort`.
    public static var currentDigestShort: String {
        current()?.bundleDigestShort ?? missingDigest
    }
}
