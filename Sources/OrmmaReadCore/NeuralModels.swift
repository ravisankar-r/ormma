import CoreML
import Foundation

/// Locates Ormma's bundled CoreML neural retrieval models across App, MCP CLI, XPC, tests, and dev builds.
public enum CoreMLModelLocator {
    public static let biEncoderFilename = "OrmmaBiEncoder.mlmodelc"
    public static let biEncoderEmb4Filename = "OrmmaBiEncoder.emb4"
    public static let crossEncoderFilename = "OrmmaCrossEncoder.mlmodelc"
    public static let crossEncoderEmb4Filename = "OrmmaCrossEncoder.emb4"
    public static let spmVocabFilename = "spm_vocab.tsv"
    public static let bertVocabFilename = "vocab.txt"

    public static func modelsDirectory() -> URL? {
        let fm = FileManager.default
        var candidates: [URL] = []

        if let envDir = ProcessInfo.processInfo.environment["ORMMA_MODELS_DIR"], !envDir.isEmpty {
            candidates.append(URL(fileURLWithPath: (envDir as NSString).expandingTildeInPath, isDirectory: true))
        }

        if let resURL = Bundle.main.resourceURL {
            candidates.append(resURL.appendingPathComponent("Models", isDirectory: true))
        }

        if let execURL = Bundle.main.executableURL?.resolvingSymlinksInPath() {
            let execDir = execURL.deletingLastPathComponent()
            // Ormma.app/Contents/MacOS/ormma-mcp -> ../Resources/Models
            candidates.append(execDir.appendingPathComponent("../Resources/Models", isDirectory: true).standardizedFileURL)
            // Ormma.app/Contents/XPCServices/OrmmaParser.xpc/Contents/MacOS/OrmmaParser -> ../../../../Resources/Models
            candidates.append(execDir.appendingPathComponent("../../../../Resources/Models", isDirectory: true).standardizedFileURL)
        }

        // Source-tree relative path for `swift test` and `ormma-eval`
        let sourceDir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // OrmmaReadCore
            .deletingLastPathComponent() // Sources
            .deletingLastPathComponent() // repo root
        candidates.append(sourceDir.appendingPathComponent("Models", isDirectory: true))
        candidates.append(URL(fileURLWithPath: fm.currentDirectoryPath, isDirectory: true).appendingPathComponent("Models", isDirectory: true))

        for dir in candidates {
            let bi = dir.appendingPathComponent(biEncoderFilename)
            let spm = dir.appendingPathComponent(spmVocabFilename)
            let bert = dir.appendingPathComponent(bertVocabFilename)
            if fm.fileExists(atPath: bi.path) && (fm.fileExists(atPath: spm.path) || fm.fileExists(atPath: bert.path)) {
                return dir
            }
        }
        return nil
    }

    static func defaultMLConfiguration() -> MLModelConfiguration {
        let config = MLModelConfiguration()
        #if arch(arm64)
        config.computeUnits = .cpuAndNeuralEngine
        #else
        // On Intel Macs, .cpuOnly uses BNNS/Accelerate directly and avoids 30-90s MPSGraph GPU shader stalls.
        config.computeUnits = .cpuOnly
        #endif
        return config
    }
}

/// Zero-copy memory-mapped per-64-block 4-bit symmetric embedding lookup table (`*.emb4`).
/// Loads in ~0.1 ms with <4 MB RSS (only pages in tokens actually used by documents) and >0.998 fidelity.
final class MappedEmb4Table: @unchecked Sendable {
    private static let expectedMagic: UInt32 = 0x34424D45 // "EMB4"

    let vocabSize: Int
    let dim: Int
    let blockSize: Int
    private let numBlocks: Int
    private let scaleBytes: Int
    private let packedBytes: Int
    private let rowStride: Int
    private let mappedData: Data

    init(url: URL) throws {
        let data = try Data(contentsOf: url, options: .mappedIfSafe)
        guard data.count >= 16 else {
            throw NSError(domain: "MappedEmb4Table", code: 1, userInfo: [NSLocalizedDescriptionKey: "Truncated emb4 file"])
        }
        var magic: UInt32 = 0
        var vSize: UInt32 = 0
        var d: UInt32 = 0
        var bSize: UInt32 = 0
        data.withUnsafeBytes { raw in
            magic = raw.loadUnaligned(fromByteOffset: 0, as: UInt32.self).littleEndian
            vSize = raw.loadUnaligned(fromByteOffset: 4, as: UInt32.self).littleEndian
            d = raw.loadUnaligned(fromByteOffset: 8, as: UInt32.self).littleEndian
            bSize = raw.loadUnaligned(fromByteOffset: 12, as: UInt32.self).littleEndian
        }
        guard magic == Self.expectedMagic, vSize > 0, d > 0, bSize > 0, d % bSize == 0 else {
            throw NSError(domain: "MappedEmb4Table", code: 2, userInfo: [NSLocalizedDescriptionKey: "Invalid emb4 header"])
        }
        let nBlocks = Int(d / bSize)
        let sBytes = nBlocks * 4
        let pBytes = Int(d / 2)
        let stride = sBytes + pBytes
        guard data.count >= 16 + Int(vSize) * stride else {
            throw NSError(domain: "MappedEmb4Table", code: 3, userInfo: [NSLocalizedDescriptionKey: "Incomplete emb4 payload"])
        }
        self.vocabSize = Int(vSize)
        self.dim = Int(d)
        self.blockSize = Int(bSize)
        self.numBlocks = nBlocks
        self.scaleBytes = sBytes
        self.packedBytes = pBytes
        self.rowStride = stride
        self.mappedData = data
    }

    /// Decodes embeddings for `tokenIds` into `dst` (contiguous `[seqLen, dim]` Float32 buffer).
    func fillEmbeddings(tokenIds: [Int32], into dst: UnsafeMutablePointer<Float>) {
        let count = tokenIds.count
        let d = dim
        let bs = blockSize
        let nBlocks = numBlocks
        let sBytes = scaleBytes
        let stride = rowStride
        let vSize = vocabSize

        mappedData.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            for i in 0..<count {
                let tid = Int(tokenIds[i])
                let rowDst = dst.advanced(by: i * d)
                guard tid >= 0 && tid < vSize else {
                    for k in 0..<d { rowDst[k] = 0 }
                    continue
                }
                let rowBase = base.advanced(by: 16 + tid * stride)
                let packedBase = rowBase.advanced(by: sBytes).assumingMemoryBound(to: UInt8.self)
                let halfBlock = bs >> 1

                for b in 0..<nBlocks {
                    let scale = raw.loadUnaligned(fromByteOffset: 16 + tid * stride + b * 4, as: Float.self)
                    let pOff = b * halfBlock
                    let dOff = b * bs
                    for p in 0..<halfBlock {
                        let byte = packedBase[pOff + p]
                        let lo = Float(Int(byte & 0x0F) - 8)
                        let hi = Float(Int((byte >> 4) & 0x0F) - 8)
                        rowDst[dOff + (p << 1)] = lo * scale
                        rowDst[dOff + (p << 1) + 1] = hi * scale
                    }
                }
            }
        }
    }
}

/// Computes exact XLM-RoBERTa position IDs: `cumsum(id != padId) * (id != padId) + padId`.
private func fillXLMRPositionIds(inputIds: [Int32], padId: Int32, into dst: UnsafeMutablePointer<Int32>) {
    var running: Int32 = 0
    for i in 0..<inputIds.count {
        if inputIds[i] != padId {
            running += 1
            dst[i] = running + padId
        } else {
            dst[i] = padId
        }
    }
}

/// Loads and caches the shared tokenizer once across Bi-Encoder and Cross-Encoder (~15 MB RAM).
final class CoreMLTokenizerCache: @unchecked Sendable {
    static let shared = CoreMLTokenizerCache()
    private let lock = NSLock()
    private var spmByPath: [String: SentencePieceTokenizer] = [:]
    private var wpByPath: [String: WordPieceTokenizer] = [:]

    func sentencePiece(at url: URL) throws -> SentencePieceTokenizer {
        lock.lock()
        defer { lock.unlock() }
        if let existing = spmByPath[url.path] { return existing }
        let loaded = try SentencePieceTokenizer(vocabURL: url)
        spmByPath[url.path] = loaded
        return loaded
    }

    func wordPiece(at url: URL) throws -> WordPieceTokenizer {
        lock.lock()
        defer { lock.unlock() }
        if let existing = wpByPath[url.path] { return existing }
        let loaded = try WordPieceTokenizer(vocabURL: url)
        wpByPath[url.path] = loaded
        return loaded
    }
}

/// On-device CoreML Bi-Encoder supporting:
///   - `intfloat/multilingual-e5-small` (384-dim, 100+ languages, XLM-R SentencePiece + mmap'd `.emb4` split-embedding)
///   - Legacy `BAAI/bge-small-en-v1.5` (384-dim, English, BERT WordPiece)
/// Runs 100% locally via CoreML (ANE on Apple Silicon, BNNS/Accelerate on Intel) with zero network access.
public final class CoreMLBiEncoder: @unchecked Sendable {
    public static let shared = CoreMLBiEncoder()

    public static let dimension = 384
    private static let e5QueryPrefix = "query: "
    private static let e5PassagePrefix = "passage: "
    private static let bgeQueryPrefix = "Represent this sentence for searching relevant passages: "

    private enum TokenizerBackend {
        case sentencePiece(SentencePieceTokenizer)
        case wordPiece(WordPieceTokenizer)
    }

    private let lock = NSLock()
    private var didAttemptLoad = false
    private var model: MLModel?
    private var tokenizer: TokenizerBackend?
    private var embTable: MappedEmb4Table?
    private var queryCache: [String: [Float]] = [:]

    public var isAvailable: Bool {
        lock.lock()
        defer { lock.unlock() }
        ensureLoadedLocked()
        return model != nil && tokenizer != nil
    }

    public var isMultilingual: Bool {
        lock.lock()
        defer { lock.unlock() }
        ensureLoadedLocked()
        if case .sentencePiece = tokenizer { return true }
        return false
    }

    public var modelId: String {
        isMultilingual ? "ormma.coreml.multilingual-e5-small.v3" : "ormma.coreml.bge-small-en-v1.5.int8"
    }

    public var displayName: String {
        isMultilingual
            ? "CoreML Multilingual Neural Bi-Encoder (E5-Small, 100+ Languages)"
            : "CoreML Neural Bi-Encoder (BGE-Small, On-Device)"
    }

    private func ensureLoadedLocked() {
        guard !didAttemptLoad else { return }
        didAttemptLoad = true
        if ProcessInfo.processInfo.environment["ORMMA_DISABLE_COREML"] == "1" {
            return
        }
        guard let dir = CoreMLModelLocator.modelsDirectory() else { return }
        let modelURL = dir.appendingPathComponent(CoreMLModelLocator.biEncoderFilename)
        let emb4URL = dir.appendingPathComponent(CoreMLModelLocator.biEncoderEmb4Filename)
        let spmURL = dir.appendingPathComponent(CoreMLModelLocator.spmVocabFilename)
        let bertURL = dir.appendingPathComponent(CoreMLModelLocator.bertVocabFilename)
        guard FileManager.default.fileExists(atPath: modelURL.path) else { return }

        do {
            let tok: TokenizerBackend
            if FileManager.default.fileExists(atPath: spmURL.path) {
                tok = .sentencePiece(try CoreMLTokenizerCache.shared.sentencePiece(at: spmURL))
            } else if FileManager.default.fileExists(atPath: bertURL.path) {
                tok = .wordPiece(try CoreMLTokenizerCache.shared.wordPiece(at: bertURL))
            } else {
                return
            }
            let table: MappedEmb4Table? = FileManager.default.fileExists(atPath: emb4URL.path)
                ? try MappedEmb4Table(url: emb4URL)
                : nil
            let loaded = try MLModel(contentsOf: modelURL, configuration: CoreMLModelLocator.defaultMLConfiguration())
            self.tokenizer = tok
            self.embTable = table
            self.model = loaded
        } catch {
            self.tokenizer = nil
            self.embTable = nil
            self.model = nil
        }
    }

    public func embedPassage(_ text: String) -> [Float]? {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        let prefixed = isMultilingual ? (Self.e5PassagePrefix + cleaned) : cleaned
        return runEmbedding(prefixed, cacheKey: nil)
    }

    /// Batches multiple passages through CoreML's native `predictions(fromBatch:)` scheduler (P1-6),
    /// grouping by tokenized sequence-length bucket for maximum ANE / multi-core CPU throughput.
    public func embedPassages(_ texts: [String]) -> [[Float]?] {
        guard !texts.isEmpty else { return [] }
        if texts.count == 1 { return [embedPassage(texts[0])] }

        lock.lock()
        ensureLoadedLocked()
        guard let model, let tokenizer else {
            lock.unlock()
            return Array(repeating: nil, count: texts.count)
        }
        let embTable = self.embTable
        let multi = {
            if case .sentencePiece = tokenizer { return true }
            return false
        }()
        lock.unlock()

        var results = [[Float]?](repeating: nil, count: texts.count)
        var providersByBucket: [Int: [(index: Int, provider: MLFeatureProvider)]] = [:]

        for (idx, raw) in texts.enumerated() {
            let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { continue }
            let prefixed = multi ? (Self.e5PassagePrefix + cleaned) : cleaned
            if let (seqLen, provider) = makeEmbeddingFeatureProvider(inputText: prefixed, tokenizer: tokenizer, embTable: embTable) {
                providersByBucket[seqLen, default: []].append((idx, provider))
            }
        }

        let batchSize = 8
        for (_, items) in providersByBucket {
            var cursor = 0
            while cursor < items.count {
                let end = min(items.count, cursor + batchSize)
                let slice = Array(items[cursor..<end])
                cursor = end

                if slice.count == 1 {
                    if let out = try? model.prediction(from: slice[0].provider),
                       let vec = extractNormalizedEmbedding(from: out) {
                        results[slice[0].index] = vec
                    }
                    continue
                }

                let batchProvider = MLArrayBatchProvider(array: slice.map(\.provider))
                if let batchOut = try? model.predictions(fromBatch: batchProvider) {
                    for i in 0..<min(slice.count, batchOut.count) {
                        let feat = batchOut.features(at: i)
                        if let vec = extractNormalizedEmbedding(from: feat) {
                            results[slice[i].index] = vec
                        }
                    }
                } else {
                    for item in slice {
                        if let out = try? model.prediction(from: item.provider),
                           let vec = extractNormalizedEmbedding(from: out) {
                            results[item.index] = vec
                        }
                    }
                }
            }
        }
        return results
    }

    private func makeEmbeddingFeatureProvider(
        inputText: String,
        tokenizer: TokenizerBackend,
        embTable: MappedEmb4Table?
    ) -> (seqLen: Int, provider: MLFeatureProvider)? {
        let inputIds: [Int32]
        let attentionMask: [Int32]
        let seqLen: Int
        let padId: Int32

        switch tokenizer {
        case .sentencePiece(let spm):
            let enc = spm.encodeSingle(inputText, bucketLengths: [32, 64, 128, 256])
            inputIds = enc.inputIds
            attentionMask = enc.attentionMask
            seqLen = enc.sequenceLength
            padId = spm.padId
        case .wordPiece(let wp):
            let enc = wp.encodeSingle(inputText, bucketLengths: [32, 64, 128, 256])
            inputIds = enc.inputIds
            attentionMask = enc.attentionMask
            seqLen = enc.sequenceLength
            padId = wp.padId
        }

        let featureDict: [String: MLFeatureValue]
        if let embTable {
            guard let embedsArray = try? MLMultiArray(shape: [1, NSNumber(value: seqLen), NSNumber(value: embTable.dim)], dataType: .float32),
                  let maskArray = try? MLMultiArray(shape: [1, NSNumber(value: seqLen)], dataType: .int32),
                  let posArray = try? MLMultiArray(shape: [1, NSNumber(value: seqLen)], dataType: .int32) else {
                return nil
            }
            let embPtr = embedsArray.dataPointer.assumingMemoryBound(to: Float.self)
            embTable.fillEmbeddings(tokenIds: inputIds, into: embPtr)

            let maskPtr = maskArray.dataPointer.assumingMemoryBound(to: Int32.self)
            for i in 0..<seqLen { maskPtr[i] = attentionMask[i] }

            let posPtr = posArray.dataPointer.assumingMemoryBound(to: Int32.self)
            fillXLMRPositionIds(inputIds: inputIds, padId: padId, into: posPtr)

            featureDict = [
                "inputs_embeds": MLFeatureValue(multiArray: embedsArray),
                "attention_mask": MLFeatureValue(multiArray: maskArray),
                "position_ids": MLFeatureValue(multiArray: posArray)
            ]
        } else {
            guard let idsArray = try? MLMultiArray(shape: [1, NSNumber(value: seqLen)], dataType: .int32),
                  let maskArray = try? MLMultiArray(shape: [1, NSNumber(value: seqLen)], dataType: .int32) else {
                return nil
            }
            let idsPtr = idsArray.dataPointer.assumingMemoryBound(to: Int32.self)
            let maskPtr = maskArray.dataPointer.assumingMemoryBound(to: Int32.self)
            for i in 0..<seqLen {
                idsPtr[i] = inputIds[i]
                maskPtr[i] = attentionMask[i]
            }
            featureDict = [
                "input_ids": MLFeatureValue(multiArray: idsArray),
                "attention_mask": MLFeatureValue(multiArray: maskArray)
            ]
        }

        guard let provider = try? MLDictionaryFeatureProvider(dictionary: featureDict) else {
            return nil
        }
        return (seqLen, provider)
    }

    private func extractNormalizedEmbedding(from output: MLFeatureProvider) -> [Float]? {
        guard let embArray = output.featureValue(for: "embedding")?.multiArrayValue,
              embArray.count == Self.dimension else {
            return nil
        }
        let count = embArray.count
        var vec = [Float](repeating: 0, count: count)
        if embArray.dataType == .float32 {
            let ptr = embArray.dataPointer.assumingMemoryBound(to: Float.self)
            for i in 0..<count { vec[i] = ptr[i] }
        } else {
            for i in 0..<count { vec[i] = embArray[i].floatValue }
        }
        return OnDeviceEmbedder.normalize(vec)
    }

    public func embedQuery(_ query: String) -> [Float]? {
        let cleaned = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        let prefixed = isMultilingual ? (Self.e5QueryPrefix + cleaned) : (Self.bgeQueryPrefix + cleaned)
        return runEmbedding(prefixed, cacheKey: cleaned)
    }

    /// Loads the CoreML model + mmap'd embedding table + shared tokenizer and runs one tiny dummy pass
    /// so the user's first search experiences zero cold-load latency.
    public func prewarm() {
        _ = embedQuery("warmup")
    }

    private func runEmbedding(_ inputText: String, cacheKey: String?) -> [Float]? {
        lock.lock()
        ensureLoadedLocked()
        if let key = cacheKey, let cached = queryCache[key] {
            lock.unlock()
            return cached
        }
        guard let model, let tokenizer else {
            lock.unlock()
            return nil
        }
        let embTable = self.embTable
        lock.unlock()

        guard let (_, provider) = makeEmbeddingFeatureProvider(inputText: inputText, tokenizer: tokenizer, embTable: embTable),
              let out = try? model.prediction(from: provider),
              let normVec = extractNormalizedEmbedding(from: out) else {
            return nil
        }
        if let key = cacheKey {
            lock.lock()
            if queryCache.count > 256 { queryCache.removeAll(keepingCapacity: true) }
            queryCache[key] = normVec
            lock.unlock()
        }
        return normVec
    }
}

/// On-device CoreML Cross-Encoder Reranker supporting:
///   - `BAAI/bge-reranker-base` (12-layer 768-dim RAG reranker, XLM-R SentencePiece + mmap'd `.emb4` split-embedding)
///   - Legacy `cross-encoder/ms-marco-MiniLM-L-6-v2` (6-layer, BERT WordPiece)
/// Scores `(query, passage)` pairs jointly with full transformer cross-attention.
public final class CoreMLCrossEncoder: @unchecked Sendable {
    public static let shared = CoreMLCrossEncoder()

    public struct Score: Sendable {
        public let logit: Double
        public let probability: Double
    }

    private enum TokenizerBackend {
        case sentencePiece(SentencePieceTokenizer)
        case wordPiece(WordPieceTokenizer)
    }

    private let lock = NSLock()
    private var didAttemptLoad = false
    private var model: MLModel?
    private var tokenizer: TokenizerBackend?
    private var embTable: MappedEmb4Table?

    public var isAvailable: Bool {
        lock.lock()
        defer { lock.unlock() }
        ensureLoadedLocked()
        return model != nil && tokenizer != nil
    }

    /// True when the bundled cross-encoder covers non-English Latin languages (BGE-reranker-base is English + Chinese,
    /// so European non-English queries cleanly use our Multilingual-E5 + lexical grounding path).
    public var isMultilingual: Bool {
        false
    }

    public var isBGERerankerBase: Bool {
        lock.lock()
        defer { lock.unlock() }
        ensureLoadedLocked()
        if case .sentencePiece = tokenizer { return true }
        return false
    }

    public var modelId: String {
        isBGERerankerBase ? "ormma.coreml.bge-reranker-base.v3" : "ormma.coreml.ms-marco-minilm-l6-v2.int8"
    }

    private func ensureLoadedLocked() {
        guard !didAttemptLoad else { return }
        didAttemptLoad = true
        if ProcessInfo.processInfo.environment["ORMMA_DISABLE_COREML"] == "1" {
            return
        }
        guard let dir = CoreMLModelLocator.modelsDirectory() else { return }
        let modelURL = dir.appendingPathComponent(CoreMLModelLocator.crossEncoderFilename)
        let emb4URL = dir.appendingPathComponent(CoreMLModelLocator.crossEncoderEmb4Filename)
        let spmURL = dir.appendingPathComponent(CoreMLModelLocator.spmVocabFilename)
        let bertURL = dir.appendingPathComponent(CoreMLModelLocator.bertVocabFilename)
        guard FileManager.default.fileExists(atPath: modelURL.path) else { return }

        do {
            let tok: TokenizerBackend
            if FileManager.default.fileExists(atPath: spmURL.path) {
                tok = .sentencePiece(try CoreMLTokenizerCache.shared.sentencePiece(at: spmURL))
            } else if FileManager.default.fileExists(atPath: bertURL.path) {
                tok = .wordPiece(try CoreMLTokenizerCache.shared.wordPiece(at: bertURL))
            } else {
                return
            }
            let table: MappedEmb4Table? = FileManager.default.fileExists(atPath: emb4URL.path)
                ? try MappedEmb4Table(url: emb4URL)
                : nil
            let loaded = try MLModel(contentsOf: modelURL, configuration: CoreMLModelLocator.defaultMLConfiguration())
            self.tokenizer = tok
            self.embTable = table
            self.model = loaded
        } catch {
            self.tokenizer = nil
            self.embTable = nil
            self.model = nil
        }
    }

    private func makePairFeatureProvider(
        query: String,
        passage: String,
        tokenizer: TokenizerBackend,
        embTable: MappedEmb4Table?
    ) -> (seqLen: Int, provider: MLFeatureProvider)? {
        let featureDict: [String: MLFeatureValue]
        let seqLen: Int
        switch tokenizer {
        case .sentencePiece(let spm):
            let buckets = embTable != nil ? [64, 128, 224] : [96, 160, 256, 384]
            let encoded = spm.encodePair(query: query, passage: passage, bucketLengths: buckets)
            seqLen = encoded.sequenceLength

            if let embTable {
                guard let embedsArray = try? MLMultiArray(shape: [1, NSNumber(value: seqLen), NSNumber(value: embTable.dim)], dataType: .float32),
                      let maskArray = try? MLMultiArray(shape: [1, NSNumber(value: seqLen)], dataType: .int32),
                      let posArray = try? MLMultiArray(shape: [1, NSNumber(value: seqLen)], dataType: .int32) else {
                    return nil
                }
                let embPtr = embedsArray.dataPointer.assumingMemoryBound(to: Float.self)
                embTable.fillEmbeddings(tokenIds: encoded.inputIds, into: embPtr)

                let maskPtr = maskArray.dataPointer.assumingMemoryBound(to: Int32.self)
                for i in 0..<seqLen { maskPtr[i] = encoded.attentionMask[i] }

                let posPtr = posArray.dataPointer.assumingMemoryBound(to: Int32.self)
                fillXLMRPositionIds(inputIds: encoded.inputIds, padId: spm.padId, into: posPtr)

                featureDict = [
                    "inputs_embeds": MLFeatureValue(multiArray: embedsArray),
                    "attention_mask": MLFeatureValue(multiArray: maskArray),
                    "position_ids": MLFeatureValue(multiArray: posArray)
                ]
            } else {
                guard let idsArray = try? MLMultiArray(shape: [1, NSNumber(value: seqLen)], dataType: .int32),
                      let maskArray = try? MLMultiArray(shape: [1, NSNumber(value: seqLen)], dataType: .int32) else {
                    return nil
                }
                let idsPtr = idsArray.dataPointer.assumingMemoryBound(to: Int32.self)
                let maskPtr = maskArray.dataPointer.assumingMemoryBound(to: Int32.self)
                for i in 0..<seqLen {
                    idsPtr[i] = encoded.inputIds[i]
                    maskPtr[i] = encoded.attentionMask[i]
                }
                featureDict = [
                    "input_ids": MLFeatureValue(multiArray: idsArray),
                    "attention_mask": MLFeatureValue(multiArray: maskArray)
                ]
            }

        case .wordPiece(let wp):
            let encoded = wp.encodePair(query: query, passage: passage, bucketLengths: [96, 160, 256, 384])
            seqLen = encoded.sequenceLength
            guard let idsArray = try? MLMultiArray(shape: [1, NSNumber(value: seqLen)], dataType: .int32),
                  let maskArray = try? MLMultiArray(shape: [1, NSNumber(value: seqLen)], dataType: .int32),
                  let typeArray = try? MLMultiArray(shape: [1, NSNumber(value: seqLen)], dataType: .int32) else {
                return nil
            }
            let idsPtr = idsArray.dataPointer.assumingMemoryBound(to: Int32.self)
            let maskPtr = maskArray.dataPointer.assumingMemoryBound(to: Int32.self)
            let typePtr = typeArray.dataPointer.assumingMemoryBound(to: Int32.self)
            for i in 0..<seqLen {
                idsPtr[i] = encoded.inputIds[i]
                maskPtr[i] = encoded.attentionMask[i]
                typePtr[i] = encoded.tokenTypeIds[i]
            }
            featureDict = [
                "input_ids": MLFeatureValue(multiArray: idsArray),
                "attention_mask": MLFeatureValue(multiArray: maskArray),
                "token_type_ids": MLFeatureValue(multiArray: typeArray)
            ]
        }

        guard let provider = try? MLDictionaryFeatureProvider(dictionary: featureDict) else {
            return nil
        }
        return (seqLen, provider)
    }

    private func extractScore(from output: MLFeatureProvider) -> Score? {
        guard let logitArray = output.featureValue(for: "logit")?.multiArrayValue,
              logitArray.count >= 1 else {
            return nil
        }
        let logit: Double
        if logitArray.dataType == .float32 {
            logit = Double(logitArray.dataPointer.assumingMemoryBound(to: Float.self)[0])
        } else {
            logit = logitArray[0].doubleValue
        }
        let prob = 1.0 / (1.0 + exp(-logit))
        return Score(logit: logit, probability: prob)
    }

    public func score(query: String, passage: String) -> Score? {
        lock.lock()
        ensureLoadedLocked()
        guard let model, let tokenizer else {
            lock.unlock()
            return nil
        }
        let embTable = self.embTable
        lock.unlock()

        guard let (_, provider) = makePairFeatureProvider(query: query, passage: passage, tokenizer: tokenizer, embTable: embTable),
              let out = try? model.prediction(from: provider) else {
            return nil
        }
        return extractScore(from: out)
    }

    /// Scores multiple `(query, passage)` pairs via CoreML's native `predictions(fromBatch:)` scheduler (P1-6),
    /// grouped by sequence-length bucket for optimal ANE and multi-core CPU throughput.
    public func scoreAll(query: String, passages: [String]) -> [Score?] {
        guard !passages.isEmpty else { return [] }
        if passages.count == 1 { return [score(query: query, passage: passages[0])] }

        lock.lock()
        ensureLoadedLocked()
        guard let model, let tokenizer else {
            lock.unlock()
            return Array(repeating: nil, count: passages.count)
        }
        let embTable = self.embTable
        lock.unlock()

        var results = [Score?](repeating: nil, count: passages.count)
        var providersByBucket: [Int: [(index: Int, provider: MLFeatureProvider)]] = [:]
        for (idx, p) in passages.enumerated() {
            if let (seqLen, provider) = makePairFeatureProvider(query: query, passage: p, tokenizer: tokenizer, embTable: embTable) {
                providersByBucket[seqLen, default: []].append((idx, provider))
            }
        }

        for (_, items) in providersByBucket {
            if items.count == 1 {
                if let out = try? model.prediction(from: items[0].provider) {
                    results[items[0].index] = extractScore(from: out)
                }
                continue
            }
            let batchProvider = MLArrayBatchProvider(array: items.map(\.provider))
            if let batchOut = try? model.predictions(fromBatch: batchProvider) {
                for i in 0..<min(items.count, batchOut.count) {
                    results[items[i].index] = extractScore(from: batchOut.features(at: i))
                }
            } else {
                for item in items {
                    if let out = try? model.prediction(from: item.provider) {
                        results[item.index] = extractScore(from: out)
                    }
                }
            }
        }
        return results
    }

    /// Loads the CoreML cross-encoder + mmap'd embedding table + shared tokenizer and warms the L=64 bucket.
    public func prewarm() {
        _ = score(query: "warmup", passage: "warmup")
    }
}

/// Idempotent background prewarmer for Ormma's bundled CoreML neural stack.
public final class CoreMLNeuralPrewarmer: @unchecked Sendable {
    private static let shared = CoreMLNeuralPrewarmer()
    private let lock = NSLock()
    private var didStart = false

    public static func prewarmInBackground() {
        shared.startIfNeeded()
    }

    private func startIfNeeded() {
        if ProcessInfo.processInfo.environment["ORMMA_DISABLE_COREML"] == "1" {
            return
        }
        lock.lock()
        if didStart {
            lock.unlock()
            return
        }
        didStart = true
        lock.unlock()

        Task.detached(priority: .utility) {
            CoreMLBiEncoder.shared.prewarm()
            CoreMLCrossEncoder.shared.prewarm()
        }
    }
}
