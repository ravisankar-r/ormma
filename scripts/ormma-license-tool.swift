#!/usr/bin/env swift
import CryptoKit
import Foundation

// Seller-side offline Ed25519 license & update-manifest signing tool for Ormma.
// NEVER commit production private keys to git! Store them in 1Password / CI Secrets / Worker Secrets.
//
// Usage:
//   swift scripts/ormma-license-tool.swift keygen
//   swift scripts/ormma-license-tool.swift sign --private-key <base64> --name "Jane Doe" [--buyer-id ORM-8A3F21C9] [--edition Personal] [--out Jane.ormmalicense]
//   swift scripts/ormma-license-tool.swift verify --public-key <base64> --key <ORMMA1-... | /path/to/file.ormmalicense>
//   swift scripts/ormma-license-tool.swift sign-update --private-key <base64> --version 1.0.0 --url https://ormma.app/downloads/Ormma-1.0.0.dmg --sha256 <64hex> --notes "Initial release." [--out version.json]

struct LicensePayload: Codable {
    let name: String
    let buyerId: String
    let email: String?
    let edition: String
    let issuedAt: String
}

struct SignedUpdateManifest: Codable {
    let version: String
    let downloadURL: String
    let sha256: String
    let notes: String
    let signature: String
}

func encodeBase64URL(_ data: Data) -> String {
    data.base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
}

func decodeBase64URL(_ string: String) -> Data? {
    var base64 = string
        .replacingOccurrences(of: "-", with: "+")
        .replacingOccurrences(of: "_", with: "/")
    let rem = base64.count % 4
    if rem != 0 {
        base64.append(String(repeating: "=", count: 4 - rem))
    }
    return Data(base64Encoded: base64)
}

func fingerprint(for licenseKey: String) -> String {
    let digest = SHA256.hash(data: Data(licenseKey.trimmingCharacters(in: .whitespacesAndNewlines).utf8))
    let hex = digest.prefix(4).map { String(format: "%02X", $0) }.joined()
    return "ED25519-\(hex)"
}

func generateOpaqueBuyerId() -> String {
    var bytes = [UInt8](repeating: 0, count: 4)
    _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
    return "ORM-" + bytes.map { String(format: "%02X", $0) }.joined()
}

func argValue(_ flag: String, in args: [String]) -> String? {
    guard let idx = args.firstIndex(of: flag), idx + 1 < args.count else { return nil }
    return args[idx + 1]
}

func printUsageAndExit(_ code: Int32 = 1) -> Never {
    let msg = """
    Ormma Offline Ed25519 License & Update Signing Tool

    Commands:
      keygen
          Generates a new Ed25519 keypair. Keep separate keypairs for licenses and update manifests.
          Pass PUBLIC keys via build config (ORMMA_LICENSE_PUBLIC_KEY / ORMMA_UPDATE_PUBLIC_KEY).
          Keep PRIVATE keys strictly offline / in your secret store.

      sign --private-key <base64> --name "<Name>" [--buyer-id <ORM-XXXXXXXX>] [--edition Personal] [--out <file.ormmalicense>]
          Signs a perpetual offline license key with an opaque buyer ID (no email stored in the license file).

      verify --public-key <base64> --key <ORMMA1-... | path-to-ormmalicense>
          Verifies an offline license key or .ormmalicense file.

      sign-update --private-key <base64> --version <semver> --url <https://ormma.app/...> --sha256 <64-hex> --notes "<Release notes>" [--out version.json]
          Produces an Ed25519-signed version.json update manifest verified by Ormma's manual update check.
    """
    fputs(msg + "\n", stderr)
    exit(code)
}

let args = Array(CommandLine.arguments.dropFirst())
guard let command = args.first else { printUsageAndExit() }

switch command {
case "keygen":
    let priv = Curve25519.Signing.PrivateKey()
    let privB64 = priv.rawRepresentation.base64EncodedString()
    let pubB64 = priv.publicKey.rawRepresentation.base64EncodedString()
    print("=== Ormma Ed25519 Keypair ===")
    print("PUBLIC  (pass via ORMMA_LICENSE_PUBLIC_KEY or ORMMA_UPDATE_PUBLIC_KEY at release build time):")
    print("  \(pubB64)")
    print("")
    print("PRIVATE (KEEP SECRET — NEVER COMMIT TO GIT):")
    print("  \(privB64)")

case "sign":
    let privB64 = argValue("--private-key", in: args) ?? ProcessInfo.processInfo.environment["ORMMA_LICENSE_PRIVATE_KEY"]
    guard let privB64, let privData = Data(base64Encoded: privB64),
          let privKey = try? Curve25519.Signing.PrivateKey(rawRepresentation: privData) else {
        fputs("Error: valid --private-key <base64> (or ORMMA_LICENSE_PRIVATE_KEY env var) is required.\n", stderr)
        exit(1)
    }
    guard let name = argValue("--name", in: args), !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        fputs("Error: --name is required.\n", stderr)
        exit(1)
    }
    let buyerId = argValue("--buyer-id", in: args) ?? generateOpaqueBuyerId()
    let edition = argValue("--edition", in: args) ?? "Personal"
    let iso = ISO8601DateFormatter()
    iso.formatOptions = [.withFullDate]
    let issuedAt = argValue("--issued-at", in: args) ?? iso.string(from: Date())

    let payload = LicensePayload(name: name, buyerId: buyerId, email: nil, edition: edition, issuedAt: issuedAt)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let payloadData = try encoder.encode(payload)
    let signature = try privKey.signature(for: payloadData)
    let licenseKey = "ORMMA1-\(encodeBase64URL(payloadData)).\(encodeBase64URL(signature))"

    if let outPath = argValue("--out", in: args) {
        let outURL = URL(fileURLWithPath: outPath)
        try (licenseKey + "\n").write(to: outURL, atomically: true, encoding: .utf8)
        fputs("Wrote license file to \(outURL.path) (\(fingerprint(for: licenseKey)), buyerId=\(buyerId))\n", stderr)
    }
    print(licenseKey)

case "verify":
    guard let pubB64 = argValue("--public-key", in: args),
          let pubData = Data(base64Encoded: pubB64),
          let pubKey = try? Curve25519.Signing.PublicKey(rawRepresentation: pubData),
          let keyInput = argValue("--key", in: args) else {
        fputs("Error: --public-key <base64> and --key <ORMMA1-... | file> are required.\n", stderr)
        exit(1)
    }

    let rawKey: String
    if FileManager.default.fileExists(atPath: keyInput), let fileText = try? String(contentsOfFile: keyInput, encoding: .utf8) {
        rawKey = fileText
    } else {
        rawKey = keyInput
    }

    let trimmed = rawKey
        .trimmingCharacters(in: .whitespacesAndNewlines)
        .replacingOccurrences(of: "\n", with: "")
        .replacingOccurrences(of: "\r", with: "")
        .replacingOccurrences(of: " ", with: "")
    guard trimmed.hasPrefix("ORMMA1-") else {
        fputs("INVALID: missing ORMMA1- prefix\n", stderr)
        exit(2)
    }
    let parts = String(trimmed.dropFirst("ORMMA1-".count)).split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count == 2,
          let payloadData = decodeBase64URL(String(parts[0])),
          let sigData = decodeBase64URL(String(parts[1])),
          sigData.count == 64,
          pubKey.isValidSignature(sigData, for: payloadData),
          let payload = try? JSONDecoder().decode(LicensePayload.self, from: payloadData) else {
        fputs("INVALID: signature verification failed\n", stderr)
        exit(2)
    }
    print("VALID (\(fingerprint(for: trimmed)))")
    print("  Name:     \(payload.name)")
    print("  Buyer ID: \(payload.buyerId)")
    print("  Edition:  \(payload.edition)")
    print("  IssuedAt: \(payload.issuedAt)")

case "sign-update":
    let privB64 = argValue("--private-key", in: args) ?? ProcessInfo.processInfo.environment["ORMMA_UPDATE_PRIVATE_KEY"]
    guard let privB64, let privData = Data(base64Encoded: privB64),
          let privKey = try? Curve25519.Signing.PrivateKey(rawRepresentation: privData) else {
        fputs("Error: valid --private-key <base64> (or ORMMA_UPDATE_PRIVATE_KEY env var) is required.\n", stderr)
        exit(1)
    }
    guard let version = argValue("--version", in: args),
          let urlStr = argValue("--url", in: args),
          let sha256 = argValue("--sha256", in: args)?.lowercased(),
          let notes = argValue("--notes", in: args) else {
        fputs("Error: --version, --url, --sha256, and --notes are required.\n", stderr)
        exit(1)
    }
    guard urlStr.hasPrefix("https://ormma.app/") else {
        fputs("Error: --url must start with https://ormma.app/\n", stderr)
        exit(1)
    }
    guard sha256.count == 64, sha256.allSatisfy({ ("0"..."9").contains($0) || ("a"..."f").contains($0) }) else {
        fputs("Error: --sha256 must be a 64-character hex digest.\n", stderr)
        exit(1)
    }

    let canonical = Data("ORMMA-UPDATE-V1|\(version)|\(urlStr)|\(sha256)|\(notes)".utf8)
    let sig = try privKey.signature(for: canonical)
    let manifest = SignedUpdateManifest(
        version: version,
        downloadURL: urlStr,
        sha256: sha256,
        notes: notes,
        signature: sig.base64EncodedString()
    )
    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    let outData = try enc.encode(manifest)
    if let outPath = argValue("--out", in: args) {
        try outData.write(to: URL(fileURLWithPath: outPath))
        fputs("Wrote signed update manifest to \(outPath)\n", stderr)
    }
    print(String(data: outData, encoding: .utf8) ?? "{}")

default:
    printUsageAndExit()
}
