import Foundation
import OrmmaReadCore

/// Ollama's native API (`/api/tags`, `/api/show`, `/api/chat`). Refuses Ollama cloud models before any passage is sent.
public struct OllamaClient: LocalChatBackend, Sendable {
    private let http: LocalHTTP
    private let apiKey: @Sendable () -> String?
    private let serverName = "Ollama"

    public init(apiKey: @escaping @Sendable () -> String? = { nil }) {
        self.init(apiKey: apiKey, protocolClasses: nil, resolver: LocalEndpointPolicy.systemResolve)
    }

    init(apiKey: @escaping @Sendable () -> String?, protocolClasses: [AnyClass]?, resolver: @escaping HostResolver) {
        self.http = LocalHTTP(protocolClasses: protocolClasses, resolver: resolver)
        self.apiKey = apiKey
    }

    func recordedStructuredMode(config: LocalLLMConfig) -> StructuredOutputMode? { nil }

    public func listModels(config: LocalLLMConfig) async throws -> [LocalModelInfo] {
        let request = try http.request(config: config, path: "api/tags", method: "GET", timeout: 3.0, apiKey: apiKey())
        let data: Data
        do {
            data = try await http.send(request, serverName: serverName)
        } catch let e as LocalHTTPStatusError {
            throw LocalHTTP.describe(e, serverName: serverName)
        } catch is CancellationError {
            throw CancellationError()
        } catch let e as OrmmaError {
            if case .localLLMUnavailable = e { throw OrmmaError.localLLMUnavailable("Ollama is not running on \(config.normalizedEndpoint).") }
            throw e
        }

        struct TagsResponse: Decodable {
            struct ModelItem: Decodable {
                let name: String
                let size: Int64?
                let remote_host: String?
                let remote_model: String?
            }
            let models: [ModelItem]?
        }

        let decoded = try JSONDecoder().decode(TagsResponse.self, from: data)
        return (decoded.models ?? []).map { item in
            let isCloud = LocalModelInfo.looksLikeRemoteCloudModel(
                name: item.name,
                remoteHost: item.remote_host,
                remoteModel: item.remote_model
            )
            return LocalModelInfo(name: item.name, sizeBytes: item.size, isRemoteCloud: isCloud)
        }
    }

    /// Queries `/api/show` before sending any user passages to confirm the model runs locally (no `remote_host`).
    /// Fails closed if `/api/show` is unreachable, times out, or returns an unreadable response.
    public func verifyModelIsLocal(config: LocalLLMConfig) async throws {
        if LocalModelInfo.looksLikeRemoteCloudModel(name: config.modelName, remoteHost: nil, remoteModel: nil) {
            throw OrmmaError.nonLoopbackEndpointRejected("Remote cloud model '\(config.modelName)'")
        }
        let body = try JSONSerialization.data(withJSONObject: ["name": config.modelName])
        let req = try http.request(config: config, path: "api/show", method: "POST", timeout: 3.0, apiKey: apiKey(), body: body)

        let data: Data
        do {
            data = try await http.send(req, serverName: serverName)
        } catch is CancellationError {
            throw CancellationError()
        } catch let e as OrmmaError {
            if case .nonLoopbackEndpointRejected = e { throw e }
            throw OrmmaError.localLLMUnavailable("Could not verify that model '\(config.modelName)' runs locally via /api/show.")
        } catch {
            throw OrmmaError.localLLMUnavailable("Model locality verification (/api/show) failed for '\(config.modelName)'.")
        }

        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw OrmmaError.localLLMUnavailable("Model locality verification (/api/show) failed for '\(config.modelName)'.")
        }

        let remoteHost = obj["remote_host"] as? String
        let remoteModel = obj["remote_model"] as? String
        if LocalModelInfo.looksLikeRemoteCloudModel(name: config.modelName, remoteHost: remoteHost, remoteModel: remoteModel) {
            throw OrmmaError.nonLoopbackEndpointRejected("Model '\(config.modelName)' routes to remote host '\(remoteHost ?? "cloud")'")
        }
    }

    func chat(
        config: LocalLLMConfig,
        system: String,
        user: String,
        schema: [String: Any]?,
        maxTokens: Int,
        onAccumulated: (@Sendable (String) -> Void)?
    ) async throws -> String {
        try await verifyModelIsLocal(config: config)

        let useStreaming = onAccumulated != nil
        let payload: [String: Any] = [
            "model": config.modelName,
            "stream": useStreaming,
            "format": "json",
            "options": [
                "temperature": 0.0,
                "num_predict": maxTokens
            ],
            "messages": [
                ["role": "system", "content": system],
                ["role": "user", "content": user]
            ]
        ]
        let request = try http.request(
            config: config, path: "api/chat", method: "POST", timeout: 45, apiKey: apiKey(),
            body: try JSONSerialization.data(withJSONObject: payload)
        )

        do {
            if let onAccumulated {
                return try await streamChat(request, onAccumulated: onAccumulated)
            }
            let data = try await http.send(request, serverName: serverName)
            struct ChatResponse: Decodable {
                struct Message: Decodable { let content: String }
                let message: Message?
                let response: String?
            }
            let decoded = try JSONDecoder().decode(ChatResponse.self, from: data)
            let text = (decoded.message?.content ?? decoded.response ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { throw OrmmaError.localLLMUnavailable("Local model returned an empty response.") }
            return text
        } catch {
            throw LocalHTTP.describe(error, serverName: "Ollama")
        }
    }

    private func streamChat(_ request: URLRequest, onAccumulated: @Sendable (String) -> Void) async throws -> String {
        let bytes = try await http.stream(request, serverName: serverName)

        struct StreamChunk: Decodable {
            struct Message: Decodable { let content: String? }
            let message: Message?
            let response: String?
            let done: Bool?
        }

        var accumulated = ""
        for try await line in bytes.lines {
            try Task.checkCancellation()
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, let lineData = trimmed.data(using: .utf8) else { continue }
            if let chunk = try? JSONDecoder().decode(StreamChunk.self, from: lineData) {
                let delta = chunk.message?.content ?? chunk.response ?? ""
                if !delta.isEmpty {
                    accumulated += delta
                    onAccumulated(accumulated)
                }
                if chunk.done == true { break }
            }
        }

        let final = accumulated.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !final.isEmpty else { throw OrmmaError.localLLMUnavailable("Local model returned an empty response.") }
        return final
    }
}
