import CoreML
import CryptoKit
import Foundation

/// Locates Ormma's bundled CoreML neural retrieval models across App, MCP CLI, XPC, tests, and dev builds.
public enum CoreMLModelLocator {
    public static let biEncoderFilename = "OrmmaBiEncoder.mlmodelc"
    public static let biEncoderEmb4Filename = "OrmmaBiEncoder.emb4"
    public static let qaReaderFilename = "OrmmaQAReader.mlmodelc"
    public static let qaReaderEmb4Filename = "OrmmaQAReader.emb4"
    public static let qaVocabFilename = "qa_vocab.txt"
    public static let crossEncoderFilename = "OrmmaCrossEncoder.mlmodelc"
    public static let crossEncoderEmb4Filename = "OrmmaCrossEncoder.emb4"
    public static let spmVocabBinFilename = "spm_vocab.bin"
    public static let spmVocabFilename = "spm_vocab.tsv"
    public static let bertVocabFilename = "vocab.txt"

    public static func modelsDirectory() -> URL? {
        let fm = FileManager.default
        var candidates: [URL] = []

        // Bundle-only loading in release builds (S1): never accept untrusted CWD or ORMMA_MODELS_DIR in production,
        // and never embed `#filePath` (which leaks the developer's macOS username into shipped binaries).
        #if DEBUG
        if let envDir = ProcessInfo.processInfo.environment["ORMMA_MODELS_DIR"], !envDir.isEmpty {
            candidates.append(URL(fileURLWithPath: (envDir as NSString).expandingTildeInPath, isDirectory: true))
        }
        #endif

        if let resURL = Bundle.main.resourceURL {
            candidates.append(resURL.appendingPathComponent("Models", isDirectory: true))
        }

        if let execURL = Bundle.main.executableURL?.resolvingSymlinksInPath() {
            let execDir = execURL.deletingLastPathComponent()
            // Ormma.app/Contents/MacOS/ormma-mcp -> ../Resources/Models
            candidates.append(execDir.appendingPathComponent("../Resources/Models", isDirectory: true).standardizedFileURL)
            // SwiftPM local build tree (.build/release/<bin> or .build/debug/<bin>) -> ../../Models (non-bundle dev/eval only)
            if !execURL.path.contains(".app/Contents/") {
                candidates.append(execDir.appendingPathComponent("../../Models", isDirectory: true).standardizedFileURL)
                candidates.append(execDir.appendingPathComponent("../../../Models", isDirectory: true).standardizedFileURL)
            }
        }

        #if DEBUG
        candidates.append(URL(fileURLWithPath: fm.currentDirectoryPath, isDirectory: true).appendingPathComponent("Models", isDirectory: true))
        #endif

        for dir in candidates {
            let bi = dir.appendingPathComponent(biEncoderFilename)
            let spmBin = dir.appendingPathComponent(spmVocabBinFilename)
            let spmTsv = dir.appendingPathComponent(spmVocabFilename)
            let bert = dir.appendingPathComponent(bertVocabFilename)
            if fm.fileExists(atPath: bi.path) && (
                fm.fileExists(atPath: spmBin.path) ||
                fm.fileExists(atPath: spmTsv.path) ||
                fm.fileExists(atPath: bert.path)
            ) {
                return dir
            }
        }
        return nil
    }

    public static func spmVocabURL(in dir: URL) -> URL? {
        let bin = dir.appendingPathComponent(spmVocabBinFilename)
        if FileManager.default.fileExists(atPath: bin.path) { return bin }
        let tsv = dir.appendingPathComponent(spmVocabFilename)
        if FileManager.default.fileExists(atPath: tsv.path) { return tsv }
        return nil
    }

    /// Verifies compiled-in SHA-256 digests (S1) for all manifest files matching `prefixes` in `dir`.
    /// Uses streaming chunk reads so multi-tens-of-MB files don't spike RAM.
    public static func verifyIntegrity(prefixes: [String], in dir: URL) -> Bool {
        let expected = BundledModelIntegrity.expectedFileSHA256
        let matching = expected.filter { key, _ in
            prefixes.contains { key == $0 || key.hasPrefix($0 + "/") }
        }
        guard !matching.isEmpty else { return true }
        for (relPath, expectedHex) in matching {
            let fileURL = dir.appendingPathComponent(relPath)
            guard let actualHex = sha256Hex(of: fileURL), actualHex == expectedHex else {
                return false
            }
        }
        return true
    }

    /// Verifies the full bundled model manifest on disk (used in Settings Privacy Proof and tests).
    public static func verifyAllBundledModels() -> (verified: Bool, fileCount: Int, digestShort: String) {
        guard let dir = modelsDirectory() else {
            return (false, 0, BundledModelIntegrity.bundleDigestShort)
        }
        let expected = BundledModelIntegrity.expectedFileSHA256
        for (relPath, expectedHex) in expected {
            let fileURL = dir.appendingPathComponent(relPath)
            guard let actualHex = sha256Hex(of: fileURL), actualHex == expectedHex else {
                return (false, expected.count, BundledModelIntegrity.bundleDigestShort)
            }
        }
        return (true, expected.count, BundledModelIntegrity.bundleDigestShort)
    }

    private static func sha256Hex(of url: URL) -> String? {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? fh.close() }
        var hasher = SHA256()
        while true {
            let chunk = autoreleasepool { (try? fh.read(upToCount: 1 << 20)) ?? Data() }
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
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
    private var lastUsedAt: Date = Date()

    /// Unloads resident bi-encoder weights when idle to reclaim RAM (F3).
    public func unloadIfIdle(olderThan seconds: TimeInterval = 300) {
        lock.lock()
        defer { lock.unlock() }
        guard model != nil, Date().timeIntervalSince(lastUsedAt) >= seconds else { return }
        model = nil
        embTable = nil
        didAttemptLoad = false
    }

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
        isMultilingual
            ? "ormma.coreml.multilingual-e5-small.\(BundledModelIntegrity.bundleDigestShort)"
            : "ormma.coreml.bge-small-en-v1.5.int8"
    }

    public var displayName: String {
        isMultilingual
            ? "CoreML Multilingual Neural Bi-Encoder (E5-Small Int8, 100+ Languages)"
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
        let bertURL = dir.appendingPathComponent(CoreMLModelLocator.bertVocabFilename)
        guard FileManager.default.fileExists(atPath: modelURL.path) else { return }

        // S1: Verify compiled-in SHA-256 digests before loading CoreML model weights.
        if !CoreMLModelLocator.verifyIntegrity(
            prefixes: [CoreMLModelLocator.biEncoderFilename, CoreMLModelLocator.biEncoderEmb4Filename, CoreMLModelLocator.spmVocabBinFilename],
            in: dir
        ) {
            return
        }

        do {
            let tok: TokenizerBackend
            if let spmURL = CoreMLModelLocator.spmVocabURL(in: dir) {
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

    /// Immediately unloads resident model weights & mmap handle (used by `lowMemoryMode` MCP between stages).
    public func unloadNow() {
        lock.lock()
        defer { lock.unlock() }
        model = nil
        embTable = nil
        didAttemptLoad = false
    }

    /// Batches multiple passages using true CoreML tensor batching (`[8, 48/96/160]`) and concurrent CPU workers
    /// for bulk indexing (3-4x Intel throughput while draining autorelease pools every batch).
    public func embedPassages(_ texts: [String]) -> [[Float]?] {
        guard !texts.isEmpty else { return [] }
        if texts.count == 1 { return [embedPassage(texts[0])] }

        lock.lock()
        ensureLoadedLocked()
        lastUsedAt = Date()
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

        return autoreleasepool {
            var results = [[Float]?](repeating: nil, count: texts.count)
            struct EncodedItem {
                let index: Int
                let inputIds: [Int32]
                let attentionMask: [Int32]
                let seqLen: Int
                let padId: Int32
            }
            var itemsByBucket: [Int: [EncodedItem]] = [:]
            let buckets = [24, 48, 96, 160, 256]

            for (idx, raw) in texts.enumerated() {
                let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cleaned.isEmpty else { continue }
                let prefixed = multi ? (Self.e5PassagePrefix + cleaned) : cleaned
                switch tokenizer {
                case .sentencePiece(let spm):
                    let enc = spm.encodeSingle(prefixed, bucketLengths: buckets)
                    // Promote L=24 into L=48 when batching >= 8 short texts so they hit the [8, 48] batch shape
                    let bucket = (enc.sequenceLength == 24 && texts.count >= 8) ? 48 : enc.sequenceLength
                    var ids = enc.inputIds
                    var mask = enc.attentionMask
                    if bucket > ids.count {
                        ids.append(contentsOf: repeatElement(spm.padId, count: bucket - ids.count))
                        mask.append(contentsOf: repeatElement(0, count: bucket - mask.count))
                    }
                    itemsByBucket[bucket, default: []].append(EncodedItem(index: idx, inputIds: ids, attentionMask: mask, seqLen: bucket, padId: spm.padId))
                case .wordPiece(let wp):
                    let enc = wp.encodeSingle(prefixed, bucketLengths: buckets)
                    itemsByBucket[enc.sequenceLength, default: []].append(EncodedItem(index: idx, inputIds: enc.inputIds, attentionMask: enc.attentionMask, seqLen: enc.sequenceLength, padId: wp.padId))
                }
            }

            let supportedBatch8Buckets: Set<Int> = [48, 96, 160]

            @Sendable func runSingleItem(_ item: EncodedItem, using m: MLModel) -> [Float]? {
                autoreleasepool {
                    guard let provider = buildSingleProvider(inputIds: item.inputIds, attentionMask: item.attentionMask, seqLen: item.seqLen, padId: item.padId, embTable: embTable),
                          let out = try? m.prediction(from: provider) else {
                        return nil
                    }
                    return extractNormalizedEmbedding(from: out)
                }
            }

            @Sendable func runBatch8(_ slice: [EncodedItem], seqLen: Int, using m: MLModel) -> [[Float]?]? {
                guard let embTable, slice.count == 8 else { return nil }
                return autoreleasepool {
                    guard let embedsArray = try? MLMultiArray(shape: [8, NSNumber(value: seqLen), NSNumber(value: embTable.dim)], dataType: .float32),
                          let maskArray = try? MLMultiArray(shape: [8, NSNumber(value: seqLen)], dataType: .int32),
                          let posArray = try? MLMultiArray(shape: [8, NSNumber(value: seqLen)], dataType: .int32) else {
                        return nil
                    }
                    let embPtr = embedsArray.dataPointer.assumingMemoryBound(to: Float.self)
                    let maskPtr = maskArray.dataPointer.assumingMemoryBound(to: Int32.self)
                    let posPtr = posArray.dataPointer.assumingMemoryBound(to: Int32.self)
                    let rowStrideEmb = seqLen * embTable.dim
                    for b in 0..<8 {
                        let it = slice[b]
                        embTable.fillEmbeddings(tokenIds: it.inputIds, into: embPtr.advanced(by: b * rowStrideEmb))
                        let rowBase = b * seqLen
                        for i in 0..<seqLen { maskPtr[rowBase + i] = it.attentionMask[i] }
                        fillXLMRPositionIds(inputIds: it.inputIds, padId: it.padId, into: posPtr.advanced(by: rowBase))
                    }
                    guard let provider = try? MLDictionaryFeatureProvider(dictionary: [
                        "inputs_embeds": MLFeatureValue(multiArray: embedsArray),
                        "attention_mask": MLFeatureValue(multiArray: maskArray),
                        "position_ids": MLFeatureValue(multiArray: posArray)
                    ]),
                          let out = try? m.prediction(from: provider),
                          let outArr = out.featureValue(for: "embedding")?.multiArrayValue,
                          outArr.count >= 8 * Self.dimension else {
                        return nil
                    }
                    var batchVecs: [[Float]?] = []
                    batchVecs.reserveCapacity(8)
                    if outArr.dataType == .float32 {
                        let ptr = outArr.dataPointer.assumingMemoryBound(to: Float.self)
                        for b in 0..<8 {
                            let base = b * Self.dimension
                            var v = [Float](repeating: 0, count: Self.dimension)
                            for d in 0..<Self.dimension { v[d] = ptr[base + d] }
                            batchVecs.append(OnDeviceEmbedder.normalize(v))
                        }
                    } else {
                        for b in 0..<8 {
                            let base = b * Self.dimension
                            var v = [Float](repeating: 0, count: Self.dimension)
                            for d in 0..<Self.dimension { v[d] = outArr[base + d].floatValue }
                            batchVecs.append(OnDeviceEmbedder.normalize(v))
                        }
                    }
                    return batchVecs
                }
            }

            // Build work units (batch-of-8 chunks where supported, remainder single items).
            enum WorkUnit {
                case batch8(seqLen: Int, items: [EncodedItem])
                case single(EncodedItem)
            }
            var units: [WorkUnit] = []
            for (seqLen, items) in itemsByBucket {
                var cursor = 0
                if embTable != nil && supportedBatch8Buckets.contains(seqLen) {
                    while cursor + 8 <= items.count {
                        units.append(.batch8(seqLen: seqLen, items: Array(items[cursor..<(cursor + 8)])))
                        cursor += 8
                    }
                }
                while cursor < items.count {
                    units.append(.single(items[cursor]))
                    cursor += 1
                }
            }

            // Use 2 concurrent CoreML workers on large bulk indexing batches (>= 16 texts) on multi-core Macs.
            if units.count >= 2 && texts.count >= 16,
               let dir = CoreMLModelLocator.modelsDirectory(),
               let worker2 = try? MLModel(contentsOf: dir.appendingPathComponent(CoreMLModelLocator.biEncoderFilename), configuration: CoreMLModelLocator.defaultMLConfiguration()) {
                let workers = [model, worker2]
                let outLock = NSLock()
                final class ResultBox: @unchecked Sendable {
                    var results: [[Float]?]
                    let lock = NSLock()
                    init(_ r: [[Float]?]) { self.results = r }
                }
                final class ModelBox: @unchecked Sendable {
                    let workers: [MLModel]
                    let units: [WorkUnit]
                    init(_ w: [MLModel], _ u: [WorkUnit]) { self.workers = w; self.units = u }
                }
                _ = outLock
                let rBox = ResultBox(results)
                let mBox = ModelBox(workers, units)
                DispatchQueue.concurrentPerform(iterations: 2) { wIdx in
                    let m = mBox.workers[wIdx]
                    var uIdx = wIdx
                    while uIdx < mBox.units.count {
                        switch mBox.units[uIdx] {
                        case .batch8(let seqLen, let slice):
                            if let vecs = runBatch8(slice, seqLen: seqLen, using: m) {
                                rBox.lock.lock()
                                for (k, it) in slice.enumerated() { rBox.results[it.index] = vecs[k] }
                                rBox.lock.unlock()
                            } else {
                                for it in slice {
                                    let v = runSingleItem(it, using: m)
                                    rBox.lock.lock()
                                    rBox.results[it.index] = v
                                    rBox.lock.unlock()
                                }
                            }
                        case .single(let it):
                            let v = runSingleItem(it, using: m)
                            rBox.lock.lock()
                            rBox.results[it.index] = v
                            rBox.lock.unlock()
                        }
                        uIdx += 2
                    }
                }
                return rBox.results
            }

            for unit in units {
                switch unit {
                case .batch8(let seqLen, let slice):
                    if let vecs = runBatch8(slice, seqLen: seqLen, using: model) {
                        for (k, it) in slice.enumerated() { results[it.index] = vecs[k] }
                    } else {
                        for it in slice { results[it.index] = runSingleItem(it, using: model) }
                    }
                case .single(let it):
                    results[it.index] = runSingleItem(it, using: model)
                }
            }
            return results
        }
    }

    private func buildSingleProvider(
        inputIds: [Int32],
        attentionMask: [Int32],
        seqLen: Int,
        padId: Int32,
        embTable: MappedEmb4Table?
    ) -> MLFeatureProvider? {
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
        return try? MLDictionaryFeatureProvider(dictionary: featureDict)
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
            let enc = spm.encodeSingle(inputText, bucketLengths: [24, 48, 96, 160, 256])
            inputIds = enc.inputIds
            attentionMask = enc.attentionMask
            seqLen = enc.sequenceLength
            padId = spm.padId
        case .wordPiece(let wp):
            let enc = wp.encodeSingle(inputText, bucketLengths: [24, 48, 96, 160, 256])
            inputIds = enc.inputIds
            attentionMask = enc.attentionMask
            seqLen = enc.sequenceLength
            padId = wp.padId
        }

        guard let provider = buildSingleProvider(
            inputIds: inputIds,
            attentionMask: attentionMask,
            seqLen: seqLen,
            padId: padId,
            embTable: embTable
        ) else {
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
        lastUsedAt = Date()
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

        guard let normVec: [Float] = autoreleasepool(invoking: {
            guard let (_, provider) = makeEmbeddingFeatureProvider(inputText: inputText, tokenizer: tokenizer, embTable: embTable),
                  let out = try? model.prediction(from: provider),
                  let vec = extractNormalizedEmbedding(from: out) else {
                return nil
            }
            return vec
        }) else {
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
    private var lastUsedAt: Date = Date()

    /// Unloads resident cross-encoder weights when idle to reclaim RAM (F3).
    public func unloadIfIdle(olderThan seconds: TimeInterval = 300) {
        lock.lock()
        defer { lock.unlock() }
        guard model != nil, Date().timeIntervalSince(lastUsedAt) >= seconds else { return }
        model = nil
        embTable = nil
        didAttemptLoad = false
    }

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
        let bertURL = dir.appendingPathComponent(CoreMLModelLocator.bertVocabFilename)
        guard FileManager.default.fileExists(atPath: modelURL.path) else { return }

        do {
            let tok: TokenizerBackend
            if let spmURL = CoreMLModelLocator.spmVocabURL(in: dir) {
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
        lastUsedAt = Date()
        guard let model, let tokenizer else {
            lock.unlock()
            return nil
        }
        let embTable = self.embTable
        lock.unlock()

        return autoreleasepool {
            guard let (_, provider) = makePairFeatureProvider(query: query, passage: passage, tokenizer: tokenizer, embTable: embTable),
                  let out = try? model.prediction(from: provider) else {
                return nil
            }
            return extractScore(from: out)
        }
    }

    /// Scores multiple `(query, passage)` pairs via CoreML's native `predictions(fromBatch:)` scheduler (P1-6),
    /// draining autorelease pools per bucket to prevent unbounded MLMultiArray retention (F1).
    public func scoreAll(query: String, passages: [String]) -> [Score?] {
        guard !passages.isEmpty else { return [] }
        if passages.count == 1 { return [score(query: query, passage: passages[0])] }

        lock.lock()
        ensureLoadedLocked()
        lastUsedAt = Date()
        guard let model, let tokenizer else {
            lock.unlock()
            return Array(repeating: nil, count: passages.count)
        }
        let embTable = self.embTable
        lock.unlock()

        return autoreleasepool {
            var results = [Score?](repeating: nil, count: passages.count)
            var providersByBucket: [Int: [(index: Int, provider: MLFeatureProvider)]] = [:]
            for (idx, p) in passages.enumerated() {
                if let (seqLen, provider) = makePairFeatureProvider(query: query, passage: p, tokenizer: tokenizer, embTable: embTable) {
                    providersByBucket[seqLen, default: []].append((idx, provider))
                }
            }

            for (_, items) in providersByBucket {
                autoreleasepool {
                    if items.count == 1 {
                        if let out = try? model.prediction(from: items[0].provider) {
                            results[items[0].index] = extractScore(from: out)
                        }
                        return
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
            }
            return results
        }
    }

    /// Loads the CoreML cross-encoder + mmap'd embedding table + shared tokenizer and warms the L=64 bucket.
    public func prewarm() {
        _ = score(query: "warmup", passage: "warmup")
    }
}

/// On-device CoreML Multilingual SQuAD 2.0 Extractive QA Reader supporting:
///   - `deepset/xlm-roberta-base-squad2` (100+ languages, cased, split `.emb4` + int8 body, shared `spm_vocab.bin`)
///   - Legacy `deepset/minilm-uncased-squad2` (English WordPiece fallback)
/// Jointly determines whether a passage answers the question (`margin = spanScore - nullScore`)
/// AND returns the top-5 candidate verbatim spans + exact character offsets inside the passage (P1(c), P9, P10, 1a, 1c).
public final class CoreMLExtractiveQAReader: @unchecked Sendable {
    public static let shared = CoreMLExtractiveQAReader()

    public struct CandidateSpan: Sendable {
        public let answerText: String
        public let spanScore: Double
        public let margin: Double
        public let passageCharRange: Range<Int>?
        public let fromHeader: Bool
    }

    public struct SpanResult: Sendable {
        /// Exact verbatim substring selected by the reader from the passage (or header).
        public let answerText: String
        /// Joint logit `start_logit[s] + end_logit[e]` for the best non-empty span.
        public let spanScore: Double
        /// Learned SQuAD 2.0 unanswerable logit `start_logit[0] + end_logit[0]`.
        public let nullScore: Double
        /// `spanScore - nullScore`. Positive indicates the passage answers the question; negative indicates unanswerable.
        public let margin: Double
        /// Calibrated probability `sigmoid(margin)`.
        public let confidence: Double
        /// Exact character range inside the original passage text (`nil` if span came from the prepended header).
        public let passageCharRange: Range<Int>?
        /// True when the span originated inside the prepended document/section header.
        public let fromHeader: Bool
        /// Top distinct candidate spans extracted from this window (sorted by margin descending) for answer-type disambiguation.
        public let topSpans: [CandidateSpan]
    }

    private enum Backend {
        case xlmr(SentencePieceTokenizer, MappedEmb4Table)
        case wordPiece(WordPieceTokenizer)
    }

    private let lock = NSLock()
    private var didAttemptLoad = false
    private var model: MLModel?
    private var backend: Backend?
    private var lastUsedAt: Date = Date()

    public func unloadIfIdle(olderThan seconds: TimeInterval = 300) {
        lock.lock()
        defer { lock.unlock() }
        guard model != nil, Date().timeIntervalSince(lastUsedAt) >= seconds else { return }
        model = nil
        backend = nil
        didAttemptLoad = false
    }

    /// Immediately releases resident QA model weights & mmap table (used by `lowMemoryMode` MCP after `ask_library`).
    public func unloadNow() {
        lock.lock()
        defer { lock.unlock() }
        model = nil
        backend = nil
        didAttemptLoad = false
    }

    public var isAvailable: Bool {
        lock.lock()
        defer { lock.unlock() }
        ensureLoadedLocked()
        return model != nil && backend != nil
    }

    /// True when backed by the 100-language XLM-RoBERTa SQuAD 2.0 reader.
    public var isMultilingual: Bool {
        lock.lock()
        defer { lock.unlock() }
        ensureLoadedLocked()
        if case .xlmr = backend { return true }
        return false
    }

    public var modelId: String {
        let family = isMultilingual ? "xlmr-squad2" : "minilm-squad2"
        return "ormma.coreml.\(family).\(BundledModelIntegrity.bundleDigestShort)"
    }

    private func ensureLoadedLocked() {
        guard !didAttemptLoad else { return }
        didAttemptLoad = true
        if ProcessInfo.processInfo.environment["ORMMA_DISABLE_COREML"] == "1" {
            return
        }
        guard let dir = CoreMLModelLocator.modelsDirectory() else { return }
        let modelURL = dir.appendingPathComponent(CoreMLModelLocator.qaReaderFilename)
        guard FileManager.default.fileExists(atPath: modelURL.path) else { return }

        let emb4URL = dir.appendingPathComponent(CoreMLModelLocator.qaReaderEmb4Filename)
        let spmURL = CoreMLModelLocator.spmVocabURL(in: dir)
        let wpURL = dir.appendingPathComponent(CoreMLModelLocator.qaVocabFilename)

        if FileManager.default.fileExists(atPath: emb4URL.path), let spmURL {
            if !CoreMLModelLocator.verifyIntegrity(
                prefixes: [CoreMLModelLocator.qaReaderFilename, CoreMLModelLocator.qaReaderEmb4Filename, spmURL.lastPathComponent],
                in: dir
            ) {
                return
            }
            do {
                let spm = try CoreMLTokenizerCache.shared.sentencePiece(at: spmURL)
                let table = try MappedEmb4Table(url: emb4URL)
                let loaded = try MLModel(contentsOf: modelURL, configuration: CoreMLModelLocator.defaultMLConfiguration())
                self.backend = .xlmr(spm, table)
                self.model = loaded
            } catch {
                self.backend = nil
                self.model = nil
            }
        } else if FileManager.default.fileExists(atPath: wpURL.path) {
            if !CoreMLModelLocator.verifyIntegrity(
                prefixes: [CoreMLModelLocator.qaReaderFilename, CoreMLModelLocator.qaVocabFilename],
                in: dir
            ) {
                return
            }
            do {
                let tok = try CoreMLTokenizerCache.shared.wordPiece(at: wpURL)
                let loaded = try MLModel(contentsOf: modelURL, configuration: CoreMLModelLocator.defaultMLConfiguration())
                self.backend = .wordPiece(tok)
                self.model = loaded
            } catch {
                self.backend = nil
                self.model = nil
            }
        }
    }

    /// Reads a passage using overlapping sliding windows (P9) with a consistent `[Document | Section]` header
    /// and returns the highest-margin extractive span (+ top candidate spans) across all windows.
    public func read(query: String, passage: String, header: String? = nil) -> SpanResult? {
        lock.lock()
        ensureLoadedLocked()
        lastUsedAt = Date()
        guard let model, let backend else {
            lock.unlock()
            return nil
        }
        lock.unlock()

        let maxWinWords: Int
        let strideWinWords: Int
        switch backend {
        case .xlmr:
            // Fit comfortably into L=256 XLM-R tokens (with query + header + subword expansion)
            maxWinWords = 125
            strideWinWords = 90
        case .wordPiece:
            maxWinWords = 170
            strideWinWords = 120
        }
        let windows = Self.slidingWindows(for: passage, maxWords: maxWinWords, strideWords: strideWinWords)
        let prefix: String
        if let h = header?.trimmingCharacters(in: .whitespacesAndNewlines), !h.isEmpty {
            prefix = h + "\n"
        } else {
            prefix = ""
        }
        let prefixCharCount = prefix.count

        var best: SpanResult?
        var mergedTopSpans: [CandidateSpan] = []
        for window in windows {
            let windowInput = prefix + window.text
            if let res = autoreleasepool(invoking: {
                runSingleWindow(
                    query: query,
                    windowText: windowInput,
                    prefixCharCount: prefixCharCount,
                    windowBaseCharOffset: window.charOffset,
                    model: model,
                    backend: backend
                )
            }) {
                mergedTopSpans.append(contentsOf: res.topSpans)
                if best == nil || res.margin > best!.margin {
                    best = res
                }
            }
        }
        guard let best else { return nil }
        let sortedMerged = mergedTopSpans
            .sorted { $0.margin > $1.margin }
            .reduce(into: [CandidateSpan]()) { acc, cand in
                let key = cand.answerText.lowercased()
                if !acc.contains(where: { $0.answerText.lowercased() == key }) {
                    acc.append(cand)
                }
            }
        return SpanResult(
            answerText: best.answerText,
            spanScore: best.spanScore,
            nullScore: best.nullScore,
            margin: best.margin,
            confidence: best.confidence,
            passageCharRange: best.passageCharRange,
            fromHeader: best.fromHeader,
            topSpans: Array(sortedMerged.prefix(6))
        )
    }

    /// Reads multiple passages with overlapping windows, draining autorelease pools per passage.
    public func readAll(query: String, passages: [(text: String, header: String?)]) -> [SpanResult?] {
        guard !passages.isEmpty else { return [] }
        return passages.map { item in
            read(query: query, passage: item.text, header: item.header)
        }
    }

    private func runSingleWindow(
        query: String,
        windowText: String,
        prefixCharCount: Int,
        windowBaseCharOffset: Int,
        model: MLModel,
        backend: Backend
    ) -> SpanResult? {
        let seqLen: Int
        let passageTokenStart: Int
        let passageTokenEnd: Int
        let passageCharOffsets: [(start: Int, end: Int)?]
        let provider: MLFeatureProvider

        switch backend {
        case .xlmr(let spm, let embTable):
            let enc = spm.encodePairForQA(
                query: query,
                passage: windowText,
                bucketLengths: [96, 160, 256]
            )
            seqLen = enc.sequenceLength
            passageTokenStart = enc.passageTokenStart
            passageTokenEnd = enc.passageTokenEnd
            passageCharOffsets = enc.passageCharOffsets
            guard passageTokenStart < passageTokenEnd else { return nil }

            guard let embedsArray = try? MLMultiArray(shape: [1, NSNumber(value: seqLen), NSNumber(value: embTable.dim)], dataType: .float32),
                  let maskArray = try? MLMultiArray(shape: [1, NSNumber(value: seqLen)], dataType: .int32),
                  let posArray = try? MLMultiArray(shape: [1, NSNumber(value: seqLen)], dataType: .int32) else {
                return nil
            }
            let embPtr = embedsArray.dataPointer.assumingMemoryBound(to: Float.self)
            embTable.fillEmbeddings(tokenIds: enc.inputIds, into: embPtr)

            let maskPtr = maskArray.dataPointer.assumingMemoryBound(to: Int32.self)
            for i in 0..<seqLen { maskPtr[i] = enc.attentionMask[i] }

            let posPtr = posArray.dataPointer.assumingMemoryBound(to: Int32.self)
            fillXLMRPositionIds(inputIds: enc.inputIds, padId: spm.padId, into: posPtr)

            guard let p = try? MLDictionaryFeatureProvider(dictionary: [
                "inputs_embeds": MLFeatureValue(multiArray: embedsArray),
                "attention_mask": MLFeatureValue(multiArray: maskArray),
                "position_ids": MLFeatureValue(multiArray: posArray)
            ]) else { return nil }
            provider = p

        case .wordPiece(let wp):
            let enc = wp.encodePairForQA(
                query: query,
                passage: windowText,
                bucketLengths: [96, 160, 256, 384]
            )
            seqLen = enc.sequenceLength
            passageTokenStart = enc.passageTokenStart
            passageTokenEnd = enc.passageTokenEnd
            passageCharOffsets = enc.passageCharOffsets
            guard passageTokenStart < passageTokenEnd else { return nil }

            guard let idsArray = try? MLMultiArray(shape: [1, NSNumber(value: seqLen)], dataType: .int32),
                  let maskArray = try? MLMultiArray(shape: [1, NSNumber(value: seqLen)], dataType: .int32),
                  let typeArray = try? MLMultiArray(shape: [1, NSNumber(value: seqLen)], dataType: .int32) else {
                return nil
            }
            let idsPtr = idsArray.dataPointer.assumingMemoryBound(to: Int32.self)
            let maskPtr = maskArray.dataPointer.assumingMemoryBound(to: Int32.self)
            let typePtr = typeArray.dataPointer.assumingMemoryBound(to: Int32.self)
            for i in 0..<seqLen {
                idsPtr[i] = enc.inputIds[i]
                maskPtr[i] = enc.attentionMask[i]
                typePtr[i] = enc.tokenTypeIds[i]
            }
            guard let p = try? MLDictionaryFeatureProvider(dictionary: [
                "input_ids": MLFeatureValue(multiArray: idsArray),
                "attention_mask": MLFeatureValue(multiArray: maskArray),
                "token_type_ids": MLFeatureValue(multiArray: typeArray)
            ]) else { return nil }
            provider = p
        }

        guard let out = try? model.prediction(from: provider),
              let startArr = out.featureValue(for: "start_logits")?.multiArrayValue,
              let endArr = out.featureValue(for: "end_logits")?.multiArrayValue,
              startArr.count >= seqLen,
              endArr.count >= seqLen else {
            return nil
        }

        var startLogits = [Double](repeating: 0, count: seqLen)
        var endLogits = [Double](repeating: 0, count: seqLen)
        if startArr.dataType == .float32 && endArr.dataType == .float32 {
            let sPtr = startArr.dataPointer.assumingMemoryBound(to: Float.self)
            let ePtr = endArr.dataPointer.assumingMemoryBound(to: Float.self)
            for i in 0..<seqLen {
                startLogits[i] = Double(sPtr[i])
                endLogits[i] = Double(ePtr[i])
            }
        } else {
            for i in 0..<seqLen {
                startLogits[i] = startArr[i].doubleValue
                endLogits[i] = endArr[i].doubleValue
            }
        }

        let nullScore = startLogits[0] + endLogits[0]
        let pStart = passageTokenStart
        let pEnd = min(passageTokenEnd, seqLen)
        let maxSpanLen = 48

        // Pick top-20 start and top-20 end positions in the passage for O(1) span search.
        var topStarts: [(idx: Int, val: Double)] = []
        var topEnds: [(idx: Int, val: Double)] = []
        topStarts.reserveCapacity(pEnd - pStart)
        topEnds.reserveCapacity(pEnd - pStart)
        for i in pStart..<pEnd {
            if passageCharOffsets[i] != nil {
                topStarts.append((i, startLogits[i]))
                topEnds.append((i, endLogits[i]))
            }
        }
        guard !topStarts.isEmpty else { return nil }
        topStarts.sort { $0.val > $1.val }
        topEnds.sort { $0.val > $1.val }
        let candStarts = topStarts.prefix(20)
        let candEnds = topEnds.prefix(20)

        let windowChars = Array(windowText)
        var candidates: [CandidateSpan] = []
        candidates.reserveCapacity(32)

        for s in candStarts {
            for e in candEnds {
                guard e.idx >= s.idx, (e.idx - s.idx) <= maxSpanLen else { continue }
                guard let sOff = passageCharOffsets[s.idx],
                      let eOff = passageCharOffsets[e.idx],
                      sOff.start >= 0, eOff.end <= windowChars.count, sOff.start < eOff.end else {
                    continue
                }
                let rawSpan = String(windowChars[sOff.start..<eOff.end])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                guard !rawSpan.isEmpty,
                      rawSpan.rangeOfCharacter(from: .alphanumerics) != nil else {
                    continue
                }
                let score = s.val + e.val
                let fromHeader = eOff.end <= prefixCharCount
                let bodyRange: Range<Int>?
                if !fromHeader {
                    let relStart = max(0, sOff.start - prefixCharCount) + windowBaseCharOffset
                    let relEnd = max(relStart, eOff.end - prefixCharCount + windowBaseCharOffset)
                    bodyRange = relStart..<relEnd
                } else {
                    bodyRange = nil
                }
                candidates.append(CandidateSpan(
                    answerText: rawSpan,
                    spanScore: score,
                    margin: score - nullScore,
                    passageCharRange: bodyRange,
                    fromHeader: fromHeader
                ))
            }
        }

        candidates.sort { $0.spanScore > $1.spanScore }
        var distinctTop: [CandidateSpan] = []
        distinctTop.reserveCapacity(6)
        for c in candidates {
            let key = c.answerText.lowercased()
            if !distinctTop.contains(where: { $0.answerText.lowercased() == key }) {
                distinctTop.append(c)
                if distinctTop.count >= 6 { break }
            }
        }

        guard let top = distinctTop.first else {
            return SpanResult(
                answerText: "",
                spanScore: -100.0,
                nullScore: nullScore,
                margin: -100.0 - nullScore,
                confidence: 0.0,
                passageCharRange: nil,
                fromHeader: false,
                topSpans: []
            )
        }

        let margin = top.margin
        let confidence = 1.0 / (1.0 + exp(-margin))

        return SpanResult(
            answerText: top.answerText,
            spanScore: top.spanScore,
            nullScore: nullScore,
            margin: margin,
            confidence: confidence,
            passageCharRange: top.passageCharRange,
            fromHeader: top.fromHeader,
            topSpans: distinctTop
        )
    }

    /// Splits a passage into overlapping word windows while recording exact character offsets (P9).
    public static func slidingWindows(
        for text: String,
        maxWords: Int = 140,
        strideWords: Int = 95
    ) -> [(text: String, charOffset: Int)] {
        let chars = Array(text)
        guard !chars.isEmpty else { return [] }
        // Locate start/end Character indices of each whitespace-delimited word.
        var wordRanges: [(start: Int, end: Int)] = []
        var i = 0
        while i < chars.count {
            while i < chars.count && chars[i].isWhitespace { i += 1 }
            if i >= chars.count { break }
            let start = i
            while i < chars.count && !chars[i].isWhitespace { i += 1 }
            wordRanges.append((start, i))
        }
        if wordRanges.count <= maxWords {
            return [(text, 0)]
        }

        var windows: [(String, Int)] = []
        var wStart = 0
        let step = max(1, strideWords)
        while wStart < wordRanges.count {
            let wEnd = min(wordRanges.count, wStart + maxWords)
            let cStart = wordRanges[wStart].start
            let cEnd = wordRanges[wEnd - 1].end
            windows.append((String(chars[cStart..<cEnd]), cStart))
            if wEnd >= wordRanges.count { break }
            wStart += step
        }
        return windows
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

        // F3: Prewarm ONLY the lightweight bi-encoder at launch (and start a periodic idle unloader);
        // keep heavier answer/rerank models lazy-loaded on first question so idle RAM stays low.
        Task.detached(priority: .utility) {
            CoreMLBiEncoder.shared.prewarm()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(120))
                CoreMLBiEncoder.shared.unloadIfIdle(olderThan: 300)
                CoreMLCrossEncoder.shared.unloadIfIdle(olderThan: 300)
                CoreMLExtractiveQAReader.shared.unloadIfIdle(olderThan: 300)
            }
        }
    }
}
