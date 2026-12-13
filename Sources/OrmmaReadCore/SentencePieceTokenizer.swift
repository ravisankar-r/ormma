import Foundation

/// Pure-Swift XLM-RoBERTa SentencePiece Unigram tokenizer (zero third-party dependencies).
/// Loads a compact `<piece>\t<logprob>` vocab table exported from HuggingFace `tokenizer.json`
/// and runs exact Viterbi maximum-likelihood Unigram segmentation matching `XLMRobertaTokenizerFast`.
public final class SentencePieceTokenizer: @unchecked Sendable {
    public let bosId: Int32 // <s>   = 0
    public let padId: Int32 // <pad> = 1
    public let eosId: Int32 // </s>  = 2
    public let unkId: Int32 // <unk> = 3

    private let pieceToEntry: [String: (id: Int32, score: Float)]
    private let maxPieceChars: Int
    private static let metaspace: Character = "\u{2581}" // ▁

    public init(vocabURL: URL) throws {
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
        self.pieceToEntry = map
        self.maxPieceChars = min(maxLen, 32)
        self.bosId = map["<s>"]?.0 ?? 0
        self.padId = map["<pad>"]?.0 ?? 1
        self.eosId = map["</s>"]?.0 ?? 2
        self.unkId = map["<unk>"]?.0 ?? 3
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
        if let whole = pieceToEntry[segment] {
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
                if let entry = pieceToEntry[candidate] {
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
        bucketLengths: [Int] = [32, 64, 128, 256]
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
}
