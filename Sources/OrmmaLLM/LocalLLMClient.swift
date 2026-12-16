import Foundation
import OrmmaReadCore

/// The generator `AnswerEngine` is given. It picks the Ollama or OpenAI-compatible client from `config.serverKind`.
/// The API key is read through `apiKey` on each request, never stored or logged here.
public struct LocalLLMClient: LocalModelClient, Sendable {
    private let ollama: OllamaClient
    private let openAI: OpenAICompatibleClient

    public init(apiKey: @escaping @Sendable () -> String? = { nil }) {
        self.ollama = OllamaClient(apiKey: apiKey)
        self.openAI = OpenAICompatibleClient(apiKey: apiKey)
    }

    init(apiKey: @escaping @Sendable () -> String?, protocolClasses: [AnyClass]?, resolver: @escaping HostResolver) {
        self.ollama = OllamaClient(apiKey: apiKey, protocolClasses: protocolClasses, resolver: resolver)
        self.openAI = OpenAICompatibleClient(apiKey: apiKey, protocolClasses: protocolClasses, resolver: resolver)
    }

    private func client(for config: LocalLLMConfig) -> any LocalModelClient {
        switch config.serverKind {
        case .ollama: return ollama
        case .openaiCompatible: return openAI
        }
    }

    public func listModels(config: LocalLLMConfig) async throws -> [LocalModelInfo] {
        try await client(for: config).listModels(config: config)
    }

    public func testConnection(config: LocalLLMConfig) async throws -> LocalModelTestResult {
        try await client(for: config).testConnection(config: config)
    }

    public func synthesizeGroundedAnswer(
        question: String,
        citations: [Citation],
        config: LocalLLMConfig,
        onPartialText: (@Sendable (String) -> Void)? = nil
    ) async throws -> String {
        try await client(for: config).synthesizeGroundedAnswer(
            question: question, citations: citations, config: config, onPartialText: onPartialText
        )
    }
}
