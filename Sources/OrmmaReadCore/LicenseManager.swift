import CryptoKit
import Foundation

public struct LicensePayload: Codable, Equatable, Hashable, Sendable {
    public let name: String
    public let buyerId: String
    public let email: String
    public let edition: String
    public let issuedAt: String

    public var displayIdentifier: String {
        if !buyerId.isEmpty { return buyerId }
        return email
    }

    public var displayNameOrFallback: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        if !buyerId.isEmpty { return buyerId }
        return "Licensed User"
    }

    public init(name: String, buyerId: String = "", email: String = "", edition: String = "Personal", issuedAt: String) {
        self.name = name
        self.buyerId = buyerId
        self.email = email
        self.edition = edition
        self.issuedAt = issuedAt
    }

    private enum CodingKeys: String, CodingKey {
        case name, buyerId, email, edition, issuedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.name = try c.decode(String.self, forKey: .name)
        self.buyerId = try c.decodeIfPresent(String.self, forKey: .buyerId) ?? ""
        self.email = try c.decodeIfPresent(String.self, forKey: .email) ?? ""
        self.edition = try c.decodeIfPresent(String.self, forKey: .edition) ?? "Personal"
        self.issuedAt = try c.decode(String.self, forKey: .issuedAt)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(name, forKey: .name)
        if !buyerId.isEmpty { try c.encode(buyerId, forKey: .buyerId) }
        if !email.isEmpty { try c.encode(email, forKey: .email) }
        try c.encode(edition, forKey: .edition)
        try c.encode(issuedAt, forKey: .issuedAt)
    }
}

public enum LicenseState: Equatable, Sendable {
    case trial(documentLimit: Int)
    case licensed(payload: LicensePayload, fingerprint: String)

    public var isLicensed: Bool {
        if case .licensed = self { return true }
        return false
    }

    public var maxDocumentsLimit: Int? {
        switch self {
        case .trial(let limit): return limit
        case .licensed: return nil
        }
    }
}

/// Offline Ed25519 perpetual license verification using Apple CryptoKit.
/// Format: `ORMMA1-<base64url(JSON payload)>.<base64url(64-byte Ed25519 signature)>`
/// Only the 32-byte public key ships inside the app binary; no private key or license server exists on-device.
public enum LicenseManager {
    public static let trialDocumentLimit = 250
    public static let purchaseURL = URL(string: "https://ormma.app/buy")!

    /// Fallback development public key is DEBUG-only; release builds MUST inject `OrmmaLicensePublicKey` via Info.plist (S3).
    #if DEBUG
    public static let defaultPublicKeyBase64 = "4+UJJFIGPzkVouE7Tsr0lhVR9Seoyz51981Eeip4/BQ="
    #endif

    /// Active license public key loaded from app bundle Info.plist build configuration (fails closed in release if unset).
    public static var configuredPublicKeyBase64: String {
        if let infoVal = Bundle.main.infoDictionary?["OrmmaLicensePublicKey"] as? String {
            let trimmed = infoVal.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && !trimmed.contains("REPLACE_WITH") && !trimmed.contains("DEV_PLACEHOLDER") {
                return trimmed
            }
        }
        #if DEBUG
        return defaultPublicKeyBase64
        #else
        return ""
        #endif
    }

    /// Verifies a signed offline license string against the configured (or test-provided) Ed25519 public key.
    public static func verify(
        licenseKey: String,
        publicKeyBase64: String = configuredPublicKeyBase64
    ) -> LicensePayload? {
        guard let pubBytes = Data(base64Encoded: publicKeyBase64),
              let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: pubBytes) else {
            return nil
        }
        return verify(licenseKey: licenseKey, publicKey: publicKey)
    }

    public static func verify(
        licenseKey: String,
        publicKey: Curve25519.Signing.PublicKey
    ) -> LicensePayload? {
        let trimmed = licenseKey
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: " ", with: "")
        guard trimmed.hasPrefix("ORMMA1-") else { return nil }
        let body = String(trimmed.dropFirst("ORMMA1-".count))
        let parts = body.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }

        guard let payloadData = decodeBase64URL(String(parts[0])),
              let signatureData = decodeBase64URL(String(parts[1])),
              signatureData.count == 64 else {
            return nil
        }

        guard publicKey.isValidSignature(signatureData, for: payloadData) else {
            return nil
        }

        // S5: Allow buyerId-only privacy-minimal licenses (no personal name or email required).
        guard let payload = try? JSONDecoder().decode(LicensePayload.self, from: payloadData),
              (!payload.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !payload.buyerId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) else {
            return nil
        }
        return payload
    }

    #if DEBUG
    /// Seller-side offline license signing helper (compiled in debug/test builds only, excluded from release binaries).
    public static func sign(
        payload: LicensePayload,
        privateKey: Curve25519.Signing.PrivateKey
    ) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let payloadData = try encoder.encode(payload)
        let signature = try privateKey.signature(for: payloadData)
        return "ORMMA1-\(encodeBase64URL(payloadData)).\(encodeBase64URL(signature))"
    }
    #endif

    /// Short, non-sensitive display fingerprint of a verified license key.
    public static func fingerprint(for licenseKey: String) -> String {
        let digest = SHA256.hash(data: Data(licenseKey.trimmingCharacters(in: .whitespacesAndNewlines).utf8))
        let hex = digest.prefix(4).map { String(format: "%02X", $0) }.joined()
        return "ED25519-\(hex)"
    }

    private static func encodeBase64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func decodeBase64URL(_ string: String) -> Data? {
        var base64 = string
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder != 0 {
            base64.append(String(repeating: "=", count: 4 - remainder))
        }
        return Data(base64Encoded: base64)
    }
}
