import Foundation
import OrmmaReadCore

/// OpenAI-compatible API (`GET /v1/models`, `POST /v1/chat/completions`) as served by LM Studio, llama.cpp's
/// `llama-server`, Jan, MLX-LM and vLLM. The base URL may be given with or without a trailing `/v1`.
public struct OpenAICompatibleClient: LocalChatBackend, Sendable {
    private let http: LocalHTTP
    private let apiKey: @Sendable () -> String?
    private let modes = StructuredModeRecord()
    private let serverName = "The local model server"

    /// HTTP statuses that mean "this server does not accept that `response_format`".
    static let formatRejectionCodes: Set<Int> = [400, 415, 422, 500, 501]

    public init(apiKey: @escaping @Sendable () -> String? = { nil }) {
        self.init(apiKey: apiKey, protocolClasses: nil, resolver: LocalEndpointPolicy.systemResolve)
    }

    init(apiKey: @escaping @Sendable () -> String?, protocolClasses: [AnyClass]?, resolver: @escaping HostResolver) {
        self.http = LocalHTTP(protocolClasses: protocolClasses, resolver: resolver)
        self.apiKey = apiKey
    }

    private func modeKey(_ config: LocalLLMConfig) -> String { "\(config.normalizedEndpoint)|\(config.modelName)" }

    func recordedStructuredMode(config: LocalLLMConfig) -> StructuredOutputMode? { modes.get(modeKey(config)) }

    public func listModels(config: LocalLLMConfig) async throws -> [LocalModelInfo] {
        let request = try http.request(config: config, path: "v1/models", method: "GET", timeout: 3.0, apiKey: apiKey())
        let data: Data
        do {
            data = try await http.send(request, serverName: serverName)
        } catch {
            throw LocalHTTP.describe(error, serverName: serverName)
        }
        struct ModelsResponse: Decodable {
            struct Item: Decodable { let id: String }
            let data: [Item]?
        }
        guard let decoded = try? JSONDecoder().decode(ModelsResponse.self, from: data) else {
            throw OrmmaError.localLLMUnavailable("The server did not return an OpenAI-style model list.")
        }
        return (decoded.data ?? []).map { LocalModelInfo(name: $0.id) }
    }

    func chat(
        config: LocalLLMConfig,
        system: String,
        user: String,
        schema: [String: Any]?,
        maxTokens: Int,
        onAccumulated: (@Sendable (String) -> Void)?
    ) async throws -> String {
        let key = modeKey(config)
        let ladder: [StructuredOutputMode]
        if schema == nil {
            ladder = [.none]
        } else {
            let all = StructuredOutputMode.allCases
            let start = modes.get(key).flatMap { all.firstIndex(of: $0) } ?? 0
            ladder = Array(all[start...])
        }

        for (i, mode) in ladder.enumerated() {
            do {
                let text = try await attempt(
                    config: config, system: system, user: user, schema: schema, mode: mode,
                    maxTokens: maxTokens, onAccumulated: onAccumulated
                )
                if schema != nil { modes.set(key, mode) }
                return text
            } catch let e as LocalHTTPStatusError {
                if Self.formatRejectionCodes.contains(e.code), i < ladder.count - 1 { continue }
                throw LocalHTTP.describe(e, serverName: serverName)
            }
        }
        throw OrmmaError.localLLMUnavailable("Local model returned an empty response.")
    }

    private func attempt(
        config: LocalLLMConfig,
        system: String,
        user: String,
        schema: [String: Any]?,
        mode: StructuredOutputMode,
        maxTokens: Int,
        onAccumulated: (@Sendable (String) -> Void)?
    ) async throws -> String {
        var payload: [String: Any] = [
            "model": config.modelName,
            "stream": onAccumulated != nil,
            "temperature": 0.0,
            "max_tokens": maxTokens,
            "messages": [
                ["role": "system", "content": system],
                ["role": "user", "content": user]
            ]
        ]
        switch mode {
        case .jsonSchema:
            if let schema {
                payload["response_format"] = [
                    "type": "json_schema",
                    "json_schema": ["name": "grounded_answer", "schema": schema] as [String: Any]
                ] as [String: Any]
            }
        case .jsonObject:
            payload["response_format"] = ["type": "json_object"]
        case .none:
            break
        }
        let request = try http.request(
            config: config, path: "v1/chat/completions", method: "POST", timeout: 45, apiKey: apiKey(),
            body: try JSONSerialization.data(withJSONObject: payload)
        )

        if let onAccumulated {
            return try await streamCompletion(request, onAccumulated: onAccumulated)
        }
        let data = try await http.send(request, serverName: serverName)
        struct Completion: Decodable {
            struct Choice: Decodable {
                struct Message: Decodable { let content: String? }
                let message: Message?
            }
            let choices: [Choice]?
        }
        let decoded = try JSONDecoder().decode(Completion.self, from: data)
        let text = (decoded.choices?.first?.message?.content ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw OrmmaError.localLLMUnavailable("Local model returned an empty response.") }
        return text
    }

    /// Server-sent events: `data: {json}` lines, ending with `data: [DONE]`.
    private func streamCompletion(_ request: URLRequest, onAccumulated: @Sendable (String) -> Void) async throws -> String {
        let bytes = try await http.stream(request, serverName: serverName)
        struct Chunk: Decodable {
            struct Choice: Decodable {
                struct Delta: Decodable { let content: String? }
                let delta: Delta?
            }
            let choices: [Choice]?
        }
        var accumulated = ""
        for try await line in bytes.lines {
            try Task.checkCancellation()
            guard line.hasPrefix("data:") else { continue }
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if payload == "[DONE]" { break }
            guard let d = payload.data(using: .utf8), let chunk = try? JSONDecoder().decode(Chunk.self, from: d) else { continue }
            let delta = chunk.choices?.first?.delta?.content ?? ""
            if !delta.isEmpty {
                accumulated += delta
                onAccumulated(accumulated)
            }
        }
        let final = accumulated.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !final.isEmpty else { throw OrmmaError.localLLMUnavailable("Local model returned an empty response.") }
        return final
    }
}
