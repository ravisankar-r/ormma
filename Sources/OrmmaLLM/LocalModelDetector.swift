import Foundation
import OrmmaReadCore

/// A server that answered on a well-known loopback port.
public struct DetectedServer: Identifiable, Hashable, Sendable {
    public var id: Int { port }
    public let label: String
    public let kind: LocalModelServerKind
    public let port: Int
    public let baseURL: String
    public let models: [LocalModelInfo]
}

/// Probes the usual local ports on 127.0.0.1 only, 300 ms each. Never touches any other address.
public struct LocalModelDetector: Sendable {
    public static let probes: [(port: Int, label: String, kind: LocalModelServerKind)] = [
        (11434, "Ollama", .ollama),
        (1234, "LM Studio", .openaiCompatible),
        (8080, "llama.cpp", .openaiCompatible),
        (1337, "Jan", .openaiCompatible),
        (8000, "vLLM or MLX-LM", .openaiCompatible)
    ]
    static let timeout: TimeInterval = 0.3

    private let http: LocalHTTP

    public init() { self.http = LocalHTTP() }
    init(protocolClasses: [AnyClass]?) { self.http = LocalHTTP(protocolClasses: protocolClasses) }

    public func detect() async -> [DetectedServer] {
        await withTaskGroup(of: DetectedServer?.self) { group in
            for p in Self.probes {
                group.addTask { await probe(port: p.port, label: p.label, kind: p.kind) }
            }
            var found: [DetectedServer] = []
            for await s in group { if let s { found.append(s) } }
            return found.sorted { $0.port < $1.port }
        }
    }

    private func probe(port: Int, label: String, kind: LocalModelServerKind) async -> DetectedServer? {
        let base = "http://127.0.0.1:\(port)"
        let config = LocalLLMConfig(enabled: false, endpointURL: base, modelName: "", serverKind: kind)
        let path = kind == .ollama ? "api/tags" : "v1/models"
        guard let req = try? http.request(config: config, path: path, method: "GET", timeout: Self.timeout, apiKey: nil),
              let data = try? await http.send(req, serverName: label) else { return nil }
        let models: [LocalModelInfo]
        if kind == .ollama {
            struct Tags: Decodable { struct M: Decodable { let name: String; let size: Int64? }; let models: [M]? }
            guard let t = try? JSONDecoder().decode(Tags.self, from: data) else { return nil }
            models = (t.models ?? []).map { LocalModelInfo(name: $0.name, sizeBytes: $0.size, isRemoteCloud: LocalModelInfo.looksLikeRemoteCloudModel(name: $0.name, remoteHost: nil, remoteModel: nil)) }
        } else {
            struct L: Decodable { struct M: Decodable { let id: String }; let data: [M]? }
            guard let l = try? JSONDecoder().decode(L.self, from: data), l.data != nil else { return nil }
            models = (l.data ?? []).map { LocalModelInfo(name: $0.id) }
        }
        return DetectedServer(label: label, kind: kind, port: port, baseURL: base, models: models)
    }
}
