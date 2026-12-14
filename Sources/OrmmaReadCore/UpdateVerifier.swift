import CryptoKit
import Foundation

/// Signed update manifest published at `https://ormma.app/version.json`.
/// Verified strictly offline against an Ed25519 update-signing public key separate from the license key.
public struct SignedUpdateManifest: Codable, Equatable, Sendable {
    public let version: String
    public let downloadURL: String
    public let sha256: String
    public let notes: String
    public let signature: String

    public init(version: String, downloadURL: String, sha256: String, notes: String, signature: String) {
        self.version = version
        self.downloadURL = downloadURL
        self.sha256 = sha256
        self.notes = notes
        self.signature = signature
    }

    /// Canonical signing payload covering every security-relevant field of the update manifest.
    public var canonicalSigningPayload: Data {
        Data("ORMMA-UPDATE-V1|\(version)|\(downloadURL)|\(sha256.lowercased())|\(notes)".utf8)
    }
}

public enum UpdateVerificationError: Error, LocalizedError, Equatable, Sendable {
    case malformedManifest
    case invalidPublicKey
    case invalidSignature
    case disallowedDownloadURL(String)
    case invalidChecksum

    public var errorDescription: String? {
        switch self {
        case .malformedManifest:
            return "The update manifest from ormma.app could not be parsed."
        case .invalidPublicKey:
            return "Update verification key is invalid."
        case .invalidSignature:
            return "Update manifest signature failed Ed25519 verification and was rejected."
        case .disallowedDownloadURL(let url):
            return "Update download link (\(url)) does not point to https://ormma.app/ and was rejected."
        case .invalidChecksum:
            return "Update manifest is missing a valid SHA-256 checksum."
        }
    }
}

/// Verifies Ed25519-signed `version.json` manifests and enforces `https://ormma.app/` origin restriction.
public enum UpdateVerifier {
    /// Separate Ed25519 update-signing public key (distinct from the license-signing key).
    /// Release builds MUST inject `OrmmaUpdatePublicKey` via Info.plist; dev fallback is DEBUG-only (S3).
    #if DEBUG
    public static let fallbackPublicKeyBase64 = "a5nQ2H4lB2hJ9hK9V9nE2H4vK6jF0qR7bT8wM5xP3zA="
    #endif

    public static var configuredPublicKeyBase64: String {
        if let infoVal = Bundle.main.infoDictionary?["OrmmaUpdatePublicKey"] as? String {
            let trimmed = infoVal.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && !trimmed.contains("REPLACE_WITH") && !trimmed.contains("DEV_PLACEHOLDER") {
                return trimmed
            }
        }
        #if DEBUG
        return fallbackPublicKeyBase64
        #else
        return ""
        #endif
    }

    public static func isAllowedDownloadURL(_ raw: String) -> Bool {
        guard let comps = URLComponents(string: raw),
              comps.scheme?.lowercased() == "https",
              comps.host?.lowercased() == "ormma.app",
              comps.user == nil,
              comps.password == nil,
              comps.port == nil,
              comps.path.hasPrefix("/") else {
            return false
        }
        return true
    }

    public static func isValidSHA256(_ hex: String) -> Bool {
        hex.count == 64 && hex.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) || ("A"..."F").contains($0) }
    }

    /// Decodes and verifies a signed update manifest JSON blob.
    public static func verify(
        manifestData: Data,
        publicKeyBase64: String = configuredPublicKeyBase64
    ) throws -> SignedUpdateManifest {
        guard let pubBytes = Data(base64Encoded: publicKeyBase64),
              let pubKey = try? Curve25519.Signing.PublicKey(rawRepresentation: pubBytes) else {
            throw UpdateVerificationError.invalidPublicKey
        }
        return try verify(manifestData: manifestData, publicKey: pubKey)
    }

    public static func verify(
        manifestData: Data,
        publicKey: Curve25519.Signing.PublicKey
    ) throws -> SignedUpdateManifest {
        guard let manifest = try? JSONDecoder().decode(SignedUpdateManifest.self, from: manifestData),
              !manifest.version.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw UpdateVerificationError.malformedManifest
        }
        guard isAllowedDownloadURL(manifest.downloadURL) else {
            throw UpdateVerificationError.disallowedDownloadURL(manifest.downloadURL)
        }
        guard isValidSHA256(manifest.sha256) else {
            throw UpdateVerificationError.invalidChecksum
        }
        guard let sigData = Data(base64Encoded: manifest.signature),
              sigData.count == 64,
              publicKey.isValidSignature(sigData, for: manifest.canonicalSigningPayload) else {
            throw UpdateVerificationError.invalidSignature
        }
        return manifest
    }

    #if DEBUG
    public static func sign(
        version: String,
        downloadURL: String,
        sha256: String,
        notes: String,
        privateKey: Curve25519.Signing.PrivateKey
    ) throws -> SignedUpdateManifest {
        let unsigned = SignedUpdateManifest(version: version, downloadURL: downloadURL, sha256: sha256, notes: notes, signature: "")
        let sig = try privateKey.signature(for: unsigned.canonicalSigningPayload)
        return SignedUpdateManifest(
            version: version,
            downloadURL: downloadURL,
            sha256: sha256.lowercased(),
            notes: notes,
            signature: sig.base64EncodedString()
        )
    }
    #endif
}
