import Foundation

/// Pure-Swift XLM-RoBERTa SentencePiece Unigram tokenizer (zero third-party dependencies).
/// Supports zero-copy mmap'd binary vocabulary (`spm_vocab.bin`, <1 ms load, ~0 heap overhead)
/// as well as legacy `<id>\t<logprob>\t<piece>` TSV tables, running exact Viterbi maximum-likelihood
/// Unigram segmentation matching `XLMRobertaTokenizerFast`.
public final class SentencePieceTokenizer: @unchecked Sendable {
    public let bosId: Int32 // <s>   = 0
    public let padId: Int32 // <pad> = 1
    public let eosId: Int32 // </s>  = 2
    public let unkId: Int32 // <unk> = 3

    private enum Storage {
        case mappedBinary(data: Data, count: Int, blobOffset: Int)
        case dictionary([String: (id: Int32, score: Float)])
    }

    private static let spmbMagic: UInt32 = 0x424D5053 // "SPMB"
    private let storage: Storage
    private let maxPieceChars: Int
    private static let metaspace: Character = "\u{2581}" // ▁

    public init(vocabURL: URL) throws {
        if vocabURL.pathExtension.lowercased() == "bin" {
            let data = try Data(contentsOf: vocabURL, options: .mappedIfSafe)
            guard data.count >= 16 else {
                throw NSError(domain: "SentencePieceTokenizer", code: 2, userInfo: [NSLocalizedDescriptionKey: "Truncated binary SentencePiece vocab"])
            }
            var magic: UInt32 = 0
            var count: UInt32 = 0
            var maxBytes: UInt32 = 0
            data.withUnsafeBytes { raw in
                magic = raw.loadUnaligned(fromByteOffset: 0, as: UInt32.self).littleEndian
                count = raw.loadUnaligned(fromByteOffset: 4, as: UInt32.self).littleEndian
                maxBytes = raw.loadUnaligned(fromByteOffset: 8, as: UInt32.self).littleEndian
            }
            let blobOffset = 16 + Int(count) * 16
            guard magic == Self.spmbMagic, count > 10_000, data.count >= blobOffset else {
                throw NSError(domain: "SentencePieceTokenizer", code: 3, userInfo: [NSLocalizedDescriptionKey: "Invalid binary SentencePiece vocab header"])
            }
            self.storage = .mappedBinary(data: data, count: Int(count), blobOffset: blobOffset)
            self.maxPieceChars = min(max(Int(maxBytes), 16), 32)
            self.bosId = Self.lookup(piece: "<s>", in: self.storage)?.id ?? 0
            self.padId = Self.lookup(piece: "<pad>", in: self.storage)?.id ?? 1
            self.eosId = Self.lookup(piece: "</s>", in: self.storage)?.id ?? 2
            self.unkId = Self.lookup(piece: "<unk>", in: self.storage)?.id ?? 3
            return
        }

        let raw = try String(contentsOf: vocabURL, encoding: .utf8)
        var map: [String: (Int32, Float)] = [:]
        map.reserveCapacity(260_000)
        var maxLen = 1
        var fallbackIdx: Int32 = 0

        // Split strictly on ASCII LF (`\n`), never `enumerateLines` (which splits on Unicode NEL U+0085 / U+2028!).
        for lineSub in raw.split(separator: "\n", omittingEmptySubsequences: true) {
            if let firstTab = lineSub.firstIndex(of: "\t") {
                let afterFirst = lineSub.index(after: firstTab)
                if let secondTab = lineSub[afterFirst...].firstIndex(of: "\t"),
                   let parsedId = Int32(lineSub[..<firstTab]) {
                    let score = Float(lineSub[afterFirst..<secondTab]) ?? -20.0
                    let piece = String(lineSub[lineSub.index(after: secondTab)...])
                    if !piece.isEmpty {
                        map[piece] = (parsedId, score)
                        if piece.count > maxLen { maxLen = piece.count }
                    }
                    fallbackIdx = parsedId + 1
                    continue
                }
                // Legacy 2-column `<piece>\t<score>` fallback
                let piece = String(lineSub[..<firstTab])
                let score = Float(lineSub[afterFirst...]) ?? -20.0
                if !piece.isEmpty {
                    map[piece] = (fallbackIdx, score)
                    if piece.count > maxLen { maxLen = piece.count }
                }
            }
            fallbackIdx += 1
        }
        guard map.count > 10_000 else {
            throw NSError(domain: "SentencePieceTokenizer", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid SentencePiece vocab at \(vocabURL.path)"])
        }
        self.storage = .dictionary(map)
        self.maxPieceChars = min(maxLen, 32)
        self.bosId = map["<s>"]?.0 ?? 0
        self.padId = map["<pad>"]?.0 ?? 1
        self.eosId = map["</s>"]?.0 ?? 2
        self.unkId = map["<unk>"]?.0 ?? 3
    }

    private static func lookup(piece: String, in storage: Storage) -> (id: Int32, score: Float)? {
        switch storage {
        case .dictionary(let map):
            return map[piece]
        case .mappedBinary(let data, let count, let blobOffset):
            var target = piece
            return target.withUTF8 { targetBuf in
                guard let targetBase = targetBuf.baseAddress else { return nil }
                let targetLen = targetBuf.count
                return data.withUnsafeBytes { raw -> (id: Int32, score: Float)? in
                    guard let base = raw.baseAddress else { return nil }
                    let blobBase = base.advanced(by: blobOffset)
                    var lo = 0
                    var hi = count - 1
                    while lo <= hi {
                        let mid = (lo + hi) >> 1
                        let recOff = 16 + mid * 16
                        let pOff = Int(raw.loadUnaligned(fromByteOffset: recOff, as: UInt32.self).littleEndian)
                        let pLen = Int(raw.loadUnaligned(fromByteOffset: recOff + 4, as: UInt16.self).littleEndian)
                        let cmpLen = min(pLen, targetLen)
                        let cmp = cmpLen > 0 ? memcmp(blobBase.advanced(by: pOff), targetBase, cmpLen) : 0
                        if cmp == 0 && pLen == targetLen {
                            let tid = Int32(littleEndian: raw.loadUnaligned(fromByteOffset: recOff + 8, as: Int32.self))
                            let scoreBits = raw.loadUnaligned(fromByteOffset: recOff + 12, as: UInt32.self).littleEndian
                            return (tid, Float(bitPattern: scoreBits))
                        }
                        if cmp < 0 || (cmp == 0 && pLen < targetLen) {
                            lo = mid + 1
                        } else {
                            hi = mid - 1
                        }
                    }
                    return nil
                }
            }
        }
    }

    private func lookupPiece(_ piece: String) -> (id: Int32, score: Float)? {
        Self.lookup(piece: piece, in: storage)
    }

    public func tokenizeToIds(_ text: String, maxTokens: Int = 512) -> [Int32] {
        guard !text.isEmpty, maxTokens > 0 else { return [] }
        // Split on whitespace runs, prepending SentencePiece metaspace `▁` to each word segment
        // (runs Viterbi per segment in O(L * maxPieceChars) — super fast & exact for XLM-R Unigram!).
        let collapsed = text
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !collapsed.isEmpty else { return [] }

        var ids: [Int32] = []
        ids.reserveCapacity(min(maxTokens, collapsed.count / 2 + 8))

        for word in collapsed.split(separator: " ", omittingEmptySubsequences: true) {
            if ids.count >= maxTokens { break }
            let segment = String(Self.metaspace) + String(word)
            let segIds = viterbiSegment(segment)
            for id in segIds {
                if ids.count >= maxTokens { break }
                ids.append(id)
            }
        }
        return ids
    }

    private func viterbiSegment(_ segment: String) -> [Int32] {
        // Fast path: whole word is in vocab
        if let whole = lookupPiece(segment) {
            return [whole.id]
        }
        let chars = Array(segment)
        let n = chars.count
        guard n > 0 else { return [] }

        let negInf: Float = -1e9
        var bestScore = [Float](repeating: negInf, count: n + 1)
        var backStart = [Int](repeating: 0, count: n + 1)
        var backId = [Int32](repeating: unkId, count: n + 1)
        bestScore[0] = 0.0

        for i in 0..<n {
            let baseScore = bestScore[i]
            if baseScore <= negInf * 0.5 { continue }
            var matchedAny = false
            let maxEnd = min(n, i + maxPieceChars)
            var candidate = String()
            candidate.reserveCapacity(maxEnd - i)

            for j in (i + 1)...maxEnd {
                candidate.append(chars[j - 1])
                if let entry = lookupPiece(candidate) {
                    matchedAny = true
                    let candScore = baseScore + entry.score
                    if candScore > bestScore[j] {
                        bestScore[j] = candScore
                        backStart[j] = i
                        backId[j] = entry.id
                    }
                }
            }
            if !matchedAny {
                let unkScore = baseScore - 100.0
                if unkScore > bestScore[i + 1] {
                    bestScore[i + 1] = unkScore
                    backStart[i + 1] = i
                    backId[i + 1] = unkId
                }
            }
        }

        // Backtrack and collapse consecutive `<unk>` tokens matching SentencePiece behavior
        var reversedIds: [Int32] = []
        var cur = n
        while cur > 0 {
            let id = backId[cur]
            if !(id == unkId && reversedIds.last == unkId) {
                reversedIds.append(id)
            }
            cur = backStart[cur]
        }
        return reversedIds.reversed()
    }

    public struct SingleEncoding: Sendable {
        public let inputIds: [Int32]
        public let attentionMask: [Int32]
        public let sequenceLength: Int
    }

    /// XLM-RoBERTa single sequence encoding: `<s> tokens... </s> <pad>...` (`padId = 1`).
    public func encodeSingle(
        _ text: String,
        bucketLengths: [Int] = [32, 64, 128, 192, 256]
    ) -> SingleEncoding {
        let maxLen = bucketLengths.last ?? 256
        let tokens = tokenizeToIds(text, maxTokens: max(1, maxLen - 2))
        let needed = tokens.count + 2
        let seqLen = bucketLengths.first(where: { $0 >= needed }) ?? maxLen

        var inputIds = [Int32](repeating: padId, count: seqLen)
        var attentionMask = [Int32](repeating: 0, count: seqLen)

        inputIds[0] = bosId
        attentionMask[0] = 1
        let copyCount = min(tokens.count, seqLen - 2)
        for i in 0..<copyCount {
            inputIds[i + 1] = tokens[i]
            attentionMask[i + 1] = 1
        }
        inputIds[copyCount + 1] = eosId
        attentionMask[copyCount + 1] = 1

        return SingleEncoding(inputIds: inputIds, attentionMask: attentionMask, sequenceLength: seqLen)
    }

    /// XLM-RoBERTa pair encoding: `<s> query </s> </s> passage </s> <pad>...` (`padId = 1`, no token_type_ids).
    public func encodePair(
        query: String,
        passage: String,
        bucketLengths: [Int] = [96, 160, 256, 384]
    ) -> SingleEncoding {
        let maxLen = bucketLengths.last ?? 384
        let maxQueryTokens = min(96, maxLen / 3)
        let qTokens = tokenizeToIds(query, maxTokens: maxQueryTokens)
        let passageBudget = max(16, maxLen - 4 - qTokens.count)
        let pTokens = tokenizeToIds(passage, maxTokens: passageBudget)

        let needed = qTokens.count + pTokens.count + 4
        let seqLen = bucketLengths.first(where: { $0 >= needed }) ?? maxLen

        var inputIds = [Int32](repeating: padId, count: seqLen)
        var attentionMask = [Int32](repeating: 0, count: seqLen)

        var pos = 0
        inputIds[pos] = bosId
        attentionMask[pos] = 1
        pos += 1

        let qCopy = min(qTokens.count, max(0, seqLen - 4))
        for i in 0..<qCopy {
            inputIds[pos] = qTokens[i]
            attentionMask[pos] = 1
            pos += 1
        }

        // XLM-RoBERTa uses DOUBLE </s> separator between segment A and segment B!
        inputIds[pos] = eosId
        attentionMask[pos] = 1
        pos += 1
        inputIds[pos] = eosId
        attentionMask[pos] = 1
        pos += 1

        let pCopy = min(pTokens.count, max(0, seqLen - pos - 1))
        for i in 0..<pCopy {
            inputIds[pos] = pTokens[i]
            attentionMask[pos] = 1
            pos += 1
        }

        if pos < seqLen {
            inputIds[pos] = eosId
            attentionMask[pos] = 1
        }

        return SingleEncoding(inputIds: inputIds, attentionMask: attentionMask, sequenceLength: seqLen)
    }

    public struct QAPairEncoding: Sendable {
        public let inputIds: [Int32]
        public let attentionMask: [Int32]
        public let sequenceLength: Int
        /// Token index where passage tokens start (right after `</s> </s>`).
        public let passageTokenStart: Int
        /// Exclusive token index where passage tokens end (before final `</s>`).
        public let passageTokenEnd: Int
        /// Character offsets `(start, end)` into `Array(passage)` for each token index in `0..<sequenceLength`.
        public let passageCharOffsets: [(start: Int, end: Int)?]
    }

    private func viterbiSegmentWithOffsets(
        _ wordChars: [Character],
        wordStart: Int
    ) -> [(id: Int32, start: Int, end: Int)] {
        let wordEnd = wordStart + wordChars.count
        var segChars: [Character] = [Self.metaspace]
        segChars.append(contentsOf: wordChars)
        let wholeStr = String(segChars)
        if let whole = lookupPiece(wholeStr) {
            return [(whole.id, wordStart, wordEnd)]
        }

        let n = segChars.count
        let negInf: Float = -1e9
        var bestScore = [Float](repeating: negInf, count: n + 1)
        var backStart = [Int](repeating: 0, count: n + 1)
        var backId = [Int32](repeating: unkId, count: n + 1)
        bestScore[0] = 0.0

        for i in 0..<n {
            let baseScore = bestScore[i]
            if baseScore <= negInf * 0.5 { continue }
            var matchedAny = false
            let maxEnd = min(n, i + maxPieceChars)
            var candidate = String()
            candidate.reserveCapacity(maxEnd - i)

            for j in (i + 1)...maxEnd {
                candidate.append(segChars[j - 1])
                if let entry = lookupPiece(candidate) {
                    matchedAny = true
                    let candScore = baseScore + entry.score
                    if candScore > bestScore[j] {
                        bestScore[j] = candScore
                        backStart[j] = i
                        backId[j] = entry.id
                    }
                }
            }
            if !matchedAny {
                let unkScore = baseScore - 100.0
                if unkScore > bestScore[i + 1] {
                    bestScore[i + 1] = unkScore
                    backStart[i + 1] = i
                    backId[i + 1] = unkId
                }
            }
        }

        var rev: [(id: Int32, start: Int, end: Int)] = []
        var cur = n
        while cur > 0 {
            let id = backId[cur]
            let prev = backStart[cur]
            // Position 0 in segChars is the synthetic leading metaspace `▁`, so char indices shift by -1.
            let cStart = wordStart + max(0, prev - 1)
            let cEnd = wordStart + max(0, cur - 1)
            let safeEnd = max(min(wordEnd, cEnd), min(wordEnd, cStart + 1))
            let safeStart = min(cStart, safeEnd)
            if id == unkId, let last = rev.last, last.id == unkId {
                rev[rev.count - 1] = (unkId, safeStart, last.end)
            } else {
                rev.append((id, safeStart, safeEnd))
            }
            cur = prev
        }
        return rev.reversed()
    }

    /// XLM-RoBERTa QA pair encoding (`<s> query </s> </s> passage </s> <pad>...`) preserving exact character offsets
    /// into `passage` for verbatim multilingual span extraction (P1(c), 1c).
    public func encodePairForQA(
        query: String,
        passage: String,
        bucketLengths: [Int] = [96, 160, 256]
    ) -> QAPairEncoding {
        let maxLen = bucketLengths.last ?? 256
        let maxQueryTokens = min(72, maxLen / 3)
        let qTokens = tokenizeToIds(query, maxTokens: maxQueryTokens)
        let passageBudget = max(16, maxLen - 4 - qTokens.count)

        let pChars = Array(passage)
        var pTokens: [(id: Int32, start: Int, end: Int)] = []
        pTokens.reserveCapacity(min(passageBudget, pChars.count / 2 + 8))

        var i = 0
        while i < pChars.count && pTokens.count < passageBudget {
            while i < pChars.count && pChars[i].isWhitespace { i += 1 }
            if i >= pChars.count { break }
            let wStart = i
            while i < pChars.count && !pChars[i].isWhitespace { i += 1 }
            let wordSlice = Array(pChars[wStart..<i])
            let segs = viterbiSegmentWithOffsets(wordSlice, wordStart: wStart)
            for s in segs {
                if pTokens.count >= passageBudget { break }
                pTokens.append(s)
            }
        }

        let needed = qTokens.count + pTokens.count + 4
        let seqLen = bucketLengths.first(where: { $0 >= needed }) ?? maxLen

        var inputIds = [Int32](repeating: padId, count: seqLen)
        var attentionMask = [Int32](repeating: 0, count: seqLen)
        var offsets = [(start: Int, end: Int)?](repeating: nil, count: seqLen)

        var pos = 0
        inputIds[pos] = bosId
        attentionMask[pos] = 1
        pos += 1

        let qCopy = min(qTokens.count, max(0, seqLen - 4))
        for k in 0..<qCopy {
            inputIds[pos] = qTokens[k]
            attentionMask[pos] = 1
            pos += 1
        }

        // XLM-R double separator `</s> </s>`
        inputIds[pos] = eosId
        attentionMask[pos] = 1
        pos += 1
        inputIds[pos] = eosId
        attentionMask[pos] = 1
        pos += 1

        let passageStart = pos
        let pCopy = min(pTokens.count, max(0, seqLen - pos - 1))
        for k in 0..<pCopy {
            inputIds[pos] = pTokens[k].id
            attentionMask[pos] = 1
            offsets[pos] = (pTokens[k].start, pTokens[k].end)
            pos += 1
        }
        let passageEnd = pos

        if pos < seqLen {
            inputIds[pos] = eosId
            attentionMask[pos] = 1
        }

        return QAPairEncoding(
            inputIds: inputIds,
            attentionMask: attentionMask,
            sequenceLength: seqLen,
            passageTokenStart: passageStart,
            passageTokenEnd: passageEnd,
            passageCharOffsets: offsets
        )
    }
}
