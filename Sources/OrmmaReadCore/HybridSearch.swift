import Foundation
import NaturalLanguage

/// Explicit temporal recency & sender metadata hints extracted from natural queries (P2-14).
public struct QueryMetadataHints: Sendable, Equatable {
    public let modifiedAfter: Date?
    public let modifiedBefore: Date?
    public let senderHint: String?
    public let preferredKind: SourceKind?

    public var isEmpty: Bool {
        modifiedAfter == nil && modifiedBefore == nil && senderHint == nil && preferredKind == nil
    }

    public static func extract(from query: String, now: Date = Date()) -> QueryMetadataHints {
        let lower = query.lowercased()
        let cal = Calendar.current
        var modifiedAfter: Date?
        var modifiedBefore: Date?
        var senderHint: String?
        var preferredKind: SourceKind?

        // 1. Explicit file-recency cues (strictly anchored to editing/recency phrases so historical dates inside docs aren't misread)
        if lower.range(of: #"\b(?:edited|modified|updated|saved|created|sent|received|from)\s+today\b"#, options: .regularExpression) != nil {
            modifiedAfter = cal.startOfDay(for: now)
        } else if lower.range(of: #"\b(?:edited|modified|updated|saved|created|sent|received|from)\s+(?:yesterday)\b"#, options: .regularExpression) != nil {
            let todayStart = cal.startOfDay(for: now)
            modifiedAfter = cal.date(byAdding: .day, value: -1, to: todayStart)
            modifiedBefore = todayStart
        } else if lower.range(of: #"\b(?:edited|modified|updated|saved|created|sent|received|from)\s+(?:this\s+week|the\s+past\s+week|past\s+7\s+days)\b"#, options: .regularExpression) != nil {
            modifiedAfter = cal.date(byAdding: .day, value: -7, to: now)
        } else if lower.range(of: #"\b(?:edited|modified|updated|saved|created|sent|received|from)\s+last\s+week\b"#, options: .regularExpression) != nil {
            modifiedAfter = cal.date(byAdding: .day, value: -14, to: now)
            modifiedBefore = cal.date(byAdding: .day, value: -6, to: now)
        } else if lower.range(of: #"\b(?:edited|modified|updated|saved|created|sent|received|from)\s+(?:this\s+month|the\s+past\s+month|past\s+30\s+days)\b"#, options: .regularExpression) != nil {
            modifiedAfter = cal.date(byAdding: .day, value: -31, to: now)
        } else if lower.range(of: #"\b(?:edited|modified|updated|saved|created|sent|received|from)\s+last\s+month\b"#, options: .regularExpression) != nil {
            modifiedAfter = cal.date(byAdding: .day, value: -62, to: now)
            modifiedBefore = cal.date(byAdding: .day, value: -28, to: now)
        }

        // 2. Explicit email/message sender cues ("emails from Clara", "message from Dr. Vance")
        let senderPattern = #"\b(?:email|emails|mail|mails|message|messages)\s+from\s+([A-Za-z][A-Za-z'\-\.]*(?:\s+[A-Z][A-Za-z'\-\.]*)?)"#
        if let regex = try? NSRegularExpression(pattern: senderPattern, options: []),
           let match = regex.firstMatch(in: query, range: NSRange(query.startIndex..<query.endIndex, in: query)),
           let range = Range(match.range(at: 1), in: query) {
            let candidate = String(query[range])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let stopAfter: Set<String> = [
                "last", "this", "today", "yesterday", "in", "on", "about", "regarding", "with", "for",
                "say", "says", "said", "mention", "mentioned", "asking", "regarding", "sent", "received"
            ]
            let cleanedWords = candidate.split(whereSeparator: { $0.isWhitespace })
                .map(String.init)
                .prefix(while: { !stopAfter.contains($0.lowercased()) })
            let name = cleanedWords.joined(separator: " ")
            if name.count >= 2 {
                senderHint = IndexCryptoStore.foldToken(name)
                preferredKind = .email
            }
        }

        return QueryMetadataHints(
            modifiedAfter: modifiedAfter,
            modifiedBefore: modifiedBefore,
            senderHint: senderHint,
            preferredKind: preferredKind
        )
    }
}

/// Bounded thread-safe cache of folded/stemmed chunk tokens so fusion doesn't re-fold and re-stem
/// the same chunks on every query (F6).
private final class FusionChunkTokenCache: @unchecked Sendable {
    static let shared = FusionChunkTokenCache()

    struct Entry {
        let charLen: Int
        let searchableFolded: String
        let bodyFolded: String
        let docStems: Set<String>
        let bodyStems: Set<String>
    }

    private let lock = NSLock()
    private var entries: [Int64: Entry] = [:]

    func tokens(for chunk: ChunkRecord) -> Entry {
        lock.lock()
        if let hit = entries[chunk.id], hit.charLen == chunk.text.count {
            lock.unlock()
            return hit
        }
        lock.unlock()

        let headerFolded = IndexCryptoStore.foldToken("\(chunk.documentTitle) \(chunk.heading ?? "") \(chunk.documentAuthor ?? "")")
        let bodyFolded = IndexCryptoStore.foldToken(chunk.text)
        let searchableFolded = headerFolded.isEmpty ? bodyFolded : "\(headerFolded) \(bodyFolded)"
        let bodyStems = Set(TextTokenizer.allTokens(from: bodyFolded).map { TextTokenizer.stem($0) })
        var docStems = bodyStems
        if !headerFolded.isEmpty {
            for t in TextTokenizer.allTokens(from: headerFolded) {
                docStems.insert(TextTokenizer.stem(t))
            }
        }
        let entry = Entry(
            charLen: chunk.text.count,
            searchableFolded: searchableFolded,
            bodyFolded: bodyFolded,
            docStems: docStems,
            bodyStems: bodyStems
        )

        lock.lock()
        if entries.count >= 512 {
            entries.removeAll(keepingCapacity: true)
        }
        entries[chunk.id] = entry
        lock.unlock()
        return entry
    }
}

public struct HybridSearchEngine: Sendable {
    private let database: OrmmaDatabase
    private let embedder: OnDeviceEmbedder

    public init(database: OrmmaDatabase, embedder: OnDeviceEmbedder = .shared) {
        self.database = database
        self.embedder = embedder
    }

    public func search(
        query: String,
        kindFilter: SourceKind? = nil,
        folderIdFilter: Int64? = nil,
        allowedFolderIds: Set<Int64>? = nil,
        documentIdsFilter: Set<Int64>? = nil,
        limit: Int = 10
    ) async throws -> [SearchHit] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        if let allowed = allowedFolderIds, allowed.isEmpty { return [] }
        if let docFilter = documentIdsFilter, docFilter.isEmpty { return [] }

        let contentTerms = TextTokenizer.contentTokens(from: trimmed)
        let uniqueStems = Array(Set(contentTerms.map { TextTokenizer.stem(IndexCryptoStore.foldToken($0)) }))
        let quotedPhrases = TextTokenizer.extractQuotedPhrases(from: trimmed)
        let queryLang = OnDeviceEmbedder.detectLanguage(for: trimmed)
        let metadataHints = QueryMetadataHints.extract(from: trimmed)

        // 1. Lexical retrieval via HMAC-blind-indexed contentless FTS5 (F-3 / PERF-22):
        //    - Run strict AND first with native FTS5 ORDER BY rank.
        //    - Skip expensive OR scan whenever strict AND already returns >= max(6, limit) hits.
        //    - When OR is needed, filter ultra-high-frequency terms via fts5vocab and pick rarest terms first.
        var bm25Map: [Int64: Double] = [:]
        var ftsRankOrder: [Int64] = []

        let totalChunks = max(1, (try? await database.fetchStats().chunkCount) ?? 1)
        let isLargeCorpus = totalChunks >= 5_000
        let ultraCommonCutoff = max(500, totalChunks / 5)

        // When a query has > 6 content terms OR we are on a large corpus, inspect term df first
        // so late entities are never dropped (P1-6) and ultra-common terms never force a 100k BM25 sort (PERF-22).
        var orderedStrictTerms = contentTerms
        var cachedTermFreqs: [(term: String, df: Int)]?
        if contentTerms.count > 6 || isLargeCorpus {
            var freqs: [(term: String, df: Int)] = []
            freqs.reserveCapacity(contentTerms.count)
            for term in contentTerms {
                let df = (try? await database.ftsTermDocumentFrequency(term: term)) ?? 0
                freqs.append((term, df))
            }
            cachedTermFreqs = freqs
            let pos = freqs.filter { $0.df > 0 }.sorted { $0.df < $1.df }.map(\.term)
            let zero = freqs.filter { $0.df == 0 }.map(\.term)
            orderedStrictTerms = pos + zero
        }

        let allTermsUltraCommonOnLargeCorpus: Bool = {
            guard isLargeCorpus, let freqs = cachedTermFreqs else { return false }
            let pos = freqs.filter { $0.df > 0 }
            guard !pos.isEmpty else { return false }
            return pos.allSatisfy { $0.df >= ultraCommonCutoff }
        }()

        if !allTermsUltraCommonOnLargeCorpus,
           let strictQuery = await database.buildBlindFTSQuery(terms: orderedStrictTerms, phrases: quotedPhrases, requireAll: true) {
            let strictHits = try await database.searchFTS(
                matchQuery: strictQuery,
                kindFilter: kindFilter,
                folderIdFilter: folderIdFilter,
                allowedFolderIds: allowedFolderIds,
                limit: 30
            )
            for hit in strictHits {
                bm25Map[hit.chunkId] = max(bm25Map[hit.chunkId] ?? 0, hit.bm25 * 1.25)
                if !ftsRankOrder.contains(hit.chunkId) { ftsRankOrder.append(hit.chunkId) }
            }
        }

        if !allTermsUltraCommonOnLargeCorpus && ftsRankOrder.count < max(6, limit) && !contentTerms.isEmpty {
            let highFreqCutoff = max(120, totalChunks / 12)

            let termFreqs: [(term: String, df: Int)]
            if let cached = cachedTermFreqs {
                termFreqs = cached
            } else {
                var freqs: [(term: String, df: Int)] = []
                freqs.reserveCapacity(contentTerms.count)
                for term in contentTerms {
                    let df = (try? await database.ftsTermDocumentFrequency(term: term)) ?? 0
                    freqs.append((term, df))
                }
                termFreqs = freqs
            }
            // Sort rarest positive-df terms first (0-df terms kept for neighbor expansion)
            let existingRare = termFreqs
                .filter { $0.df > 0 && $0.df <= highFreqCutoff }
                .sorted { $0.df < $1.df }
                .map(\.term)

            var selectedForRelaxed: [String]
            if !existingRare.isEmpty {
                selectedForRelaxed = Array(existingRare.prefix(6))
            } else {
                // All matching terms are very common: try AND of the 2 rarest terms before any OR scan (PERF-22)!
                let sortedExisting = termFreqs.filter { $0.df > 0 }.sorted { $0.df < $1.df }.map(\.term)
                if sortedExisting.count >= 2,
                   let pairAnd = await database.buildBlindFTSQuery(terms: Array(sortedExisting.prefix(2)), phrases: quotedPhrases, requireAll: true) {
                    let pairHits = try await database.searchFTS(
                        matchQuery: pairAnd,
                        kindFilter: kindFilter,
                        folderIdFilter: folderIdFilter,
                        allowedFolderIds: allowedFolderIds,
                        limit: 30
                    )
                    for hit in pairHits {
                        bm25Map[hit.chunkId] = max(bm25Map[hit.chunkId] ?? 0, hit.bm25 * 1.1)
                        if !ftsRankOrder.contains(hit.chunkId) { ftsRankOrder.append(hit.chunkId) }
                    }
                }
                selectedForRelaxed = Array(sortedExisting.prefix(2))
            }

            // On-device word-embedding neighbor expansion ONLY when lexical recall is low (0–3 hits)
            if ftsRankOrder.count < 4 && !database.lowMemoryMode {
                var expanded = selectedForRelaxed
                for term in contentTerms.prefix(4) {
                    for rel in embedder.relatedQueryTerms(for: term, language: queryLang) {
                        if !expanded.contains(rel) {
                            expanded.append(rel)
                        }
                        if expanded.count >= 6 { break }
                    }
                    if expanded.count >= 6 { break }
                }
                selectedForRelaxed = expanded
            }

            if ftsRankOrder.count < max(6, limit), !selectedForRelaxed.isEmpty,
               let relaxedQuery = await database.buildBlindFTSQuery(terms: selectedForRelaxed, phrases: quotedPhrases, requireAll: false) {
                let relaxedHits = try await database.searchFTS(
                    matchQuery: relaxedQuery,
                    kindFilter: kindFilter,
                    folderIdFilter: folderIdFilter,
                    allowedFolderIds: allowedFolderIds,
                    limit: 30
                )
                for hit in relaxedHits {
                    bm25Map[hit.chunkId] = max(bm25Map[hit.chunkId] ?? 0, hit.bm25)
                    if !ftsRankOrder.contains(hit.chunkId) { ftsRankOrder.append(hit.chunkId) }
                }
            }

            // Blind subword/prefix fallback when exact-stem FTS recall is still thin (OCR typos, compound words, partial queries)
            if ftsRankOrder.count < 4,
               let subwordQuery = await database.buildBlindSubwordFTSQuery(terms: contentTerms) {
                let subwordHits = try await database.searchFTS(
                    matchQuery: subwordQuery,
                    kindFilter: kindFilter,
                    folderIdFilter: folderIdFilter,
                    allowedFolderIds: allowedFolderIds,
                    limit: 20
                )
                for hit in subwordHits {
                    bm25Map[hit.chunkId] = max(bm25Map[hit.chunkId] ?? 0, hit.bm25 * 0.65)
                    if !ftsRankOrder.contains(hit.chunkId) { ftsRankOrder.append(hit.chunkId) }
                }
            }
        }

        // 2. Fast int8 vector similarity (F-2 / PERF-15 / PERF-21) using asymmetric BGE query embedding when CoreML is active
        let usesNeural = embedder.usesNeuralBiEncoder
        let queryVector = embedder.embedQuery(trimmed)
        let topSemantic = try await database.searchVectorsTopK(
            queryVector: queryVector,
            kindFilter: kindFilter,
            folderIdFilter: folderIdFilter,
            allowedFolderIds: allowedFolderIds,
            limit: usesNeural ? 40 : 35
        )

        var semanticMap: [Int64: Double] = [:]
        var semanticRank: [Int64: Int] = [:]
        for (idx, item) in topSemantic.enumerated() {
            semanticMap[item.chunkId] = item.sim
            semanticRank[item.chunkId] = idx + 1
        }

        var ftsRank: [Int64: Int] = [:]
        for (idx, chunkId) in ftsRankOrder.enumerated() {
            ftsRank[chunkId] = idx + 1
        }

        // 3. Candidate union (bounded to <= 50 candidates for fast neural reranking)
        var candidateIds = Set<Int64>()
        for id in ftsRankOrder.prefix(25) { candidateIds.insert(id) }
        for item in topSemantic.prefix(usesNeural ? 30 : 25) { candidateIds.insert(item.chunkId) }
        guard !candidateIds.isEmpty else { return [] }

        let allChunksById = try await database.fetchChunks(ids: Array(candidateIds))
        let chunksById: [Int64: ChunkRecord]
        if let docFilter = documentIdsFilter {
            let filtered = allChunksById.filter { docFilter.contains($0.value.documentId) }
            if !filtered.isEmpty {
                chunksById = filtered
            } else {
                // When scoping to specific document(s) (e.g. dropped single file or follow-up thread),
                // ensure all chunks of those documents are considered even if global top-K missed them!
                let scopedChunks = try await database.fetchChunksForDocuments(ids: Array(docFilter))
                chunksById = Dictionary(uniqueKeysWithValues: scopedChunks.map { ($0.id, $0) })
            }
        } else {
            chunksById = allChunksById
        }
        guard !chunksById.isEmpty else { return [] }
        let maxBM25 = max(bm25Map.values.max() ?? 1.0, 1.0)
        let rrfK = 40.0

        // 4. First-pass hybrid RRF scoring + lightweight token-level MaxSim rerank on top candidates (ANS-19)
        var hits: [SearchHit] = []
        hits.reserveCapacity(chunksById.count)

        for (chunkId, chunk) in chunksById {
            let rawBM25 = bm25Map[chunkId] ?? 0.0
            let normBM25 = min(1.0, rawBM25 / maxBM25)
            let semSim = semanticMap[chunkId] ?? 0.0

            let ftsRRF = ftsRank[chunkId].map { 1.0 / (rrfK + Double($0)) } ?? 0.0
            let semRRF = semanticRank[chunkId].map { 1.0 / (rrfK + Double($0)) } ?? 0.0
            let rrfNorm = min(1.0, (ftsRRF + semRRF) * (rrfK / 1.4))

            let cached = FusionChunkTokenCache.shared.tokens(for: chunk)
            let searchableCombined = cached.searchableFolded
            let docTokens = cached.docStems

            var matchedTerms: [String] = []
            for rawTerm in contentTerms {
                let folded = IndexCryptoStore.foldToken(rawTerm)
                let stemmed = TextTokenizer.stem(folded)
                if docTokens.contains(stemmed) || searchableCombined.contains(folded) {
                    if !matchedTerms.contains(rawTerm) {
                        matchedTerms.append(rawTerm)
                    }
                }
            }

            let termCoverage: Double = uniqueStems.isEmpty
                ? 0.0
                : Double(Set(matchedTerms.map { TextTokenizer.stem(IndexCryptoStore.foldToken($0)) }).count) / Double(uniqueStems.count)

            var phraseBonus = 0.0
            for phrase in quotedPhrases {
                if searchableCombined.contains(IndexCryptoStore.foldToken(phrase)) {
                    phraseBonus += 0.25
                }
            }

            // Emphasize body-text stem matches over title-only matches so exact page/cue/section locators rank #1.
            let bodyFolded = cached.bodyFolded
            let bodyStems = cached.bodyStems
            let bodyMatchedStems = uniqueStems.filter { bodyStems.contains($0) || bodyFolded.contains($0) }.count
            let bodyBonus = uniqueStems.isEmpty ? 0.0 : 0.22 * (Double(bodyMatchedStems) / Double(uniqueStems.count))

            var metadataBonus = 0.0
            if !metadataHints.isEmpty {
                if let sender = metadataHints.senderHint {
                    let authorFolded = IndexCryptoStore.foldToken(chunk.documentAuthor ?? "")
                    if !authorFolded.isEmpty && authorFolded.contains(sender) {
                        metadataBonus += 0.22
                    } else if chunk.documentKind == .email {
                        metadataBonus -= 0.04
                    }
                }
                if let prefKind = metadataHints.preferredKind, chunk.documentKind == prefKind {
                    metadataBonus += 0.06
                }
                if metadataHints.modifiedAfter != nil || metadataHints.modifiedBefore != nil,
                   let docDate = chunk.documentDate {
                    let afterOK = metadataHints.modifiedAfter.map { docDate >= $0 } ?? true
                    let beforeOK = metadataHints.modifiedBefore.map { docDate <= $0 } ?? true
                    if afterOK && beforeOK {
                        metadataBonus += 0.18
                    } else {
                        metadataBonus -= 0.12
                    }
                }
            }

            let combined: Double
            if usesNeural {
                // Calibrate dense cosine into [0, 1] per active bi-encoder family:
                // - Multilingual-E5-Small cosines span ~0.68 (unrelated) to ~0.88 (strong match)
                // - BGE-Small cosines span ~0.35 (unrelated) to ~0.85 (strong match)
                let neuralNorm: Double = embedder.usesMultilingualNeuralBiEncoder
                    ? max(0.0, min(1.0, (semSim - 0.68) / 0.20))
                    : max(0.0, min(1.0, (semSim - 0.35) / 0.50))
                combined =
                    (0.34 * neuralNorm) +
                    (0.24 * rrfNorm) +
                    (0.16 * termCoverage) +
                    (0.14 * normBM25 * (rawBM25 > 0 ? 1.0 : 0.0)) +
                    (0.12 * (uniqueStems.isEmpty ? 0.0 : Double(bodyMatchedStems) / Double(uniqueStems.count))) +
                    phraseBonus +
                    metadataBonus
            } else {
                combined =
                    (0.26 * termCoverage) +
                    (0.22 * normBM25 * (rawBM25 > 0 ? 1.0 : 0.0)) +
                    (0.20 * max(0.0, semSim)) +
                    (0.20 * rrfNorm) +
                    phraseBonus +
                    bodyBonus +
                    metadataBonus
            }

            hits.append(SearchHit(
                chunk: chunk,
                bm25Score: rawBM25,
                semanticScore: semSim,
                combinedScore: combined,
                termCoverage: termCoverage,
                matchedTerms: matchedTerms
            ))
        }

        hits.sort { $0.combinedScore > $1.combinedScore }

        // Trace only: first-pass fused order (before MaxSim re-rank).
        var traceAlign: [Int64: [String: Any]] = [:]
        let tracePreRank: [Int64: Int] = AnswerTrace.isActive
            ? Dictionary(uniqueKeysWithValues: hits.prefix(40).enumerated().map { ($1.chunk.id, $0 + 1) })
            : [:]
        let traceRerankStart = AnswerTrace.start()

        // Rerank top 12 candidates using ColBERT-style token-level MaxSim weighted heavily on body text
        // so reworded questions and exact pages/cues surface at the top (skip in lowMemoryMode for <= 30 MB MCP RSS).
        let rerankCount = min(12, hits.count)
        if !database.lowMemoryMode && rerankCount > 1 && !contentTerms.isEmpty {
            let rerankTokens = Array(orderedStrictTerms.prefix(10))
            var reranked: [(hit: SearchHit, score: Double)] = []
            reranked.reserveCapacity(rerankCount)
            for i in 0..<rerankCount {
                let h = hits[i]
                let bodyAlign = embedder.maxSimAlignment(
                    queryTokens: rerankTokens,
                    documentText: h.chunk.text,
                    language: queryLang
                )
                let combinedDoc = "\(h.chunk.documentTitle) \(h.chunk.heading ?? "") \(h.chunk.documentAuthor ?? "") \(h.chunk.text)"
                let fullAlign = embedder.maxSimAlignment(
                    queryTokens: rerankTokens,
                    documentText: combinedDoc,
                    language: queryLang
                )
                let meanBlend = (0.70 * bodyAlign.meanSim) + (0.30 * fullAlign.meanSim)
                let minBlend = (0.65 * bodyAlign.minSim) + (0.35 * fullAlign.minSim)
                let blended = (0.56 * h.combinedScore) + (0.30 * meanBlend) + (0.14 * minBlend)
                if AnswerTrace.isActive {
                    traceAlign[h.chunk.id] = [
                        "body_mean_sim": bodyAlign.meanSim, "body_min_sim": bodyAlign.minSim,
                        "full_mean_sim": fullAlign.meanSim, "full_min_sim": fullAlign.minSim,
                        "pre_rerank_fused": h.combinedScore, "blended": blended
                    ]
                }
                reranked.append((
                    SearchHit(
                        chunk: h.chunk,
                        bm25Score: h.bm25Score,
                        semanticScore: usesNeural ? h.semanticScore : max(h.semanticScore, meanBlend),
                        combinedScore: blended,
                        termCoverage: h.termCoverage,
                        matchedTerms: h.matchedTerms
                    ),
                    blended
                ))
            }
            reranked.sort { $0.score > $1.score }
            for i in 0..<rerankCount {
                hits[i] = reranked[i].hit
            }
        }

        AnswerTrace.stop("rerank", since: traceRerankStart)
        let finalHits = Array(hits.prefix(limit))
        AnswerTrace.recordRetrieval {
            [
                "query": trimmed,
                "limit": limit,
                "low_memory_mode": database.lowMemoryMode,
                "maxsim_rerank_ran": !database.lowMemoryMode && rerankCount > 1 && !contentTerms.isEmpty,
                "hits": finalHits.enumerated().map { idx, h -> [String: Any] in
                    var e: [String: Any] = [
                        "rank": idx + 1,
                        "chunk_id": h.chunk.id,
                        "document": h.chunk.documentTitle,
                        "locator": h.chunk.locator,
                        "keyword_bm25": h.bm25Score,
                        "keyword_rank": ftsRank[h.chunk.id].map { $0 as Any } ?? NSNull(),
                        "dense_cosine": semanticMap[h.chunk.id] ?? 0.0,
                        "dense_rank": semanticRank[h.chunk.id].map { $0 as Any } ?? NSNull(),
                        "fused_rank": tracePreRank[h.chunk.id].map { $0 as Any } ?? NSNull(),
                        "final_score": h.combinedScore,
                        "term_coverage": h.termCoverage
                    ]
                    if let a = traceAlign[h.chunk.id] { e["maxsim"] = a }
                    return e
                }
            ]
        }
        return finalHits
    }
}
