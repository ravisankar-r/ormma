import Foundation

public enum SourceKind: String, Codable, CaseIterable, Sendable, Identifiable {
    case note
    case pdf
    case article
    case email
    case transcript
    case document
    case spreadsheet
    case presentation
    case image

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .note: return "Notes"
        case .pdf: return "PDFs"
        case .article: return "Articles"
        case .email: return "Emails"
        case .transcript: return "Transcripts"
        case .document: return "Documents"
        case .spreadsheet: return "Spreadsheets"
        case .presentation: return "Presentations"
        case .image: return "Images"
        }
    }

    public var singularName: String {
        switch self {
        case .note: return "Note"
        case .pdf: return "PDF"
        case .article: return "Article"
        case .email: return "Email"
        case .transcript: return "Transcript"
        case .document: return "Document"
        case .spreadsheet: return "Spreadsheet"
        case .presentation: return "Presentation"
        case .image: return "Image"
        }
    }

    public var symbolName: String {
        switch self {
        case .note: return "doc.text"
        case .pdf: return "doc.richtext"
        case .article: return "safari"
        case .email: return "envelope"
        case .transcript: return "waveform"
        case .document: return "doc.plaintext"
        case .spreadsheet: return "tablecells"
        case .presentation: return "play.rectangle"
        case .image: return "photo"
        }
    }

    public static let supportedExtensions: Set<String> = [
        // Notes
        "md", "markdown", "txt", "text", "rst", "org", "note",
        // PDFs
        "pdf",
        // Saved Articles
        "html", "htm", "xhtml", "webarchive",
        // Emails
        "eml", "emlx",
        // Transcripts (subtitles / VTT / SRT)
        "vtt", "srt",
        // Rich Documents & Books
        "rtf", "rtfd", "docx", "epub",
        // Spreadsheets & Tables
        "csv", "tsv", "xlsx",
        // Presentations
        "pptx",
        // Images & Screenshots (On-Device Vision OCR)
        "png", "jpg", "jpeg", "heic", "tiff", "tif", "webp"
    ]

    public static func from(fileExtension ext: String) -> SourceKind? {
        switch ext.lowercased() {
        case "md", "markdown", "txt", "text", "rst", "org", "note":
            return .note
        case "pdf":
            return .pdf
        case "html", "htm", "xhtml", "webarchive":
            return .article
        case "eml", "emlx":
            return .email
        case "vtt", "srt":
            return .transcript
        case "rtf", "rtfd", "docx", "epub":
            return .document
        case "csv", "tsv", "xlsx":
            return .spreadsheet
        case "pptx":
            return .presentation
        case "png", "jpg", "jpeg", "heic", "tiff", "tif", "webp":
            return .image
        default:
            return nil
        }
    }

    public static let audioExtensions: Set<String> = [
        "m4a", "mp3", "wav", "aiff", "caf", "ogg", "flac", "aac"
    ]

    public static func isAudioExtension(_ ext: String) -> Bool {
        audioExtensions.contains(ext.lowercased())
    }
}

public struct IndexedFolder: Identifiable, Codable, Hashable, Sendable {
    public let id: Int64
    public let path: String
    public let displayName: String
    public let addedAt: Date
    public let lastIndexedAt: Date?
    public let documentCount: Int
    public let mcpShared: Bool
    public let lastFSEventId: UInt64?

    public init(
        id: Int64,
        path: String,
        displayName: String,
        addedAt: Date,
        lastIndexedAt: Date?,
        documentCount: Int,
        mcpShared: Bool = false,
        lastFSEventId: UInt64? = nil
    ) {
        self.id = id
        self.path = path
        self.displayName = displayName
        self.addedAt = addedAt
        self.lastIndexedAt = lastIndexedAt
        self.documentCount = documentCount
        self.mcpShared = mcpShared
        self.lastFSEventId = lastFSEventId
    }
}

public struct DocumentRecord: Identifiable, Codable, Hashable, Sendable {
    public let id: Int64
    public let folderId: Int64
    public let path: String
    public let title: String
    public let kind: SourceKind
    public let contentHash: String
    public let modifiedAt: Date
    public let fileSize: Int64
    public let author: String?
    public let subject: String?
    public let sourceURL: String?
    public let pageCount: Int?
    public let indexedAt: Date

    public init(
        id: Int64,
        folderId: Int64,
        path: String,
        title: String,
        kind: SourceKind,
        contentHash: String,
        modifiedAt: Date,
        fileSize: Int64,
        author: String?,
        subject: String?,
        sourceURL: String?,
        pageCount: Int?,
        indexedAt: Date
    ) {
        self.id = id
        self.folderId = folderId
        self.path = path
        self.title = title
        self.kind = kind
        self.contentHash = contentHash
        self.modifiedAt = modifiedAt
        self.fileSize = fileSize
        self.author = author
        self.subject = subject
        self.sourceURL = sourceURL
        self.pageCount = pageCount
        self.indexedAt = indexedAt
    }
}

public struct ChunkRecord: Identifiable, Codable, Hashable, Sendable {
    public let id: Int64
    public let documentId: Int64
    public let documentPath: String
    public let documentTitle: String
    public let documentKind: SourceKind
    public let documentAuthor: String?
    public let documentDate: Date?
    public let chunkIndex: Int
    public let text: String
    public let locator: String
    public let pageNumber: Int?
    public let lineStart: Int?
    public let lineEnd: Int?
    public let charOffset: Int
    public let charLength: Int
    public let heading: String?

    public init(
        id: Int64,
        documentId: Int64,
        documentPath: String,
        documentTitle: String,
        documentKind: SourceKind,
        documentAuthor: String? = nil,
        documentDate: Date? = nil,
        chunkIndex: Int,
        text: String,
        locator: String,
        pageNumber: Int? = nil,
        lineStart: Int? = nil,
        lineEnd: Int? = nil,
        charOffset: Int = 0,
        charLength: Int = 0,
        heading: String? = nil
    ) {
        self.id = id
        self.documentId = documentId
        self.documentPath = documentPath
        self.documentTitle = documentTitle
        self.documentKind = documentKind
        self.documentAuthor = documentAuthor
        self.documentDate = documentDate
        self.chunkIndex = chunkIndex
        self.text = text
        self.locator = locator
        self.pageNumber = pageNumber
        self.lineStart = lineStart
        self.lineEnd = lineEnd
        self.charOffset = charOffset
        self.charLength = charLength
        self.heading = heading
    }
}

public struct SearchHit: Identifiable, Codable, Hashable, Sendable {
    public var id: Int64 { chunk.id }
    public let chunk: ChunkRecord
    public let bm25Score: Double
    public let semanticScore: Double
    public let combinedScore: Double
    public let termCoverage: Double
    public let matchedTerms: [String]

    public init(
        chunk: ChunkRecord,
        bm25Score: Double,
        semanticScore: Double,
        combinedScore: Double,
        termCoverage: Double,
        matchedTerms: [String]
    ) {
        self.chunk = chunk
        self.bm25Score = bm25Score
        self.semanticScore = semanticScore
        self.combinedScore = combinedScore
        self.termCoverage = termCoverage
        self.matchedTerms = matchedTerms
    }
}

public struct Citation: Identifiable, Codable, Hashable, Sendable {
    public var id: Int { index }
    public let index: Int
    public let chunk: ChunkRecord
    public let quote: String
    public let score: Double

    public init(index: Int, chunk: ChunkRecord, quote: String, score: Double) {
        self.index = index
        self.chunk = chunk
        self.quote = quote
        self.score = score
    }
}

public enum AnswerStatus: String, Codable, Sendable {
    case answered
    case relevantPassages
    case notFound
    case emptyLibrary
}

public enum AnswerEngineKind: Codable, Hashable, Sendable {
    case extractive
    case appleFoundationModels
    case localLLM(model: String)

    public var displayName: String {
        switch self {
        case .extractive:
            return "On-Device Extractive QA"
        case .appleFoundationModels:
            return "Apple Foundation Models (On-Device)"
        case .localLLM(let model):
            return "Local Model (\(model))"
        }
    }
}

public struct LocalModelInfo: Identifiable, Hashable, Sendable {
    public var id: String { name }
    public let name: String
    public let sizeBytes: Int64?
    public let isRemoteCloud: Bool

    public init(name: String, sizeBytes: Int64? = nil, isRemoteCloud: Bool = false) {
        self.name = name
        self.sizeBytes = sizeBytes
        self.isRemoteCloud = isRemoteCloud
    }

    public var formattedSize: String? {
        guard let sizeBytes, sizeBytes > 0 else { return nil }
        return ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file)
    }

    /// Small (< ~2 GB or <= 2B parameter) models hallucinate significantly more often in grounded QA.
    public var isBelowRecommendedSize: Bool {
        if let sizeBytes, sizeBytes > 0, sizeBytes < 1_900_000_000 {
            return true
        }
        let lower = name.lowercased()
        let smallMarkers = [":0.5b", ":0.6b", ":1b", ":1.5b", ":1.7b", ":2b", "-0.5b", "-1b", "-1.5b"]
        return smallMarkers.contains { lower.contains($0) }
    }

    public static func looksLikeRemoteCloudModel(name: String, remoteHost: String?, remoteModel: String?) -> Bool {
        if let remoteHost, !remoteHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return true
        }
        if let remoteModel, !remoteModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return true
        }
        let lower = name.lowercased()
        return lower.hasSuffix(":cloud") || lower.contains("-cloud") || lower.hasPrefix("cloud/")
    }
}

/// Protocol decoupling AnswerEngine (in slim OrmmaReadCore) from LocalLLMClient (in OrmmaCore)
/// so `ormma-mcp` links zero networking/CFNetwork code.
public protocol LocalAnswerGenerator: Sendable {
    func synthesizeGroundedAnswer(
        question: String,
        citations: [Citation],
        config: LocalLLMConfig,
        onPartialText: (@Sendable (String) -> Void)?
    ) async throws -> String
}

/// Optional capability protocol for macOS 26 Apple Silicon on-device Foundation Models.
public protocol OnDeviceFoundationModelGenerator: LocalAnswerGenerator {
    var isAppleFoundationModelAvailable: Bool { get }
    func synthesizeWithAppleFoundationModels(
        question: String,
        citations: [Citation],
        onPartialText: (@Sendable (String) -> Void)?
    ) async throws -> String
}

public enum IndexedFileStatusKind: String, Codable, Hashable, Sendable {
    case indexed
    case truncated
    case inProgress
    case quarantined
    case skippedTooLarge
    case skippedBinary
    case skippedSymlinkEscape
    case skippedUnsupported
    case skippedEmpty
    case skippedEncrypted
    case failed

    public var label: String {
        switch self {
        case .indexed: return "Indexed"
        case .truncated: return "Indexed (truncated at limit)"
        case .inProgress: return "Parsing…"
        case .quarantined: return "Quarantined (crashed previously)"
        case .skippedTooLarge: return "Skipped (exceeds size limit)"
        case .skippedBinary: return "Skipped (binary file)"
        case .skippedSymlinkEscape: return "Skipped (symlink outside folder)"
        case .skippedUnsupported: return "Skipped (unsupported)"
        case .skippedEmpty: return "Skipped (no readable text)"
        case .skippedEncrypted: return "Password-protected"
        case .failed: return "Failed to read"
        }
    }
}

/// Instant preliminary source hit surfaced by hybrid retrieval (<100 ms) while neural cross-encoder verifies.
public struct PreliminarySourceHit: Identifiable, Hashable, Sendable {
    public var id: Int64 { documentId }
    public let documentId: Int64
    public let documentTitle: String
    public let documentPath: String
    public let documentKind: SourceKind
    public let locator: String

    public init(documentId: Int64, documentTitle: String, documentPath: String, documentKind: SourceKind, locator: String) {
        self.documentId = documentId
        self.documentTitle = documentTitle
        self.documentPath = documentPath
        self.documentKind = documentKind
        self.locator = locator
    }
}

public struct MCPAccessLogEntry: Identifiable, Codable, Hashable, Sendable {
    public let id: String
    public let timestamp: Date
    public let clientName: String
    public let toolName: String
    public let querySummary: String
    public let filesTouched: [String]
    public let allowed: Bool

    public init(
        id: String = UUID().uuidString,
        timestamp: Date = Date(),
        clientName: String,
        toolName: String,
        querySummary: String,
        filesTouched: [String],
        allowed: Bool
    ) {
        self.id = id
        self.timestamp = timestamp
        self.clientName = clientName
        self.toolName = toolName
        self.querySummary = querySummary
        self.filesTouched = filesTouched
        self.allowed = allowed
    }
}

public struct IndexedFileEntry: Identifiable, Codable, Hashable, Sendable {
    public var id: String { path }
    public let folderId: Int64
    public let path: String
    public let fileName: String
    public let kind: SourceKind?
    public let status: IndexedFileStatusKind
    public let detail: String?
    public let updatedAt: Date

    public init(
        folderId: Int64,
        path: String,
        fileName: String,
        kind: SourceKind?,
        status: IndexedFileStatusKind,
        detail: String? = nil,
        updatedAt: Date = Date()
    ) {
        self.folderId = folderId
        self.path = path
        self.fileName = fileName
        self.kind = kind
        self.status = status
        self.detail = detail
        self.updatedAt = updatedAt
    }
}

public struct AnswerSegment: Identifiable, Codable, Hashable, Sendable {
    public let id: String
    public let text: String
    public let citationIndices: [Int]

    public init(id: String = UUID().uuidString, text: String, citationIndices: [Int]) {
        self.id = id
        self.text = text
        self.citationIndices = citationIndices
    }
}

public struct AnswerResult: Identifiable, Codable, Hashable, Sendable {
    public let id: String
    public let question: String
    public let status: AnswerStatus
    public let answerText: String
    public let segments: [AnswerSegment]
    public let citations: [Citation]
    public let weakMatches: [SearchHit]
    public let searchedDocumentCount: Int
    public let searchedChunkCount: Int
    public let elapsedMilliseconds: Int
    public let engine: AnswerEngineKind
    public let createdAt: Date

    public init(
        id: String = UUID().uuidString,
        question: String,
        status: AnswerStatus,
        answerText: String,
        segments: [AnswerSegment],
        citations: [Citation],
        weakMatches: [SearchHit] = [],
        searchedDocumentCount: Int,
        searchedChunkCount: Int,
        elapsedMilliseconds: Int,
        engine: AnswerEngineKind,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.question = question
        self.status = status
        self.answerText = answerText
        self.segments = segments
        self.citations = citations
        self.weakMatches = weakMatches
        self.searchedDocumentCount = searchedDocumentCount
        self.searchedChunkCount = searchedChunkCount
        self.elapsedMilliseconds = elapsedMilliseconds
        self.engine = engine
        self.createdAt = createdAt
    }

    public var hasGroundedPassages: Bool {
        (status == .answered || status == .relevantPassages) && !citations.isEmpty
    }

    public var uniqueSourceFileCount: Int {
        Set(citations.map { $0.chunk.documentPath }).count
    }

    public var markdownWithFootnotes: String {
        var lines: [String] = []
        lines.append("## \(question)")
        lines.append("")
        if status == .answered || status == .relevantPassages {
            lines.append(answerText)
            if !citations.isEmpty {
                lines.append("")
                lines.append("### Sources")
                for citation in citations {
                    lines.append("[\(citation.index)] **\(citation.chunk.documentTitle)** (\(citation.chunk.locator)) — `\(citation.chunk.documentPath)`")
                    lines.append("> \(citation.quote)")
                }
            }
        } else {
            lines.append(answerText)
        }
        return lines.joined(separator: "\n")
    }
}

public struct LibraryStats: Codable, Hashable, Sendable {
    public let folderCount: Int
    public let documentCount: Int
    public let chunkCount: Int
    public let countsByKind: [SourceKind: Int]
    public let lastIndexedAt: Date?

    public init(
        folderCount: Int,
        documentCount: Int,
        chunkCount: Int,
        countsByKind: [SourceKind: Int],
        lastIndexedAt: Date?
    ) {
        self.folderCount = folderCount
        self.documentCount = documentCount
        self.chunkCount = chunkCount
        self.countsByKind = countsByKind
        self.lastIndexedAt = lastIndexedAt
    }

    public static let empty = LibraryStats(
        folderCount: 0,
        documentCount: 0,
        chunkCount: 0,
        countsByKind: [:],
        lastIndexedAt: nil
    )
}

public struct IndexProgress: Sendable, Equatable {
    public enum Phase: String, Sendable {
        case idle
        case scanning
        case indexing
        case pruning
        case cancelled
        case complete
    }

    public let phase: Phase
    public let processedFiles: Int
    public let totalFiles: Int
    public let currentFileName: String?
    public let indexedDocuments: Int
    public let skippedDocuments: Int
    public let failedDocuments: Int

    public init(
        phase: Phase,
        processedFiles: Int = 0,
        totalFiles: Int = 0,
        currentFileName: String? = nil,
        indexedDocuments: Int = 0,
        skippedDocuments: Int = 0,
        failedDocuments: Int = 0
    ) {
        self.phase = phase
        self.processedFiles = processedFiles
        self.totalFiles = totalFiles
        self.currentFileName = currentFileName
        self.indexedDocuments = indexedDocuments
        self.skippedDocuments = skippedDocuments
        self.failedDocuments = failedDocuments
    }

    public var fractionCompleted: Double {
        guard totalFiles > 0 else { return phase == .complete ? 1.0 : 0.0 }
        return min(1.0, max(0.0, Double(processedFiles) / Double(totalFiles)))
    }
}

public struct HistoryEntry: Identifiable, Codable, Hashable, Sendable {
    public let id: String
    public let question: String
    public let status: AnswerStatus
    public let citationCount: Int
    public let createdAt: Date
    public let result: AnswerResult

    public init(
        id: String,
        question: String,
        status: AnswerStatus,
        citationCount: Int,
        createdAt: Date,
        result: AnswerResult
    ) {
        self.id = id
        self.question = question
        self.status = status
        self.citationCount = citationCount
        self.createdAt = createdAt
        self.result = result
    }
}

public struct PassageContext: Sendable, Hashable {
    public let chunk: ChunkRecord
    public let fullText: String
    public let highlightRange: Range<String.Index>?
    public let surroundingChunks: [ChunkRecord]
    public let documentAuthor: String?
    public let documentSubject: String?
    public let documentSourceURL: String?

    public init(
        chunk: ChunkRecord,
        fullText: String,
        highlightRange: Range<String.Index>?,
        surroundingChunks: [ChunkRecord],
        documentAuthor: String?,
        documentSubject: String?,
        documentSourceURL: String?
    ) {
        self.chunk = chunk
        self.fullText = fullText
        self.highlightRange = highlightRange
        self.surroundingChunks = surroundingChunks
        self.documentAuthor = documentAuthor
        self.documentSubject = documentSubject
        self.documentSourceURL = documentSourceURL
    }
}

public enum LocalModelServerKind: String, Codable, Hashable, Sendable, CaseIterable {
    case ollama
    case openaiCompatible

    public var displayName: String {
        switch self {
        case .ollama: return "Ollama"
        case .openaiCompatible: return "OpenAI-compatible (LM Studio, llama.cpp, Jan, vLLM, MLX-LM)"
        }
    }
}

/// Configuration of the optional local model server: kind, base URL, model name and the local-network switch.
/// The API key is never stored here: it lives in the Keychain and is handed to the client separately.
public struct LocalLLMConfig: Codable, Hashable, Sendable {
    public var enabled: Bool
    public var endpointURL: String
    public var modelName: String
    public var preferAppleFoundationModels: Bool
    public var serverKind: LocalModelServerKind
    /// Opt-in: also allow a server on a private address (10/8, 172.16/12, 192.168/16, 100.64/10, fe80::/10, fc00::/7, .local).
    public var allowLocalNetwork: Bool

    public init(
        enabled: Bool = false,
        endpointURL: String = "http://127.0.0.1:11434",
        modelName: String = "qwen3:4b-instruct-2507",
        preferAppleFoundationModels: Bool = false,
        serverKind: LocalModelServerKind = .ollama,
        allowLocalNetwork: Bool = false
    ) {
        self.enabled = enabled
        self.endpointURL = endpointURL
        self.modelName = modelName
        self.preferAppleFoundationModels = preferAppleFoundationModels
        self.serverKind = serverKind
        self.allowLocalNetwork = allowLocalNetwork
    }

    private enum CodingKeys: String, CodingKey {
        case enabled, endpointURL, modelName, preferAppleFoundationModels, serverKind, allowLocalNetwork
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        self.endpointURL = try c.decodeIfPresent(String.self, forKey: .endpointURL) ?? "http://127.0.0.1:11434"
        self.modelName = try c.decodeIfPresent(String.self, forKey: .modelName) ?? "qwen3:4b-instruct-2507"
        self.preferAppleFoundationModels = try c.decodeIfPresent(Bool.self, forKey: .preferAppleFoundationModels) ?? false
        self.serverKind = try c.decodeIfPresent(LocalModelServerKind.self, forKey: .serverKind) ?? .ollama
        self.allowLocalNetwork = try c.decodeIfPresent(Bool.self, forKey: .allowLocalNetwork) ?? false
    }

    /// Base URL with a trailing slash (and, for OpenAI-compatible servers, a trailing `/v1`) removed.
    public var normalizedEndpoint: String {
        LocalEndpointPolicy.normalizedBase(endpointURL, stripV1: serverKind == .openaiCompatible)
    }

    /// Privacy invariant: requests may ONLY target loopback addresses (strict, ignores the local-network switch).
    public var validatedLoopbackURL: URL? {
        LocalEndpointPolicy.syntacticallyAllowed(normalizedEndpoint, allowLocalNetwork: false)
    }

    /// Syntactic check honouring the local-network switch. DNS is checked per request by `LocalEndpointPolicy.authorize`.
    public var validatedEndpointURL: URL? {
        LocalEndpointPolicy.syntacticallyAllowed(normalizedEndpoint, allowLocalNetwork: allowLocalNetwork)
    }
}

/// The configured local model server.
public typealias LocalModelServer = LocalLLMConfig
