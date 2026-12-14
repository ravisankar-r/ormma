import Foundation

/// Pure-Swift BERT WordPiece tokenizer (`bert-base-uncased` compatible, zero third-party dependencies).
/// Handles lowercasing, diacritic stripping, CJK character isolation, punctuation splitting,
/// and greedy longest-match-first `##` subword segmentation.
public final class WordPieceTokenizer: @unchecked Sendable {
    public let vocab: [String: Int32]
    public let clsId: Int32
    public let sepId: Int32
    public let padId: Int32
    public let unkId: Int32
    private let maxWordLength = 100

    public init(vocabURL: URL) throws {
        let raw = try String(contentsOf: vocabURL, encoding: .utf8)
        var map: [String: Int32] = [:]
        map.reserveCapacity(32_000)
        var idx: Int32 = 0
        raw.enumerateLines { line, _ in
            map[line] = idx
            idx += 1
        }
        guard map.count > 1000 else {
            throw NSError(domain: "WordPieceTokenizer", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid vocab file at \(vocabURL.path)"])
        }
        self.vocab = map
        self.padId = map["[PAD]"] ?? 0
        self.unkId = map["[UNK]"] ?? 100
        self.clsId = map["[CLS]"] ?? 101
        self.sepId = map["[SEP]"] ?? 102
    }

    public func tokenizeToIds(_ text: String, maxTokens: Int = 512) -> [Int32] {
        guard !text.isEmpty, maxTokens > 0 else { return [] }
        let basicTokens = basicTokenize(text)
        var ids: [Int32] = []
        ids.reserveCapacity(min(maxTokens, basicTokens.count * 2))

        for token in basicTokens {
            if ids.count >= maxTokens { break }
            if let direct = vocab[token] {
                ids.append(direct)
                continue
            }
            let pieces = wordPieceSplit(token)
            for p in pieces {
                if ids.count >= maxTokens { break }
                ids.append(p)
            }
        }
        return ids
    }

    public struct SingleEncoding: Sendable {
        public let inputIds: [Int32]
        public let attentionMask: [Int32]
        public let sequenceLength: Int
    }

    public struct PairEncoding: Sendable {
        public let inputIds: [Int32]
        public let attentionMask: [Int32]
        public let tokenTypeIds: [Int32]
        public let sequenceLength: Int
    }

    public struct QAPairEncoding: Sendable {
        public let inputIds: [Int32]
        public let attentionMask: [Int32]
        public let tokenTypeIds: [Int32]
        public let sequenceLength: Int
        /// Start index of the first passage token in `inputIds`.
        public let passageTokenStart: Int
        /// Exclusive end index of the passage tokens in `inputIds`.
        public let passageTokenEnd: Int
        /// Exact UTF-16/Unicode character ranges `(startOffset, endOffset)` inside the original `passage`
        /// corresponding to each token index in `0..<sequenceLength` (`nil` for query/special/pad tokens).
        public let passageCharOffsets: [(start: Int, end: Int)?]
    }

    public func encodeSingle(
        _ text: String,
        bucketLengths: [Int] = [64, 128, 256]
    ) -> SingleEncoding {
        let maxLen = bucketLengths.last ?? 256
        let contentBudget = max(1, maxLen - 2)
        let tokens = tokenizeToIds(text, maxTokens: contentBudget)
        let needed = tokens.count + 2
        let seqLen = bucketLengths.first(where: { $0 >= needed }) ?? maxLen

        var inputIds = [Int32](repeating: padId, count: seqLen)
        var attentionMask = [Int32](repeating: 0, count: seqLen)

        inputIds[0] = clsId
        attentionMask[0] = 1
        let copyCount = min(tokens.count, seqLen - 2)
        for i in 0..<copyCount {
            inputIds[i + 1] = tokens[i]
            attentionMask[i + 1] = 1
        }
        inputIds[copyCount + 1] = sepId
        attentionMask[copyCount + 1] = 1

        return SingleEncoding(inputIds: inputIds, attentionMask: attentionMask, sequenceLength: seqLen)
    }

    public func encodePair(
        query: String,
        passage: String,
        bucketLengths: [Int] = [128, 256, 384]
    ) -> PairEncoding {
        let maxLen = bucketLengths.last ?? 384
        let maxQueryTokens = min(96, maxLen / 3)
        let qTokens = tokenizeToIds(query, maxTokens: maxQueryTokens)
        let passageBudget = max(16, maxLen - 3 - qTokens.count)
        let pTokens = tokenizeToIds(passage, maxTokens: passageBudget)

        let needed = qTokens.count + pTokens.count + 3
        let seqLen = bucketLengths.first(where: { $0 >= needed }) ?? maxLen

        var inputIds = [Int32](repeating: padId, count: seqLen)
        var attentionMask = [Int32](repeating: 0, count: seqLen)
        var tokenTypeIds = [Int32](repeating: 0, count: seqLen)

        var pos = 0
        inputIds[pos] = clsId
        attentionMask[pos] = 1
        tokenTypeIds[pos] = 0
        pos += 1

        let qCopy = min(qTokens.count, max(0, seqLen - 3))
        for i in 0..<qCopy {
            inputIds[pos] = qTokens[i]
            attentionMask[pos] = 1
            tokenTypeIds[pos] = 0
            pos += 1
        }

        inputIds[pos] = sepId
        attentionMask[pos] = 1
        tokenTypeIds[pos] = 0
        pos += 1

        let pCopy = min(pTokens.count, max(0, seqLen - pos - 1))
        for i in 0..<pCopy {
            inputIds[pos] = pTokens[i]
            attentionMask[pos] = 1
            tokenTypeIds[pos] = 1
            pos += 1
        }

        if pos < seqLen {
            inputIds[pos] = sepId
            attentionMask[pos] = 1
            tokenTypeIds[pos] = 1
        }

        return PairEncoding(
            inputIds: inputIds,
            attentionMask: attentionMask,
            tokenTypeIds: tokenTypeIds,
            sequenceLength: seqLen
        )
    }

    /// Encodes `(query, passage)` for extractive SQuAD 2.0 QA while preserving exact character offset ranges
    /// in the original `passage` for every passage token, enabling exact verbatim quote extraction.
    public func encodePairForQA(
        query: String,
        passage: String,
        bucketLengths: [Int] = [96, 160, 256, 384]
    ) -> QAPairEncoding {
        let maxLen = bucketLengths.last ?? 384
        let maxQueryTokens = min(80, maxLen / 3)
        let qTokens = tokenizeToIds(query, maxTokens: maxQueryTokens)
        let passageBudget = max(16, maxLen - 3 - qTokens.count)
        let pTokensWithOffsets = tokenizeToIdsWithOffsets(passage, maxTokens: passageBudget)

        let needed = qTokens.count + pTokensWithOffsets.count + 3
        let seqLen = bucketLengths.first(where: { $0 >= needed }) ?? maxLen

        var inputIds = [Int32](repeating: padId, count: seqLen)
        var attentionMask = [Int32](repeating: 0, count: seqLen)
        var tokenTypeIds = [Int32](repeating: 0, count: seqLen)
        var offsets: [(start: Int, end: Int)?] = Array(repeating: nil, count: seqLen)

        var pos = 0
        inputIds[pos] = clsId
        attentionMask[pos] = 1
        tokenTypeIds[pos] = 0
        pos += 1

        let qCopy = min(qTokens.count, max(0, seqLen - 3))
        for i in 0..<qCopy {
            inputIds[pos] = qTokens[i]
            attentionMask[pos] = 1
            tokenTypeIds[pos] = 0
            pos += 1
        }

        inputIds[pos] = sepId
        attentionMask[pos] = 1
        tokenTypeIds[pos] = 0
        pos += 1

        let pStart = pos
        let pCopy = min(pTokensWithOffsets.count, max(0, seqLen - pos - 1))
        for i in 0..<pCopy {
            inputIds[pos] = pTokensWithOffsets[i].id
            attentionMask[pos] = 1
            tokenTypeIds[pos] = 1
            offsets[pos] = (pTokensWithOffsets[i].start, pTokensWithOffsets[i].end)
            pos += 1
        }
        let pEnd = pos

        if pos < seqLen {
            inputIds[pos] = sepId
            attentionMask[pos] = 1
            tokenTypeIds[pos] = 1
        }

        return QAPairEncoding(
            inputIds: inputIds,
            attentionMask: attentionMask,
            tokenTypeIds: tokenTypeIds,
            sequenceLength: seqLen,
            passageTokenStart: pStart,
            passageTokenEnd: pEnd,
            passageCharOffsets: offsets
        )
    }

    private func tokenizeToIdsWithOffsets(_ text: String, maxTokens: Int) -> [(id: Int32, start: Int, end: Int)] {
        guard !text.isEmpty, maxTokens > 0 else { return [] }
        let scalars = Array(text.unicodeScalars)
        // Map each scalar index to its UTF-16/Character offset in `text` (using Character offsets for Swift String slicing).
        // Iterate by `Character` so offsets are direct `String.Index` distances in `text`.
        let chars = Array(text)
        var basicTokens: [(text: String, start: Int, end: Int)] = []
        basicTokens.reserveCapacity(chars.count / 4 + 8)

        var i = 0
        while i < chars.count {
            let ch = chars[i]
            let firstScalar = ch.unicodeScalars.first!
            let v = firstScalar.value
            if v == 0 || v == 0xFFFD || isControl(firstScalar) || isWhitespace(firstScalar) {
                i += 1
                continue
            }
            if isChineseChar(v) || isPunctuation(firstScalar) {
                let norm = normalizeBasicPiece(String(ch))
                if !norm.isEmpty {
                    basicTokens.append((norm, i, i + 1))
                }
                i += 1
                continue
            }
            let start = i
            var rawPiece = String()
            while i < chars.count {
                let c = chars[i]
                let sc = c.unicodeScalars.first!
                let sv = sc.value
                if sv == 0 || sv == 0xFFFD || isControl(sc) || isWhitespace(sc) || isChineseChar(sv) || isPunctuation(sc) {
                    break
                }
                rawPiece.append(c)
                i += 1
            }
            let norm = normalizeBasicPiece(rawPiece)
            if !norm.isEmpty {
                basicTokens.append((norm, start, i))
            }
        }
        _ = scalars

        var out: [(id: Int32, start: Int, end: Int)] = []
        out.reserveCapacity(min(maxTokens, basicTokens.count * 2))
        for tok in basicTokens {
            if out.count >= maxTokens { break }
            if let direct = vocab[tok.text] {
                out.append((direct, tok.start, tok.end))
                continue
            }
            let pieces = wordPieceSplit(tok.text)
            for p in pieces {
                if out.count >= maxTokens { break }
                out.append((p, tok.start, tok.end))
            }
        }
        return out
    }

    private func normalizeBasicPiece(_ raw: String) -> String {
        let lowered = raw.lowercased().decomposedStringWithCanonicalMapping
        var stripped = String()
        stripped.reserveCapacity(lowered.count)
        for scalar in lowered.unicodeScalars {
            if scalar.properties.generalCategory == .nonspacingMark { continue }
            stripped.unicodeScalars.append(scalar)
        }
        return stripped
    }

    // MARK: - Basic & WordPiece Helpers

    private func basicTokenize(_ text: String) -> [String] {
        // 1. Clean control chars, normalize whitespace, isolate CJK scalars
        var cleaned = String()
        cleaned.reserveCapacity(text.count + 16)
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if v == 0 || v == 0xFFFD || isControl(scalar) {
                continue
            }
            if isWhitespace(scalar) {
                cleaned.append(" ")
            } else if isChineseChar(v) {
                cleaned.append(" ")
                cleaned.unicodeScalars.append(scalar)
                cleaned.append(" ")
            } else {
                cleaned.unicodeScalars.append(scalar)
            }
        }

        // 2. Lowercase + strip accents (NFD + drop Mn) + split on whitespace & punctuation
        var output: [String] = []
        for rawWord in cleaned.split(separator: " ", omittingEmptySubsequences: true) {
            let lowered = rawWord.lowercased().decomposedStringWithCanonicalMapping
            var stripped = String()
            stripped.reserveCapacity(lowered.count)
            for scalar in lowered.unicodeScalars {
                if scalar.properties.generalCategory == .nonspacingMark {
                    continue
                }
                stripped.unicodeScalars.append(scalar)
            }
            splitOnPunctuation(stripped, into: &output)
        }
        return output
    }

    private func splitOnPunctuation(_ token: String, into output: inout [String]) {
        var current = String()
        for scalar in token.unicodeScalars {
            if isPunctuation(scalar) {
                if !current.isEmpty {
                    output.append(current)
                    current.removeAll(keepingCapacity: true)
                }
                output.append(String(scalar))
            } else {
                current.unicodeScalars.append(scalar)
            }
        }
        if !current.isEmpty {
            output.append(current)
        }
    }

    private func wordPieceSplit(_ token: String) -> [Int32] {
        let chars = Array(token)
        if chars.count > maxWordLength {
            return [unkId]
        }

        var subIds: [Int32] = []
        var start = 0
        while start < chars.count {
            var end = chars.count
            var matchedId: Int32?
            while start < end {
                var candidate = String(chars[start..<end])
                if start > 0 {
                    candidate = "##" + candidate
                }
                if let id = vocab[candidate] {
                    matchedId = id
                    break
                }
                end -= 1
            }
            guard let id = matchedId else {
                return [unkId]
            }
            subIds.append(id)
            start = end
        }
        return subIds
    }

    private func isWhitespace(_ s: UnicodeScalar) -> Bool {
        if s == " " || s == "\t" || s == "\n" || s == "\r" { return true }
        return s.properties.generalCategory == .spaceSeparator
    }

    private func isControl(_ s: UnicodeScalar) -> Bool {
        if s == "\t" || s == "\n" || s == "\r" { return false }
        let cat = s.properties.generalCategory
        return cat == .control || cat == .format
    }

    private func isPunctuation(_ s: UnicodeScalar) -> Bool {
        let cp = s.value
        if (cp >= 33 && cp <= 47) || (cp >= 58 && cp <= 64) ||
           (cp >= 91 && cp <= 96) || (cp >= 123 && cp <= 126) {
            return true
        }
        switch s.properties.generalCategory {
        case .connectorPunctuation, .dashPunctuation, .openPunctuation,
             .closePunctuation, .initialPunctuation, .finalPunctuation,
             .otherPunctuation:
            return true
        default:
            return false
        }
    }

    private func isChineseChar(_ cp: UInt32) -> Bool {
        return (cp >= 0x4E00 && cp <= 0x9FFF)
            || (cp >= 0x3400 && cp <= 0x4DBF)
            || (cp >= 0x20000 && cp <= 0x2A6DF)
            || (cp >= 0x2A700 && cp <= 0x2B73F)
            || (cp >= 0x2B740 && cp <= 0x2B81F)
            || (cp >= 0x2B820 && cp <= 0x2CEAF)
            || (cp >= 0xF900 && cp <= 0xFAFF)
            || (cp >= 0x2F800 && cp <= 0x2FA1F)
    }
}
