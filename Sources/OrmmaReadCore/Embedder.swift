import Accelerate
import Foundation
import NaturalLanguage

/// 100% on-device multilingual text embedder and token-level semantic aligner.
/// Uses Apple's NaturalLanguage sentence & word embeddings (cached per language)
/// plus deterministic L2-normalized subword hash projection as offline fallback.
public final class OnDeviceEmbedder: @unchecked Sendable {
    public static let shared = OnDeviceEmbedder()
    public static let lowMemoryShared = OnDeviceEmbedder(lowMemoryMode: true)

    private let lock = NSLock()
    private let lowMemoryMode: Bool
    private var primarySentenceEmbedding: NLEmbedding?
    private var primaryWordEmbedding: NLEmbedding?
    private var loadedPrimarySentence = false
    private var loadedPrimaryWord = false
    private var wordEmbeddingsByLanguage: [NLLanguage: NLEmbedding] = [:]
    private var wordEmbeddingUnavailable: Set<NLLanguage> = []
    private var sentenceEmbeddingsByLanguage: [NLLanguage: NLEmbedding] = [:]
    private var sentenceEmbeddingUnavailable: Set<NLLanguage> = []
    private var wordVectorCache: [String: [Float]] = [:]
    private var sentenceVectorCache: [String: [Float]] = [:]
    private var docTokenVecCache: [String: (docFolded: String, docTokenSet: Set<String>, docStemSet: Set<String>, docVecs: [(token: String, vec: [Float])])] = [:]
    private let fallbackDimensions = 256

    public var usesNeuralBiEncoder: Bool {
        CoreMLBiEncoder.shared.isAvailable
    }

    public var usesMultilingualNeuralBiEncoder: Bool {
        CoreMLBiEncoder.shared.isMultilingual
    }

    public var backendDescription: String {
        if CoreMLBiEncoder.shared.isAvailable {
            return CoreMLBiEncoder.shared.displayName
        } else if ensurePrimarySentenceEmbeddingLockedIfNeeded() != nil {
            return "Apple NaturalLanguage Sentence Embedding (On-Device)"
        } else if !lowMemoryMode, ensurePrimaryWordEmbeddingLockedIfNeeded() != nil {
            return "Apple NaturalLanguage Word Embedding (On-Device)"
        } else {
            return "On-Device Subword Semantic Projection"
        }
    }

    public var modelIdentifier: String {
        if CoreMLBiEncoder.shared.isAvailable {
            return CoreMLBiEncoder.shared.modelId
        } else if ensurePrimarySentenceEmbeddingLockedIfNeeded() != nil {
            return "apple.nl.sentence.en"
        } else if !lowMemoryMode, ensurePrimaryWordEmbeddingLockedIfNeeded() != nil {
            return "apple.nl.word.en"
        } else {
            return "ormma.subword.hash.v1"
        }
    }

    public var embeddingDimension: Int {
        if CoreMLBiEncoder.shared.isAvailable {
            return CoreMLBiEncoder.dimension
        } else if let sent = ensurePrimarySentenceEmbeddingLockedIfNeeded() {
            return sent.dimension
        } else if !lowMemoryMode, let word = ensurePrimaryWordEmbeddingLockedIfNeeded() {
            return word.dimension
        } else {
            return fallbackDimensions
        }
    }

    public init(lowMemoryMode: Bool = false) {
        self.lowMemoryMode = lowMemoryMode
    }

    private func ensurePrimarySentenceEmbeddingLockedIfNeeded() -> NLEmbedding? {
        lock.lock()
        defer { lock.unlock() }
        return primarySentenceEmbeddingLocked()
    }

    private func ensurePrimaryWordEmbeddingLockedIfNeeded() -> NLEmbedding? {
        lock.lock()
        defer { lock.unlock() }
        return primaryWordEmbeddingLocked()
    }

    private func primarySentenceEmbeddingLocked() -> NLEmbedding? {
        if loadedPrimarySentence { return primarySentenceEmbedding }
        loadedPrimarySentence = true
        let enSent = NLEmbedding.sentenceEmbedding(for: .english)
        primarySentenceEmbedding = enSent
        if let enSent { sentenceEmbeddingsByLanguage[.english] = enSent }
        return enSent
    }

    private func primaryWordEmbeddingLocked() -> NLEmbedding? {
        guard !lowMemoryMode else { return nil }
        if loadedPrimaryWord { return primaryWordEmbedding }
        loadedPrimaryWord = true
        let enWord = NLEmbedding.wordEmbedding(for: .english)
        primaryWordEmbedding = enWord
        if let enWord { wordEmbeddingsByLanguage[.english] = enWord }
        return enWord
    }

    /// Detects dominant language on-device (defaults to `.english` for short/ambiguous snippets).
    public static func detectLanguage(for text: String) -> NLLanguage {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        return recognizer.dominantLanguage ?? .english
    }

    /// Produces a fixed-dimension L2-normalized passage vector suitable for the contiguous int8 vector index.
    public func embed(_ text: String) -> [Float] {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return [] }

        if let neural = CoreMLBiEncoder.shared.embedPassage(cleaned) {
            return neural
        }
        return embedFallback(cleaned)
    }

    /// Single canonical passage embedding input builder shared by both inline parsing and Phase-2 deferred embedding
    /// so a file always gets the exact same vector regardless of batch size (F5 correctness fix).
    public static func contextualEmbedInput(
        title: String,
        kind: SourceKind,
        heading: String?,
        author: String?,
        extraMeta: String? = nil,
        text: String
    ) -> String {
        var meta: [String] = ["Document: \(title)", "Type: \(kind.singularName)"]
        if let heading, !heading.isEmpty, heading.caseInsensitiveCompare(title) != .orderedSame {
            meta.append("Section: \(heading)")
        }
        if let author, !author.isEmpty {
            meta.append("Author: \(author)")
        }
        if let extraMeta, !extraMeta.isEmpty {
            meta.append(extraMeta)
        }
        return "[\(meta.joined(separator: " | "))]\n\(text)"
    }

    /// Batches multiple passages through CoreML's native batch scheduler (P1-6), falling back per-item if CoreML is unavailable.
    public func embedBatch(_ texts: [String]) -> [[Float]] {
        guard !texts.isEmpty else { return [] }
        if CoreMLBiEncoder.shared.isAvailable {
            let neuralResults = CoreMLBiEncoder.shared.embedPassages(texts)
            return texts.enumerated().map { idx, raw in
                let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !cleaned.isEmpty else { return [] }
                if idx < neuralResults.count, let vec = neuralResults[idx] {
                    return vec
                }
                return embedFallback(cleaned)
            }
        }
        return texts.map { embed($0) }
    }

    private func embedFallback(_ cleaned: String) -> [Float] {

        lock.lock()
        defer { lock.unlock() }

        if let primarySent = primarySentenceEmbeddingLocked(),
           let raw = primarySent.vector(for: String(cleaned.prefix(1000))) {
            return Self.normalize(raw.map { Float($0) })
        }

        if let primaryWord = primaryWordEmbeddingLocked() {
            let tokens = TextTokenizer.contentTokens(from: cleaned)
            if !tokens.isEmpty {
                var accum: [Double]?
                var count = 0
                for token in tokens.prefix(120) {
                    if let vec = primaryWord.vector(for: token) {
                        if accum == nil {
                            accum = vec
                        } else if accum!.count == vec.count {
                            for i in 0..<vec.count { accum![i] += vec[i] }
                        }
                        count += 1
                    }
                }
                if let accum, count > 0 {
                    return Self.normalize(accum.map { Float($0 / Double(count)) })
                }
            }
        }

        return Self.hashProjection(for: cleaned, dimensions: fallbackDimensions)
    }

    /// Produces an asymmetric query embedding (applies BGE retrieval query instruction when CoreML Bi-Encoder is active).
    public func embedQuery(_ query: String) -> [Float] {
        let cleaned = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return [] }
        if let neural = CoreMLBiEncoder.shared.embedQuery(cleaned) {
            return neural
        }
        return embed(cleaned)
    }

    /// Computes sentence-to-sentence semantic similarity using the best on-device model for `language`.
    public func sentenceSimilarity(_ a: String, _ b: String, language: NLLanguage = .english) -> Double {
        let ca = String(a.trimmingCharacters(in: .whitespacesAndNewlines).prefix(500))
        let cb = String(b.trimmingCharacters(in: .whitespacesAndNewlines).prefix(500))
        guard !ca.isEmpty, !cb.isEmpty else { return 0.0 }

        lock.lock()
        let na = cachedSentenceVectorLocked(ca, language: language)
        let nb = cachedSentenceVectorLocked(cb, language: language)
        lock.unlock()

        if let na, let nb {
            return max(0.0, Self.cosineSimilarity(na, nb))
        }
        let ha = Self.hashProjection(for: ca, dimensions: fallbackDimensions)
        let hb = Self.hashProjection(for: cb, dimensions: fallbackDimensions)
        return max(0.0, Self.cosineSimilarity(ha, hb))
    }

    /// ColBERT-style token-level MaxSim alignment between query tokens and document text.
    /// Personal names (`strictLexicalTokens`) are never fuzzy-matched across embeddings so Person A never matches Person B.
    public func maxSimAlignment(
        queryTokens: [String],
        strictLexicalTokens: Set<String> = [],
        documentText: String,
        language: NLLanguage = .english
    ) -> (meanSim: Double, minSim: Double, perToken: [(token: String, maxSim: Double)]) {
        guard !queryTokens.isEmpty else { return (0, 0, []) }
        let docCacheKey = "\(language.rawValue)|\(documentText.count)|\(Self.fnv1a(documentText))"

        lock.lock()
        let cachedDoc: (docFolded: String, docTokenSet: Set<String>, docStemSet: Set<String>, docVecs: [(token: String, vec: [Float])])
        if let existing = docTokenVecCache[docCacheKey] {
            cachedDoc = existing
        } else {
            let docLower = documentText.lowercased()
            let docFolded = IndexCryptoStore.foldToken(docLower)
            let docTokensRaw = TextTokenizer.allTokens(from: docLower)
            let docTokenSet = Set(docTokensRaw.map { IndexCryptoStore.foldToken($0) })
            let docStemSet = Set(docTokenSet.map { TextTokenizer.stem($0) })
            let docContentTokens = Array(Set(TextTokenizer.contentTokens(from: docLower))).prefix(120)

            var docVecs: [(token: String, vec: [Float])] = []
            if !lowMemoryMode {
                docVecs.reserveCapacity(docContentTokens.count)
                for dt in docContentTokens where dt.count >= 2 {
                    if let norm = cachedWordVectorLocked(dt, language: language), !norm.isEmpty {
                        docVecs.append((dt, norm))
                    }
                }
            }
            cachedDoc = (docFolded, docTokenSet, docStemSet, docVecs)
            if docTokenVecCache.count > 256 {
                docTokenVecCache.removeAll(keepingCapacity: true)
            }
            docTokenVecCache[docCacheKey] = cachedDoc
        }

        let docFolded = cachedDoc.docFolded
        let docTokenSet = cachedDoc.docTokenSet
        let docStemSet = cachedDoc.docStemSet
        let docVecs = cachedDoc.docVecs

        var perToken: [(String, Double)] = []
        perToken.reserveCapacity(queryTokens.count)

        for rawQ in queryTokens {
            let qFold = IndexCryptoStore.foldToken(rawQ)
            let qStem = TextTokenizer.stem(qFold)

            // Exact, stem, or shared morphological root (e.g., fertilizer <-> fertilize, misters <-> misting)
            if docTokenSet.contains(qFold) || docStemSet.contains(qStem)
                || (qFold.count >= 4 && docFolded.contains(qFold))
                || (!strictLexicalTokens.contains(qFold) && qFold.rangeOfCharacter(from: .decimalDigits) == nil && sharesMorphologicalRoot(qFold, withAnyIn: docTokenSet)) {
                perToken.append((rawQ, 1.0))
                continue
            }

            // Personal names / numeric codes require exact lexical presence (never fuzzy-match across names/IDs)
            if strictLexicalTokens.contains(qFold) || qFold.rangeOfCharacter(from: .decimalDigits) != nil {
                perToken.append((rawQ, 0.0))
                continue
            }

            // On-device word-embedding MaxSim across all content words in the candidate passage
            var best = 0.0
            if !docVecs.isEmpty, let qNorm = cachedWordVectorLocked(qFold, language: language), !qNorm.isEmpty {
                for (_, dVec) in docVecs {
                    let sim = Self.cosineSimilarity(qNorm, dVec)
                    if sim > best { best = sim }
                }
            }
            perToken.append((rawQ, max(0.0, best)))
        }
        lock.unlock()

        let sims = perToken.map(\.1)
        let mean = sims.reduce(0, +) / Double(sims.count)
        let minVal = sims.min() ?? 0.0
        return (mean, minVal, perToken)
    }

    private func sharesMorphologicalRoot(_ queryToken: String, withAnyIn docTokens: Set<String>) -> Bool {
        func derivationalRoot(_ s: String) -> String {
            if s.count >= 6 && s.hasSuffix("ers") { return String(s.dropLast(3)) }
            if s.count >= 5 && s.hasSuffix("er") { return String(s.dropLast(2)) }
            if s.count >= 6 && s.hasSuffix("ing") { return String(s.dropLast(3)) }
            return s
        }
        guard queryToken.count >= 5 else { return false }
        let qRoot = derivationalRoot(queryToken)
        let prefixLen = min(queryToken.count - 1, max(4, Int(Double(queryToken.count) * 0.72)))
        let qPrefix = queryToken.prefix(prefixLen)
        for dt in docTokens where dt.count >= 4 {
            if dt.hasPrefix(qPrefix) {
                return true
            }
            if qRoot.count >= 4 && (dt.hasPrefix(qRoot) || derivationalRoot(dt) == qRoot) {
                return true
            }
            if dt.count >= 5 {
                let dPrefixLen = min(dt.count - 1, max(4, Int(Double(dt.count) * 0.72)))
                if queryToken.hasPrefix(dt.prefix(dPrefixLen)) {
                    return true
                }
            }
        }
        return false
    }

    /// Returns cosine similarity between two words if BOTH exist in the on-device word embedding vocabulary;
    /// returns `nil` if either word is out-of-vocabulary (e.g. technical jargon, proper nouns, or acronyms).
    public func knownWordPairSimilarity(_ a: String, _ b: String, language: NLLanguage = .english) -> Double? {
        let fa = IndexCryptoStore.foldToken(a)
        let fb = IndexCryptoStore.foldToken(b)
        if fa == fb { return 1.0 }
        lock.lock()
        defer { lock.unlock() }
        guard let va = cachedWordVectorLocked(fa, language: language), !va.isEmpty,
              let vb = cachedWordVectorLocked(fb, language: language), !vb.isEmpty else {
            return nil
        }
        return max(0.0, Self.cosineSimilarity(va, vb))
    }

    private func cachedWordVectorLocked(_ token: String, language: NLLanguage) -> [Float]? {
        guard !lowMemoryMode else { return nil }
        let key = "\(language.rawValue)|\(token)"
        if let cached = wordVectorCache[key] {
            return cached.isEmpty ? nil : cached
        }
        if wordVectorCache.count > 12_000 {
            wordVectorCache.removeAll(keepingCapacity: true)
        }
        // Do NOT fall back to English word embeddings for non-English text when a native model is absent.
        let wordModel: NLEmbedding? = (language == .english)
            ? primaryWordEmbeddingLocked()
            : wordEmbeddingLocked(for: language)
        guard let wordModel else {
            wordVectorCache[key] = []
            return nil
        }
        if let raw = wordModel.vector(for: token) {
            let norm = Self.normalize(raw.map { Float($0) })
            wordVectorCache[key] = norm
            return norm
        }
        wordVectorCache[key] = []
        return nil
    }

    private func cachedSentenceVectorLocked(_ text: String, language: NLLanguage) -> [Float]? {
        let key = "\(language.rawValue)|\(text)"
        if let cached = sentenceVectorCache[key] {
            return cached.isEmpty ? nil : cached
        }
        if sentenceVectorCache.count > 2_500 {
            sentenceVectorCache.removeAll(keepingCapacity: true)
        }
        // Do NOT fall back to English sentence embeddings for non-English text; let caller use language-neutral subword projection.
        let model: NLEmbedding? = (language == .english)
            ? primarySentenceEmbeddingLocked()
            : sentenceEmbeddingLocked(for: language)
        guard let model else {
            sentenceVectorCache[key] = []
            return nil
        }
        if let raw = model.vector(for: text) {
            let norm = Self.normalize(raw.map { Float($0) })
            sentenceVectorCache[key] = norm
            return norm
        }
        sentenceVectorCache[key] = []
        return nil
    }

    /// Returns tightly related on-device word-embedding neighbors via Apple NaturalLanguage
    /// (zero hardcoded synonyms — strictly model-driven).
    public func relatedQueryTerms(for word: String, language: NLLanguage = .english) -> [String] {
        guard !lowMemoryMode else { return [] }
        let q = word.lowercased()
        guard q.count >= 3 else { return [] }
        lock.lock()
        defer { lock.unlock() }
        let wordModel: NLEmbedding? = (language == .english)
            ? primaryWordEmbeddingLocked()
            : wordEmbeddingLocked(for: language)
        guard let wordModel else { return [] }
        var neighbors: [String] = []
        wordModel.enumerateNeighbors(for: q, maximumCount: 2, distanceType: .cosine) { neighbor, distance in
            if distance <= 0.36, neighbor.count >= 3, neighbor.allSatisfy(\.isLetter) {
                neighbors.append(neighbor.lowercased())
            }
            return true
        }
        return neighbors
    }

    private func sentenceEmbeddingLocked(for language: NLLanguage) -> NLEmbedding? {
        if let cached = sentenceEmbeddingsByLanguage[language] { return cached }
        if sentenceEmbeddingUnavailable.contains(language) { return nil }
        if let loaded = NLEmbedding.sentenceEmbedding(for: language) {
            sentenceEmbeddingsByLanguage[language] = loaded
            return loaded
        }
        sentenceEmbeddingUnavailable.insert(language)
        return nil
    }

    private func wordEmbeddingLocked(for language: NLLanguage) -> NLEmbedding? {
        guard !lowMemoryMode else { return nil }
        if let cached = wordEmbeddingsByLanguage[language] { return cached }
        if wordEmbeddingUnavailable.contains(language) { return nil }
        if let loaded = NLEmbedding.wordEmbedding(for: language) {
            wordEmbeddingsByLanguage[language] = loaded
            return loaded
        }
        wordEmbeddingUnavailable.insert(language)
        return nil
    }

    public static func cosineSimilarity(_ a: [Float], _ b: [Float]) -> Double {
        guard !a.isEmpty, a.count == b.count else { return 0.0 }
        var dot: Float = 0
        vDSP_dotpr(a, 1, b, 1, &dot, vDSP_Length(a.count))
        if dot.isNaN || dot.isInfinite { return 0.0 }
        return Double(max(-1.0, min(1.0, dot)))
    }

    public static func normalize(_ vector: [Float]) -> [Float] {
        guard !vector.isEmpty else { return [] }
        var sumSquares: Float = 0
        vDSP_svesq(vector, 1, &sumSquares, vDSP_Length(vector.count))
        let norm = sqrt(sumSquares)
        guard norm > 1e-8 else { return vector }
        var divisor = norm
        var out = [Float](repeating: 0, count: vector.count)
        vDSP_vsdiv(vector, 1, &divisor, &out, 1, vDSP_Length(vector.count))
        return out
    }

    private static func hashProjection(for text: String, dimensions: Int) -> [Float] {
        var vector = [Float](repeating: 0, count: dimensions)
        let tokens = TextTokenizer.contentTokens(from: text)
        guard !tokens.isEmpty else { return vector }

        for token in tokens {
            let stemmed = TextTokenizer.stem(token)
            let h1 = fnv1a(stemmed)
            let idx1 = Int(h1 % UInt64(dimensions))
            let sign1: Float = ((h1 >> 63) == 0) ? 1.0 : -1.0
            vector[idx1] += sign1 * 1.5

            let padded = "_\(token)_"
            let chars = Array(padded)
            if chars.count >= 3 {
                for i in 0...(chars.count - 3) {
                    let gram = String(chars[i..<(i + 3)])
                    let h = fnv1a(gram)
                    let idx = Int(h % UInt64(dimensions))
                    let sign: Float = ((h >> 63) == 0) ? 1.0 : -1.0
                    vector[idx] += sign * 0.45
                }
            }
        }
        return normalize(vector)
    }

    private static func fnv1a(_ str: String) -> UInt64 {
        var hash: UInt64 = 14695981039346656037
        for byte in str.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        return hash
    }
}

public enum TextTokenizer {
    public static let stopWords: Set<String> = [
        "a", "an", "and", "are", "as", "at", "be", "been", "being", "by",
        "can", "could", "did", "do", "does", "done", "for", "from", "get",
        "got", "had", "has", "have", "he", "her", "here", "hers", "him",
        "his", "how", "i", "if", "in", "into", "is", "it", "its", "just",
        "let", "may", "me", "might", "more", "most", "my", "no", "not",
        "now", "of", "on", "one", "only", "or", "our", "out", "over",
        "said", "say", "says", "she", "should", "so", "some", "still",
        "such", "tell", "than", "that", "the", "their", "them", "then",
        "there", "these", "they", "this", "those", "through", "to", "too",
        "under", "up", "us", "use", "used", "very", "was", "we", "were",
        "what", "when", "where", "which", "while", "who", "whom", "why",
        "will", "with", "would", "you", "your", "about", "any", "all",
        "every", "much", "many", "must", "shall", "during", "within", "without", "per",
        "also", "anything", "something", "nothing", "notes", "file", "files",
        "doc", "docs", "document", "documents", "email", "emails", "pdf",
        "pdfs", "find", "show", "give", "know", "remember", "mentioned",
        "mention", "talk", "talked", "wrote", "write", "written", "library",
        // Common European function words so non-English queries focus on content words
        "der", "die", "das", "den", "dem", "des", "ein", "eine", "einen", "einem", "einer", "und", "oder", "ist", "sind", "war", "wird", "werden", "hat", "haben", "kann", "muss", "soll", "wie", "viel", "viele", "was", "wer", "wo", "wann", "warum", "welche", "welcher", "welches", "für", "fur", "mit", "von", "zu", "zum", "zur", "im", "am", "ab", "an", "auf", "um", "nach", "bei", "aus", "pro", "über", "unter", "durch", "nicht", "auch", "noch", "nur",
        "le", "la", "les", "un", "une", "de", "du", "des", "au", "aux", "et", "ou", "est", "sont", "dans", "pour", "avec", "sur", "par", "que", "qui", "quel", "quelle", "quels", "quelles", "quand", "combien", "comment", "pourquoi", "à", "ce", "cette", "ces", "se", "doit", "doivent", "son", "sa", "ses", "entrent",
        "el", "los", "las", "una", "unos", "unas", "al", "del", "en", "por", "para", "con", "sin", "sobre", "desde", "hasta", "cada", "es", "son", "qué", "quién", "quien", "cuándo", "cuando", "cuánto", "cuanto", "cuántos", "cuantos", "cuánta", "cuántas", "cómo", "como", "dónde", "donde", "cuál", "cual"
    ]

    public static func allTokens(from text: String) -> [String] {
        // Normalize curly apostrophes/quotes to ASCII straight apostrophe so "Sarah’s" and "Sarah's" match identically (P1-6).
        let normalized = text
            .replacingOccurrences(of: "\u{2019}", with: "'")
            .replacingOccurrences(of: "\u{2018}", with: "'")
            .lowercased()

        // Fast check for CJK / Kana / Hangul / Thai scripts that lack spaces between words.
        let hasNonSpacedScript = normalized.unicodeScalars.contains { scalar in
            let v = scalar.value
            return (0x3040...0x30FF).contains(v) // Hiragana / Katakana
                || (0x3400...0x9FFF).contains(v) // CJK Unified Ideographs
                || (0xAC00...0xD7AF).contains(v) // Hangul
                || (0x0E00...0x0E7F).contains(v) // Thai
        }

        if hasNonSpacedScript {
            let nlTokenizer = NLTokenizer(unit: .word)
            nlTokenizer.string = normalized
            var tokens: [String] = []
            nlTokenizer.enumerateTokens(in: normalized.startIndex..<normalized.endIndex) { range, _ in
                let raw = String(normalized[range]).trimmingCharacters(in: CharacterSet(charactersIn: "'-"))
                if !raw.isEmpty {
                    emitTokenWithParts(raw, into: &tokens)
                }
                return true
            }
            return tokens
        }

        var tokens: [String] = []
        var current = ""
        for scalar in normalized.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) || scalar == "'" || scalar == "-" {
                current.unicodeScalars.append(scalar)
            } else if !current.isEmpty {
                let trimmed = current.trimmingCharacters(in: CharacterSet(charactersIn: "'-"))
                if !trimmed.isEmpty {
                    emitTokenWithParts(trimmed, into: &tokens)
                }
                current = ""
            }
        }
        if !current.isEmpty {
            let trimmed = current.trimmingCharacters(in: CharacterSet(charactersIn: "'-"))
            if !trimmed.isEmpty {
                emitTokenWithParts(trimmed, into: &tokens)
            }
        }
        return tokens
    }

    private static func emitTokenWithParts(_ token: String, into tokens: inout [String]) {
        // Strip possessive "'s" cleanly so phrase tokens align regardless of apostrophe style
        var base = token
        if base.hasSuffix("'s") && base.count > 3 {
            base = String(base.dropLast(2))
        }
        guard !base.isEmpty else { return }

        // For hyphenated compounds (e.g. "multi-tenant", "cross-laminated"), emit component parts
        // (and preserve alphanumeric model/ID codes like "NO-88412" intact as well).
        if base.contains("-") {
            let parts = base.split(separator: "-").map(String.init).filter { !$0.isEmpty }
            let hasDigit = base.rangeOfCharacter(from: .decimalDigits) != nil
            if parts.count >= 2 && !hasDigit {
                for p in parts {
                    tokens.append(p)
                }
                return
            }
            tokens.append(base)
            if parts.count >= 2 {
                for p in parts where p.count >= 2 {
                    tokens.append(p)
                }
            }
            return
        }

        tokens.append(base)
    }

    public static func contentTokens(from text: String) -> [String] {
        let tokens = allTokens(from: text)
        let filtered = tokens.filter { token in
            guard token.count >= 2 else { return false }
            return !stopWords.contains(token)
        }
        return filtered.isEmpty ? tokens.filter { $0.count >= 2 } : filtered
    }

    /// Standard Porter-style morphological stemmer (Step 1a, 1b, 1c, 5a) so every inflected form
    /// (e.g. balance/balances/balanced/balancing, service/services/serviced, decision/decisions,
    /// policy/policies, box/boxes, note/notes/noted) maps to ONE identical canonical token.
    public static func stem(_ word: String) -> String {
        var w = word.lowercased()
        if (w.hasSuffix("'s") || w.hasSuffix("’s")) && w.count > 3 {
            w = String(w.dropLast(2))
        }
        guard w.count >= 3 else { return w }
        // Only stem alphabetic words (preserve model numbers, codes, dates verbatim).
        guard w.unicodeScalars.allSatisfy({ CharacterSet.letters.contains($0) }) else {
            return w
        }

        var chars = Array(w)

        func isConsonant(_ arr: [Character], _ i: Int) -> Bool {
            switch arr[i] {
            case "a", "e", "i", "o", "u": return false
            case "y": return i == 0 ? true : !isConsonant(arr, i - 1)
            default: return true
            }
        }

        func measure(_ arr: [Character], upTo end: Int) -> Int {
            var m = 0
            var i = 0
            while i < end && isConsonant(arr, i) { i += 1 }
            while i < end {
                while i < end && !isConsonant(arr, i) { i += 1 }
                if i >= end { break }
                m += 1
                while i < end && isConsonant(arr, i) { i += 1 }
            }
            return m
        }

        func hasVowel(_ arr: [Character], upTo end: Int) -> Bool {
            for i in 0..<end where !isConsonant(arr, i) { return true }
            return false
        }

        func endsWithDoubleConsonant(_ arr: [Character]) -> Bool {
            let n = arr.count
            guard n >= 2 else { return false }
            return arr[n - 1] == arr[n - 2] && isConsonant(arr, n - 1)
        }

        func endsWithCVC(_ arr: [Character], upTo end: Int) -> Bool {
            guard end >= 3 else { return false }
            let last = arr[end - 1]
            if last == "w" || last == "x" || last == "y" { return false }
            return isConsonant(arr, end - 1) && !isConsonant(arr, end - 2) && isConsonant(arr, end - 3)
        }

        func hasSuffix(_ arr: [Character], _ suffix: [Character]) -> Bool {
            guard arr.count >= suffix.count else { return false }
            let offset = arr.count - suffix.count
            for i in 0..<suffix.count where arr[offset + i] != suffix[i] { return false }
            return true
        }

        // Step 1a: Plurals
        if hasSuffix(chars, ["s", "s", "e", "s"]) {
            chars.removeLast(2)
        } else if hasSuffix(chars, ["i", "e", "s"]) && chars.count >= 4 {
            chars.removeLast(2) // -> ends in "i" (matches Step 1c on -y)
        } else if hasSuffix(chars, ["s", "s"]) || hasSuffix(chars, ["u", "s"]) || hasSuffix(chars, ["i", "s"]) {
            // keep intact (address, glass, focus, status, basis)
        } else if (hasSuffix(chars, ["c", "h", "e", "s"]) || hasSuffix(chars, ["s", "h", "e", "s"])
                   || hasSuffix(chars, ["x", "e", "s"]) || hasSuffix(chars, ["z", "e", "s"])) && chars.count >= 4 {
            chars.removeLast(2) // matches -> match, boxes -> box, dishes -> dish
        } else if chars.last == "s" && chars.count > 3 && hasVowel(chars, upTo: chars.count - 1) {
            chars.removeLast(1) // balances -> balance, services -> service, decisions -> decision
        }

        // Step 1b: Past & progressive (-ed, -ing)
        var didStripEdOrIng = false
        if hasSuffix(chars, ["e", "e", "d"]) {
            if measure(chars, upTo: chars.count - 3) > 0 {
                chars.removeLast(1)
            }
        } else if hasSuffix(chars, ["e", "d"]) && chars.count >= 4 && hasVowel(chars, upTo: chars.count - 2) {
            chars.removeLast(2)
            didStripEdOrIng = true
        } else if hasSuffix(chars, ["i", "n", "g"]) && chars.count >= 5 && hasVowel(chars, upTo: chars.count - 3) {
            chars.removeLast(3)
            didStripEdOrIng = true
        }

        if didStripEdOrIng {
            if hasSuffix(chars, ["a", "t"]) || hasSuffix(chars, ["b", "l"]) || hasSuffix(chars, ["i", "z"]) {
                chars.append("e")
            } else if endsWithDoubleConsonant(chars),
                      let last = chars.last,
                      last != "l" && last != "s" && last != "z" {
                chars.removeLast(1)
            } else if measure(chars, upTo: chars.count) == 1 && endsWithCVC(chars, upTo: chars.count) {
                chars.append("e")
            }
        }

        // Step 1c: Terminal y -> i when stem contains a vowel (policy/policies -> polici)
        if chars.last == "y" && chars.count >= 4 && hasVowel(chars, upTo: chars.count - 1) {
            chars[chars.count - 1] = "i"
        }

        // Step 5a: Normalize silent terminal 'e' so balance/balances/balanced/balancing -> balanc,
        // service/services/serviced -> servic, while short CVC stems (note/file/date/price) stay intact.
        if chars.last == "e" && chars.count >= 4 {
            let stemLen = chars.count - 1
            let m = measure(chars, upTo: stemLen)
            if m > 1 || (m == 1 && !endsWithCVC(chars, upTo: stemLen)) {
                chars.removeLast(1)
            }
        }

        return String(chars)
    }

    public static func extractQuotedPhrases(from query: String) -> [String] {
        var phrases: [String] = []
        let pattern = #""([^"]{2,})""#
        if let regex = try? NSRegularExpression(pattern: pattern) {
            let range = NSRange(query.startIndex..<query.endIndex, in: query)
            for match in regex.matches(in: query, range: range) {
                if let r = Range(match.range(at: 1), in: query) {
                    let phrase = String(query[r]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !phrase.isEmpty {
                        phrases.append(phrase)
                    }
                }
            }
        }
        return phrases
    }

    public static func splitSentences(_ text: String) -> [String] {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = trimmed
        var sentences: [String] = []
        tokenizer.enumerateTokens(in: trimmed.startIndex..<trimmed.endIndex) { range, _ in
            let s = trimmed[range]
                .replacingOccurrences(of: "\n", with: " ")
                .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if s.count >= 12 {
                sentences.append(s)
            }
            return true
        }
        return sentences.isEmpty ? [trimmed] : sentences
    }
}
