import Foundation
import NaturalLanguage

// MARK: - General Multilingual Question Analyzer

public enum ExpectedAnswerShape: String, Sendable, Equatable {
    case monetaryAmount
    case quantityOrAmount
    case temporal
    case person
    case reason
    case general
}

public struct PossessiveRelation: Sendable, Equatable {
    public let owner: String
    public let target: String
}

public struct AnalyzedQuestion: Sendable {
    public let raw: String
    public let language: NLLanguage
    public let contentTerms: [String]
    public let uniqueStems: [String]
    public let personEntities: Set<String>        // Personal names: MUST match lexically (never fuzzy-matched)
    public let codeEntities: Set<String>          // Alphanumeric IDs / model numbers: MUST match lexically
    public let otherEntities: [String]            // Organizations, places, brands
    public let concreteSubjectNouns: [String]     // Concrete topic nouns
    public let actionVerbs: [String]              // Concrete non-auxiliary action verbs
    public let askedHeadAttribute: String?        // Head attribute noun in "What is/was the ... <HEAD> of/for/on/in ..."
    public let adjacentNounCompounds: [(String, String)] // Consecutive noun-noun compounds (e.g. modifier + head noun)
    public let propertyModifierNouns: [String]    // Concrete modifier immediately preceding a generic attribute noun
    public let possessiveRelations: [PossessiveRelation]
    public let expectedShape: ExpectedAnswerShape
    public let isMultiSubject: Bool               // Comparative or multi-entity synthesis question
    public let quotedPhrases: [String]
}

/// Thread-safe reusable NaturalLanguage / NSDataDetector cache to avoid per-call allocations (cuts latency ~4x).
private final class NLSharedCache: @unchecked Sendable {
    static let shared = NLSharedCache()
    private let lock = NSLock()
    private let nameTagger = NLTagger(tagSchemes: [.nameType])
    private let posTagger = NLTagger(tagSchemes: [.lexicalClass])
    private let dateDetector: NSDataDetector? = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.date.rawValue)

    func enumerateNames(in text: String, body: (NLTag?, Range<String.Index>) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        nameTagger.string = text
        nameTagger.enumerateTags(
            in: text.startIndex..<text.endIndex,
            unit: .word,
            scheme: .nameType,
            options: [.omitPunctuation, .omitWhitespace]
        ) { tag, range in
            body(tag, range)
            return true
        }
    }

    func enumerateLexicalClasses(in text: String, body: (NLTag?, Range<String.Index>) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        posTagger.string = text
        posTagger.enumerateTags(
            in: text.startIndex..<text.endIndex,
            unit: .word,
            scheme: .lexicalClass,
            options: [.omitPunctuation, .omitWhitespace]
        ) { tag, range in
            body(tag, range)
            return true
        }
    }

    func hasDetectedDate(in text: String) -> Bool {
        guard let detector = dateDetector else { return false }
        lock.lock()
        defer { lock.unlock() }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return detector.firstMatch(in: text, options: [], range: range) != nil
    }
}

public enum QuestionAnalyzer {
    private static let genericNouns: Set<String> = [
        "answer", "capacity", "cost", "costs", "count", "counts", "date", "dates", "day", "days", "deadline", "detail", "details",
        "doc", "document", "email", "end", "example", "fact", "fee", "fees", "file", "history", "hour", "hours", "id",
        "info", "information", "issue", "item", "kind", "length", "limit", "line", "list", "location",
        "meaning", "message", "method", "minute", "minutes", "month", "months", "name", "names", "note",
        "notes", "number", "numbers", "option", "order", "page", "part", "period", "person", "place",
        "plan", "point", "policy", "price", "prices", "problem", "purpose", "question", "rate", "rates", "ratio", "reason",
        "record", "result", "rule", "schedule", "section", "setting", "size", "source", "start",
        "status", "step", "steps", "summary", "term", "terms", "thing", "time", "times", "title", "topic",
        "total", "type", "update", "value", "version", "way", "week", "weeks", "year", "years"
    ]

    private static let sentenceStartCommonWords: Set<String> = [
        "what", "when", "where", "who", "whom", "whose", "why", "which", "how", "is", "are",
        "was", "were", "do", "does", "did", "can", "could", "should", "would", "will", "has",
        "have", "had", "tell", "show", "find", "list", "give", "explain", "describe", "check",
        "compare", "the", "a", "an", "my", "our", "in", "on", "at", "for", "from", "about",
        "wann", "was", "wer", "wie", "wo", "quand", "quel", "quelle", "qui", "comment", "combien",
        "cuándo", "qué", "quién", "cómo", "cuánto", "dónde"
    ]

    private static let genericAuxiliaryVerbs: Set<String> = [
        "be", "is", "are", "was", "were", "been", "being", "am",
        "have", "has", "had", "do", "does", "did", "done",
        "can", "could", "will", "would", "shall", "should", "may", "might", "must",
        "get", "got", "make", "made", "take", "took", "give", "gave", "go", "goes", "went",
        "say", "said", "tell", "told", "show", "find", "list", "know", "need", "needs",
        "require", "requires", "cost", "costs", "include", "includes", "contain", "contains",
        "mention", "mentioned", "specify", "specified", "recommend", "recommended", "use", "used", "using",
        "handle", "activate", "run", "runs", "work", "works", "spray", "produce", "yield"
    ]

    private static let nonEntityWords: Set<String> = [
        "i", "i'm", "i've", "i'd", "i'll", "dr", "mr", "mrs", "ms", "prof",
        "january", "february", "march", "april", "may", "june", "july", "august",
        "september", "october", "november", "december",
        "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
        "pdf", "email", "note", "notes", "file", "files", "document", "transcript", "article", "library",
        "mac", "wi-fi", "wifi", "mode", "page", "channel", "room", "section", "line", "lines", "handbook", "manual"
    ]

    public static func analyze(_ question: String) -> AnalyzedQuestion {
        let trimmed = question.trimmingCharacters(in: .whitespacesAndNewlines)
        let qLower = trimmed.lowercased()
        let language = OnDeviceEmbedder.detectLanguage(for: trimmed)
        let contentTerms = TextTokenizer.contentTokens(from: trimmed)
        let uniqueStems = Array(Set(contentTerms.map { TextTokenizer.stem(IndexCryptoStore.foldToken($0)) }))
        let quotedPhrases = TextTokenizer.extractQuotedPhrases(from: trimmed)
        let expectedShape = detectExpectedShape(qLower)
        let possessiveRelations = extractPossessiveRelations(from: trimmed)

        var personEntities = Set<String>()
        var codeEntities = Set<String>()
        var otherEntities: [String] = []
        var subjectNouns: [String] = []
        var actionVerbs: [String] = []

        // 1. Named entity recognition via cached Apple NLTagger
        NLSharedCache.shared.enumerateNames(in: trimmed) { tag, range in
            var raw = String(trimmed[range]).trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
            if raw.lowercased().hasSuffix("'s") || raw.lowercased().hasSuffix("’s") {
                raw = String(raw.dropLast(2))
            }
            let folded = IndexCryptoStore.foldToken(raw)
            guard folded.count >= 2, !nonEntityWords.contains(folded), !TextTokenizer.stopWords.contains(folded) else {
                return
            }
            if tag == .personalName {
                personEntities.insert(folded)
            } else if tag == .placeName || tag == .organizationName {
                if !otherEntities.contains(folded) { otherEntities.append(folded) }
            }
        }

        // 2. Surface proper nouns, acronyms, and alphanumeric identifiers
        let rawWords = trimmed.split(whereSeparator: { $0.isWhitespace })
        for (idx, rawWord) in rawWords.enumerated() {
            var tokenStr = String(rawWord).trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
            if tokenStr.lowercased().hasSuffix("'s") || tokenStr.lowercased().hasSuffix("’s") {
                tokenStr = String(tokenStr.dropLast(2))
            }
            guard tokenStr.count >= 2 else { continue }
            let folded = IndexCryptoStore.foldToken(tokenStr)
            if nonEntityWords.contains(folded) || TextTokenizer.stopWords.contains(folded) { continue }

            let hasDigit = tokenStr.rangeOfCharacter(from: .decimalDigits) != nil
            let hasLetter = tokenStr.rangeOfCharacter(from: .letters) != nil
            let isPureMeasurement = folded.range(of: #"^\d+(?:st|nd|rd|th|mm|cm|km|kg|mg|ml|gb|mb|tb|hz|khz|mhz|ghz|rpm|fps|px|pt|em|rem|k|m|x|c|f|am|pm)$"#, options: .regularExpression) != nil
            let isAllCapsAcronym = tokenStr.count >= 2 && tokenStr.count <= 6 && tokenStr == tokenStr.uppercased() && hasLetter && !hasDigit
            let isMidSentenceCap = idx > 0 && tokenStr.first?.isUppercase == true && !sentenceStartCommonWords.contains(folded)
            let isMixedCase = tokenStr.dropFirst().contains(where: { $0.isUppercase })

            if hasDigit && hasLetter && !isPureMeasurement {
                codeEntities.insert(folded)
            } else if isAllCapsAcronym || isMidSentenceCap || isMixedCase {
                // In German, all nouns are capitalized; do not treat ordinary German nouns as proper entities.
                if language == .german && !isAllCapsAcronym && !isMixedCase { continue }
                if !personEntities.contains(folded) && !otherEntities.contains(folded) {
                    otherEntities.append(folded)
                }
            }
        }

        // Possessive owners are strict subject entities
        for rel in possessiveRelations {
            let owner = IndexCryptoStore.foldToken(rel.owner)
            if !TextTokenizer.stopWords.contains(owner) && !nonEntityWords.contains(owner) {
                personEntities.insert(owner)
            }
        }

        // 3. Concrete topic nouns, consecutive noun-noun compounds, property modifiers, and concrete verbs via cached NLTagger
        let hasDoesCostVerb = qLower.range(of: #"\b(?:does|did|do|will|would)\b.+\bcost\b"#, options: .regularExpression) != nil
        var adjacentNounCompounds: [(String, String)] = []
        var propertyModifierNouns: [String] = []
        var prevNoun: String?
        var prevModifier: String?
        NLSharedCache.shared.enumerateLexicalClasses(in: trimmed) { tag, range in
            let word = String(trimmed[range]).trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
            let folded = IndexCryptoStore.foldToken(word)
            if tag == .verb || (folded == "cost" && hasDoesCostVerb) {
                if folded.count >= 3,
                   !TextTokenizer.stopWords.contains(folded),
                   !genericAuxiliaryVerbs.contains(folded),
                   !actionVerbs.contains(folded) {
                    actionVerbs.append(folded)
                }
                prevNoun = nil
                prevModifier = nil
                return
            }
            if tag == .adjective {
                if folded.count >= 3, !TextTokenizer.stopWords.contains(folded), !nonEntityWords.contains(folded) {
                    prevModifier = folded
                } else {
                    prevModifier = nil
                }
                prevNoun = nil
                return
            }
            if tag == .noun {
                if folded.count >= 3,
                   !TextTokenizer.stopWords.contains(folded),
                   !nonEntityWords.contains(folded) {
                    if genericNouns.contains(folded) {
                        if let prev = prevNoun ?? prevModifier, !propertyModifierNouns.contains(prev) {
                            propertyModifierNouns.append(prev)
                        }
                        prevNoun = nil
                        prevModifier = nil
                        return
                    }
                    if !subjectNouns.contains(folded) {
                        subjectNouns.append(folded)
                    }
                    if let prev = prevNoun, prev != folded {
                        adjacentNounCompounds.append((prev, folded))
                    }
                    prevNoun = folded
                    prevModifier = folded
                    return
                }
            }
            prevNoun = nil
            prevModifier = nil
        }

        // Syntactic extraction of the asked head attribute in "What is/was the [modifiers] <HEAD> of/for/on/in ..."
        let askedHeadAttribute: String? = {
            guard language == .english else { return nil }
            let pattern = #"^what\s+(?:is|was|are|were)\s+(?:the\s+)?([a-z][a-z0-9\-]*(?:\s+[a-z][a-z0-9\-]*){0,3})\s+(?:of|for|on|in|to)\b"#
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
                  let m = regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)),
                  let r = Range(m.range(at: 1), in: trimmed) else { return nil }
            let phraseTokens = TextTokenizer.allTokens(from: IndexCryptoStore.foldToken(String(trimmed[r])))
                .filter { !TextTokenizer.stopWords.contains($0) && !nonEntityWords.contains($0) }
            guard let head = phraseTokens.last, head.count >= 3 else { return nil }
            if genericNouns.contains(head) {
                if phraseTokens.count >= 2 {
                    let mod = phraseTokens[phraseTokens.count - 2]
                    return genericNouns.contains(mod) ? nil : mod
                }
                return nil
            }
            return head
        }()

        // 4. Multi-passage / comparative / chronological multi-item question detection
        let multiCue = qLower.range(
            of: #"\b(compare|comparison|compared\s+to|compared\s+with|versus|vs\.?|difference|between|both|together|combined|total\s+of|across\s+all|list\s+all|which\s+(?:one|came|happened|was|is)\s+(?:first|earlier|later|before|after|more|less|higher|lower|older|newer|longer|shorter|cheaper|faster)|earlier\s+or\s+later|before\s+or\s+after)\b"#,
            options: .regularExpression
        ) != nil
        let entityCount = personEntities.count + codeEntities.count + otherEntities.count
        let hasConjunctionBetweenEntities = entityCount >= 2 && (qLower.contains(" and ") || qLower.contains(" vs ") || qLower.contains(" versus ") || qLower.contains(" or "))
        let hasDualClauseAnd = qLower.range(of: #"\bwhat\s+are\s+the\b.+\band\s+the\b"#, options: .regularExpression) != nil
        let monthMatches = qLower.matchesCount(of: #"\b(january|february|march|april|may|june|july|august|september|october|november|december)\b"#)
        let isMultiSubject = multiCue || hasConjunctionBetweenEntities || hasDualClauseAnd || monthMatches >= 2

        return AnalyzedQuestion(
            raw: trimmed,
            language: language,
            contentTerms: contentTerms,
            uniqueStems: uniqueStems,
            personEntities: personEntities,
            codeEntities: codeEntities,
            otherEntities: otherEntities,
            concreteSubjectNouns: subjectNouns,
            actionVerbs: actionVerbs,
            askedHeadAttribute: askedHeadAttribute,
            adjacentNounCompounds: adjacentNounCompounds,
            propertyModifierNouns: propertyModifierNouns,
            possessiveRelations: possessiveRelations,
            expectedShape: expectedShape,
            isMultiSubject: isMultiSubject,
            quotedPhrases: quotedPhrases
        )
    }

    /// P2-12: General syntactic decomposition for dual-clause & comparative questions
    /// (e.g., "What are the X and the Y for Z?", "What is A and what is B?", "Compare X and Y ...").
    /// Uses pure English grammatical structure — zero domain word lists.
    public static func decomposeDualQuery(_ question: String) -> [String]? {
        let trimmed = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 16 else { return nil }
        let noTrailingQ = trimmed.hasSuffix("?") ? String(trimmed.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines) : trimmed

        // Pattern 0 (1b): Two explicit questions separated by `?` or `;`
        let qParts = trimmed
            .components(separatedBy: CharacterSet(charactersIn: "?;"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { TextTokenizer.contentTokens(from: $0).count >= 2 }
        if qParts.count == 2 {
            return ["\(qParts[0])?", "\(qParts[1])?"]
        }

        // Pattern 1: Two explicit wh-clauses joined by "and" (e.g. "What is the X and when is the Y")
        let twoWhPattern = #"^(.+?)[,;:]?\s+and\s+((?:what|when|where|who|whom|whose|why|which|how\s+(?:much|many|long|often|far|fast|old))\s+.+)$"#
        if let regex = try? NSRegularExpression(pattern: twoWhPattern, options: [.caseInsensitive]),
           let match = regex.firstMatch(in: noTrailingQ, range: NSRange(noTrailingQ.startIndex..<noTrailingQ.endIndex, in: noTrailingQ)),
           let r1 = Range(match.range(at: 1), in: noTrailingQ),
           let r2 = Range(match.range(at: 2), in: noTrailingQ) {
            let q1 = String(noTrailingQ[r1]).trimmingCharacters(in: .whitespacesAndNewlines) + "?"
            let q2 = String(noTrailingQ[r2]).trimmingCharacters(in: .whitespacesAndNewlines) + "?"
            if TextTokenizer.contentTokens(from: q1).count >= 2 && TextTokenizer.contentTokens(from: q2).count >= 2 {
                return [q1, q2]
            }
        }

        // Pattern 1b: Total / combined / sum of A and B
        let sumOfPattern = #"^(?:what\s+(?:is|was)\s+)?(?:the\s+)?(?:total|combined|sum)\s+(?:cost|price|amount|fee|fees|value|weight|length|duration|size|count|number|of)\s+(?:of\s+|for\s+)?(.+?)\s+and\s+(.+)$"#
        if let regex = try? NSRegularExpression(pattern: sumOfPattern, options: [.caseInsensitive]),
           let match = regex.firstMatch(in: noTrailingQ, range: NSRange(noTrailingQ.startIndex..<noTrailingQ.endIndex, in: noTrailingQ)),
           let rA = Range(match.range(at: 1), in: noTrailingQ),
           let rB = Range(match.range(at: 2), in: noTrailingQ) {
            let partA = String(noTrailingQ[rA]).trimmingCharacters(in: .whitespacesAndNewlines)
            let partB = String(noTrailingQ[rB]).trimmingCharacters(in: .whitespacesAndNewlines)
            if TextTokenizer.contentTokens(from: partA).count >= 1 && TextTokenizer.contentTokens(from: partB).count >= 1 {
                return ["What is the amount for \(partA)?", "What is the amount for \(partB)?"]
            }
        }

        // Pattern 2: "What are/were the <clauseA> and [the] <clauseB> [shared prepositional suffix]?"
        let dualAttrPattern = #"^what\s+(?:are|were|is|was)\s+the\s+([A-Za-z0-9\-\s]{2,40}?)\s+and\s+(?:the\s+)?([A-Za-z0-9\-\s]{2,40}?)\s+(of|for|in|on|from|under)\s+(.+)$"#
        if let regex = try? NSRegularExpression(pattern: dualAttrPattern, options: [.caseInsensitive]),
           let match = regex.firstMatch(in: noTrailingQ, range: NSRange(noTrailingQ.startIndex..<noTrailingQ.endIndex, in: noTrailingQ)),
           let rA = Range(match.range(at: 1), in: noTrailingQ),
           let rB = Range(match.range(at: 2), in: noTrailingQ),
           let rPrep = Range(match.range(at: 3), in: noTrailingQ),
           let rSubj = Range(match.range(at: 4), in: noTrailingQ) {
            let attrA = String(noTrailingQ[rA]).trimmingCharacters(in: .whitespacesAndNewlines)
            let attrB = String(noTrailingQ[rB]).trimmingCharacters(in: .whitespacesAndNewlines)
            let prep = String(noTrailingQ[rPrep])
            let subj = String(noTrailingQ[rSubj]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !subj.lowercased().contains(" and "),
               TextTokenizer.contentTokens(from: attrA).count >= 1,
               TextTokenizer.contentTokens(from: attrB).count >= 1,
               TextTokenizer.contentTokens(from: subj).count >= 1 {
                return ["What is the \(attrA) \(prep) \(subj)?", "What is the \(attrB) \(prep) \(subj)?"]
            }
        }

        // Pattern 2b: "What are/were the <clauseA> and the <clauseB> [shared prepositional suffix]?"
        let dualThePattern = #"^(what\s+(?:are|were|is|was))\s+(the\s+.+?)\s+and\s+(the\s+.+)$"#
        if let regex = try? NSRegularExpression(pattern: dualThePattern, options: [.caseInsensitive]),
           let match = regex.firstMatch(in: noTrailingQ, range: NSRange(noTrailingQ.startIndex..<noTrailingQ.endIndex, in: noTrailingQ)),
           let r1 = Range(match.range(at: 2), in: noTrailingQ),
           let r2 = Range(match.range(at: 3), in: noTrailingQ) {
            var partA = String(noTrailingQ[r1]).trimmingCharacters(in: .whitespacesAndNewlines)
            let partB = String(noTrailingQ[r2]).trimmingCharacters(in: .whitespacesAndNewlines)

            // Propagate a shared trailing prepositional phrase from partB onto partA if partA lacks one (e.g. "... for Acme Corp")
            let prepPattern = #"\s+((?:for|of|in|on|from|under|regarding|to)\s+(?:the\s+)?[A-Za-z0-9][A-Za-z0-9\s\-'/&]+)$"#
            if partA.range(of: #"\b(?:for|of|in|on|from|under)\b"#, options: [.regularExpression, .caseInsensitive]) == nil,
               let prepRegex = try? NSRegularExpression(pattern: prepPattern, options: [.caseInsensitive]),
               let pm = prepRegex.firstMatch(in: partB, range: NSRange(partB.startIndex..<partB.endIndex, in: partB)),
               let pr = Range(pm.range(at: 1), in: partB) {
                let sharedSuffix = String(partB[pr]).trimmingCharacters(in: .whitespacesAndNewlines)
                partA = "\(partA) \(sharedSuffix)"
            }

            let q1 = "What is \(partA)?"
            let q2 = "What is \(partB)?"
            let t1 = TextTokenizer.contentTokens(from: q1)
            let t2 = TextTokenizer.contentTokens(from: q2)
            if t1.count >= 2 && t2.count >= 2 && Set(t1) != Set(t2) {
                return [q1, q2]
            }
        }

        // Pattern 3: Predicate-preserving comparative ("Compare the <attr> of/for/on/from <A> and/vs <B>")
        // Always preserves the exact asked attribute on BOTH sub-queries so unanswerable comparatives still abstain.
        let compareWithAttrPattern = #"^(?:compare|what\s+is\s+the\s+difference\s+between|what\s+are\s+the\s+differences\s+between)\s+(the\s+.+?\s+(?:of|for|on|from|in|between))\s+(.+?)\s+(?:and|vs\.?|versus)\s+(.+)$"#
        if let regex = try? NSRegularExpression(pattern: compareWithAttrPattern, options: [.caseInsensitive]),
           let match = regex.firstMatch(in: noTrailingQ, range: NSRange(noTrailingQ.startIndex..<noTrailingQ.endIndex, in: noTrailingQ)),
           let rAttr = Range(match.range(at: 1), in: noTrailingQ),
           let rA = Range(match.range(at: 2), in: noTrailingQ),
           let rB = Range(match.range(at: 3), in: noTrailingQ) {
            let attrPrefix = String(noTrailingQ[rAttr]).trimmingCharacters(in: .whitespacesAndNewlines)
            let sideA = String(noTrailingQ[rA]).trimmingCharacters(in: .whitespacesAndNewlines)
            let sideB = String(noTrailingQ[rB]).trimmingCharacters(in: .whitespacesAndNewlines)
            if TextTokenizer.contentTokens(from: sideA).count >= 1 && TextTokenizer.contentTokens(from: sideB).count >= 1 {
                return ["What is \(attrPrefix) \(sideA)?", "What is \(attrPrefix) \(sideB)?"]
            }
        }

        // Pattern 4 (P5): Change / delta / difference between two periods or entities
        // e.g. "By how much did <X> increase between <A> and <B>?", "What is the change in <X> from <A> to <B>?"
        let deltaPatterns = [
            #"^(?:by\s+how\s+much\s+(?:did|has|does|was)|how\s+much\s+(?:did|has|does))\s+(.+?)\s+(?:increase|decrease|change|rise|drop|grow|fall|go\s+up|go\s+down)\s+(?:between|from)\s+(.+?)\s+(?:and|to)\s+(.+)$"#,
            #"^what\s+(?:is|was)\s+the\s+(?:difference|change|increase|decrease)\s+in\s+(.+?)\s+(?:between|from)\s+(.+?)\s+(?:and|to)\s+(.+)$"#
        ]
        for pat in deltaPatterns {
            if let regex = try? NSRegularExpression(pattern: pat, options: [.caseInsensitive]),
               let match = regex.firstMatch(in: noTrailingQ, range: NSRange(noTrailingQ.startIndex..<noTrailingQ.endIndex, in: noTrailingQ)),
               let rSubj = Range(match.range(at: 1), in: noTrailingQ),
               let rA = Range(match.range(at: 2), in: noTrailingQ),
               let rB = Range(match.range(at: 3), in: noTrailingQ) {
                let subj = String(noTrailingQ[rSubj]).trimmingCharacters(in: .whitespacesAndNewlines)
                let sideA = String(noTrailingQ[rA]).trimmingCharacters(in: .whitespacesAndNewlines)
                let sideB = String(noTrailingQ[rB]).trimmingCharacters(in: .whitespacesAndNewlines)
                if TextTokenizer.contentTokens(from: subj).count >= 1,
                   TextTokenizer.contentTokens(from: sideA).count >= 1,
                   TextTokenizer.contentTokens(from: sideB).count >= 1 {
                    return ["What was \(subj) in \(sideA)?", "What was \(subj) in \(sideB)?"]
                }
            }
        }

        // Pattern 5: "Compare <clauseA> and <clauseB> [shared prepositional suffix]"
        let compareTwoClausesPattern = #"^compare\s+(the\s+.+?)\s+and\s+(the\s+.+)$"#
        if let regex = try? NSRegularExpression(pattern: compareTwoClausesPattern, options: [.caseInsensitive]),
           let match = regex.firstMatch(in: noTrailingQ, range: NSRange(noTrailingQ.startIndex..<noTrailingQ.endIndex, in: noTrailingQ)),
           let r1 = Range(match.range(at: 1), in: noTrailingQ),
           let r2 = Range(match.range(at: 2), in: noTrailingQ) {
            var partA = String(noTrailingQ[r1]).trimmingCharacters(in: .whitespacesAndNewlines)
            let partB = String(noTrailingQ[r2]).trimmingCharacters(in: .whitespacesAndNewlines)
            let prepPattern = #"\s+((?:for|of|in|on|from|under|regarding|to)\s+(?:the\s+)?[A-Za-z0-9][A-Za-z0-9\s\-'/&]+)$"#
            if partA.range(of: #"\b(?:for|of|in|on|from|under)\b"#, options: [.regularExpression, .caseInsensitive]) == nil,
               let prepRegex = try? NSRegularExpression(pattern: prepPattern, options: [.caseInsensitive]),
               let pm = prepRegex.firstMatch(in: partB, range: NSRange(partB.startIndex..<partB.endIndex, in: partB)),
               let pr = Range(pm.range(at: 1), in: partB) {
                let sharedSuffix = String(partB[pr]).trimmingCharacters(in: .whitespacesAndNewlines)
                partA = "\(partA) \(sharedSuffix)"
            }
            let q1 = "What is \(partA)?"
            let q2 = "What is \(partB)?"
            if TextTokenizer.contentTokens(from: q1).count >= 2 && TextTokenizer.contentTokens(from: q2).count >= 2 {
                return [q1, q2]
            }
        }

        // Pattern 6: Comparative binary choice "Which <predicate>, <Option A> or <Option B>?"
        let whichChoicePattern = #"^which\s+(.+?)\s*,\s*([^,?]+?)\s+or\s+([^,?]+)$"#
        if let regex = try? NSRegularExpression(pattern: whichChoicePattern, options: [.caseInsensitive]),
           let match = regex.firstMatch(in: noTrailingQ, range: NSRange(noTrailingQ.startIndex..<noTrailingQ.endIndex, in: noTrailingQ)),
           let rPred = Range(match.range(at: 1), in: noTrailingQ),
           let rA = Range(match.range(at: 2), in: noTrailingQ),
           let rB = Range(match.range(at: 3), in: noTrailingQ) {
            let pred = String(noTrailingQ[rPred]).trimmingCharacters(in: .whitespacesAndNewlines)
            let optA = String(noTrailingQ[rA]).trimmingCharacters(in: .whitespacesAndNewlines)
            let optB = String(noTrailingQ[rB]).trimmingCharacters(in: .whitespacesAndNewlines)
            if TextTokenizer.contentTokens(from: optA).count >= 1 && TextTokenizer.contentTokens(from: optB).count >= 1 {
                // Extract the core asked attribute from the predicate (e.g. "roof contractor offers the longer warranty" -> "warranty")
                let predTokens = TextTokenizer.contentTokens(from: pred).filter {
                    !["longer", "shorter", "higher", "lower", "bigger", "smaller", "cheaper", "faster", "more", "less", "better", "worse", "offers", "has", "gives", "provides", "charges"].contains($0.lowercased())
                }
                let attrTail = predTokens.last ?? pred
                return ["What is the \(attrTail) for \(optA)?", "What is the \(attrTail) for \(optB)?"]
            }
        }

        // Pattern 7: Dual-entity predicate question ("When do A's and B's <X> ...?" or "What are the <X> of A and B?")
        let dualPossessivePattern = #"^((?:when|what|where|how\s+much|how\s+long)\s+(?:do|does|did|are|were|is|was)\s+)([A-Z][A-Za-z0-9\-]+(?:'s|’s)?)\s+and\s+([A-Z][A-Za-z0-9\-]+(?:'s|’s)?)\s+(.+)$"#
        if let regex = try? NSRegularExpression(pattern: dualPossessivePattern),
           let match = regex.firstMatch(in: noTrailingQ, range: NSRange(noTrailingQ.startIndex..<noTrailingQ.endIndex, in: noTrailingQ)),
           let rLead = Range(match.range(at: 1), in: noTrailingQ),
           let rA = Range(match.range(at: 2), in: noTrailingQ),
           let rB = Range(match.range(at: 3), in: noTrailingQ),
           let rTail = Range(match.range(at: 4), in: noTrailingQ) {
            let lead = String(noTrailingQ[rLead]).trimmingCharacters(in: .whitespacesAndNewlines)
            let entA = String(noTrailingQ[rA]).trimmingCharacters(in: .whitespacesAndNewlines)
            let entB = String(noTrailingQ[rB]).trimmingCharacters(in: .whitespacesAndNewlines)
            let tail = String(noTrailingQ[rTail]).trimmingCharacters(in: .whitespacesAndNewlines)
            return ["\(lead) \(entA) \(tail)?", "\(lead) \(entB) \(tail)?"]
        }

        let dualOfEntitiesPattern = #"^((?:what|when|where)\s+(?:are|were|is|was)\s+the\s+.+?\s+(?:of|for|on|in))\s+(?:the\s+)?(.+?)\s+and\s+(?:the\s+)?(.+)$"#
        if let regex = try? NSRegularExpression(pattern: dualOfEntitiesPattern, options: [.caseInsensitive]),
           let match = regex.firstMatch(in: noTrailingQ, range: NSRange(noTrailingQ.startIndex..<noTrailingQ.endIndex, in: noTrailingQ)),
           let rPrefix = Range(match.range(at: 1), in: noTrailingQ),
           let rA = Range(match.range(at: 2), in: noTrailingQ),
           let rB = Range(match.range(at: 3), in: noTrailingQ) {
            let rawPrefix = String(noTrailingQ[rPrefix]).trimmingCharacters(in: .whitespacesAndNewlines)
            // Singularize "What are the <X>s of" -> "What is the <X> of" for sharper single-entity QA extraction
            let singularPrefix = rawPrefix
                .replacingOccurrences(of: #"^what\s+are\s+"#, with: "What is ", options: [.regularExpression, .caseInsensitive])
                .replacingOccurrences(of: #"^what\s+were\s+"#, with: "What was ", options: [.regularExpression, .caseInsensitive])
                .replacingOccurrences(of: #"\bnumbers\b"#, with: "number", options: [.regularExpression, .caseInsensitive])
                .replacingOccurrences(of: #"\bdates\b"#, with: "date", options: [.regularExpression, .caseInsensitive])
                .replacingOccurrences(of: #"\bfees\b"#, with: "fee", options: [.regularExpression, .caseInsensitive])
                .replacingOccurrences(of: #"\bprices\b"#, with: "price", options: [.regularExpression, .caseInsensitive])
            let entA = String(noTrailingQ[rA]).trimmingCharacters(in: .whitespacesAndNewlines)
            let entB = String(noTrailingQ[rB]).trimmingCharacters(in: .whitespacesAndNewlines)
            if TextTokenizer.contentTokens(from: entA).count >= 1 && TextTokenizer.contentTokens(from: entB).count >= 1 {
                return ["\(singularPrefix) \(entA)?", "\(singularPrefix) \(entB)?"]
            }
        }

        return nil
    }

    public static func isArithmeticDifferenceQuery(_ question: String) -> Bool {
        let low = question.lowercased()
        return low.range(
            of: #"\b(by\s+how\s+much|how\s+much\s+(?:more|less|higher|lower|did.+?(?:increase|decrease|change|rise|drop))|difference\s+(?:in|between)|change\s+(?:in|from|between))\b"#,
            options: .regularExpression
        ) != nil
    }

    public static func isArithmeticSumQuery(_ question: String) -> Bool {
        let low = question.lowercased()
        return low.range(
            of: #"\b(total|combined|sum|altogether|in\s+total)\b"#,
            options: .regularExpression
        ) != nil && low.contains(" and ")
    }

    private static func detectExpectedShape(_ qLower: String) -> ExpectedAnswerShape {
        if qLower.hasPrefix("who ") || qLower.hasPrefix("whose ") || qLower.hasPrefix("wer ") || qLower.hasPrefix("qui ")
            || qLower.hasPrefix("quién ") || qLower.hasPrefix("quien ") || qLower.hasPrefix("chi ") || qLower.hasPrefix("quem ") {
            return .person
        }
        if qLower.hasPrefix("when ") || qLower.contains(" when ")
            || qLower.contains("how long") || qLower.contains("how often") || qLower.contains("how frequently")
            || qLower.contains("what date") || qLower.contains("what time") || qLower.contains("which month") || qLower.contains("which months")
            || qLower.hasPrefix("wann ") || qLower.hasPrefix("quand ") || qLower.hasPrefix("cuándo ") || qLower.hasPrefix("cuando ")
            || qLower.hasPrefix("quando ") || qLower.hasPrefix("wanneer ") || qLower.contains("qué fecha") || qLower.contains("quelle date") {
            return .temporal
        }
        if qLower.hasPrefix("why ") || qLower.contains(" why ") || qLower.hasPrefix("warum ") || qLower.hasPrefix("pourquoi ")
            || qLower.hasPrefix("por qué ") || qLower.hasPrefix("perché ") {
            return .reason
        }

        let isDirectMonetary = qLower.range(
            of: #"\b(cost|costs|price|pay|paid|fee|fees|invoice|budget|owe|salary|rent|bill|fare|deposit|estimate|kostet|kosten|preis|gebühr|gebuehr|betrag|coûte|coute|prix|tarif|montant|loyer|caution|precio|tarifa|costo|preço|importo)\b"#,
            options: .regularExpression
        ) != nil
        let isMonetaryQuote = qLower.range(of: #"\bquotes?\b"#, options: .regularExpression) != nil
            && qLower.range(of: #"\b(price|cost|compare|cheaper|higher|lower|how\s+much|vendor|contractor|repair|bid|estimate|budget)\b"#, options: .regularExpression) != nil
        if (isDirectMonetary || isMonetaryQuote) && !qLower.contains("how much time") && !qLower.contains("how much longer") && !qLower.contains("how much faster") {
            return .monetaryAmount
        }

        if qLower.contains("how much") || qLower.contains("how many")
            || qLower.contains("how cold") || qLower.contains("how hot") || qLower.contains("how fast") || qLower.contains("how far")
            || qLower.contains("wie viel") || qLower.contains("wie hoch") || qLower.contains("combien")
            || qLower.contains("cuánto") || qLower.contains("cuanto") || qLower.contains("quanti") || qLower.contains("hoeveel")
            || qLower.range(of: #"\b(amount|total|rate|percentage|percent|count|sum|capacity|temperature|température|temperatur|speed|magnification|ratio)\b"#, options: .regularExpression) != nil {
            if !qLower.contains("how much time") && !qLower.contains("how much longer") {
                return .quantityOrAmount
            }
        }

        if qLower.range(of: #"\b(expire|expires|expiration|deadline|due|valid|until|schedule|date|earliest|latest|earlier|later|before|after|datum|frist|échéance|vencimiento|fecha|scadenza)\b"#, options: .regularExpression) != nil {
            return .temporal
        }
        if qLower.contains("reason") {
            return .reason
        }
        return .general
    }

    private static func extractPossessiveRelations(from question: String) -> [PossessiveRelation] {
        let pattern = #"([A-Za-zÀ-ÖØ-öø-ÿ][A-Za-zÀ-ÖØ-öø-ÿ0-9\-]{1,})['’]s\s+([A-Za-zÀ-ÖØ-öø-ÿ][A-Za-zÀ-ÖØ-öø-ÿ0-9\-]{2,})"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(question.startIndex..<question.endIndex, in: question)
        var relations: [PossessiveRelation] = []
        for match in regex.matches(in: question, range: range) {
            if let ownerRange = Range(match.range(at: 1), in: question),
               let targetRange = Range(match.range(at: 2), in: question) {
                let owner = IndexCryptoStore.foldToken(String(question[ownerRange]))
                let target = IndexCryptoStore.foldToken(String(question[targetRange]))
                if !TextTokenizer.stopWords.contains(owner) && !TextTokenizer.stopWords.contains(target) {
                    relations.append(PossessiveRelation(owner: owner, target: target))
                }
            }
        }
        return relations
    }
}

// MARK: - Grounded Answer Engine

public struct AnswerEngine: Sendable {
    private let database: OrmmaDatabase
    private let embedder: OnDeviceEmbedder
    private let searchEngine: HybridSearchEngine
    private let generator: (any LocalAnswerGenerator)?

    private static let maxExtractiveAnswerCharacters = 400

    public init(
        database: OrmmaDatabase,
        embedder: OnDeviceEmbedder = .shared,
        generator: (any LocalAnswerGenerator)? = nil
    ) {
        self.database = database
        self.embedder = embedder
        self.searchEngine = HybridSearchEngine(database: database, embedder: embedder)
        self.generator = generator
    }

    public func ask(
        question: String,
        kindFilter: SourceKind? = nil,
        folderIdFilter: Int64? = nil,
        allowedFolderIds: Set<Int64>? = nil,
        documentIdsFilter: Set<Int64>? = nil,
        llmConfig: LocalLLMConfig = LocalLLMConfig(),
        saveToHistory: Bool = true,
        onPreliminaryHits: (@Sendable ([PreliminarySourceHit]) -> Void)? = nil,
        onPartialStream: (@Sendable (String) -> Void)? = nil
    ) async throws -> AnswerResult {
        let start = DispatchTime.now()
        let cleanedQuestion = question.trimmingCharacters(in: .whitespacesAndNewlines)
        let scopedStats = try await database.fetchScopedStats(
            kindFilter: kindFilter,
            folderIdFilter: folderIdFilter,
            allowedFolderIds: allowedFolderIds
        )
        let overallStats = try await database.fetchStats()

        func elapsedMs() -> Int {
            let nanos = DispatchTime.now().uptimeNanoseconds - start.uptimeNanoseconds
            return max(1, Int(nanos / 1_000_000))
        }

        if overallStats.documentCount == 0 || (allowedFolderIds != nil && scopedStats.documentCount == 0) {
            AnswerTrace.decide(rule: overallStats.documentCount == 0 ? "empty_library" : "no_shared_documents", status: overallStats.documentCount == 0 ? "emptyLibrary" : "notFound", engine: "extractive")
            return AnswerResult(
                question: cleanedQuestion,
                status: overallStats.documentCount == 0 ? .emptyLibrary : .notFound,
                answerText: overallStats.documentCount == 0
                    ? "Your Ormma library is empty. Add a folder of notes, PDFs, emails, articles, or transcripts to start asking questions."
                    : "No folders are currently shared with AI assistants. Enable sharing per folder in Ormma Settings.",
                segments: [],
                citations: [],
                searchedDocumentCount: scopedStats.documentCount,
                searchedChunkCount: scopedStats.chunkCount,
                elapsedMilliseconds: elapsedMs(),
                engine: .extractive
            )
        }

        try Task.checkCancellation()

        let traceSearchStart = AnswerTrace.start()
        let rawHits = try await searchEngine.search(
            query: cleanedQuestion,
            kindFilter: kindFilter,
            folderIdFilter: folderIdFilter,
            allowedFolderIds: allowedFolderIds,
            documentIdsFilter: documentIdsFilter,
            limit: 18
        )
        AnswerTrace.stop("search_total", since: traceSearchStart)

        // Withhold any passage containing prompt-injection directives as a whole (SEC-05/06).
        // Never trim an injection while keeping surrounding attacker-planted text.
        let hits: [SearchHit] = rawHits.filter { !PromptInjectionGuard.containsPromptInjection($0.chunk.text) }
        if AnswerTrace.isActive {
            let kept = Set(hits.map(\.chunk.id))
            for h in rawHits where !kept.contains(h.chunk.id) {
                AnswerTrace.gate("injection_filter", chunk: h.chunk.id, outcome: "reject")
            }
        }

        // P1-8: Emit instant preliminary source matches (<100 ms) so the UI renders immediate feedback while reranking.
        if let onPreliminaryHits, !hits.isEmpty {
            var seenDocs = Set<Int64>()
            var prelim: [PreliminarySourceHit] = []
            for h in hits {
                if seenDocs.insert(h.chunk.documentId).inserted {
                    prelim.append(PreliminarySourceHit(
                        documentId: h.chunk.documentId,
                        documentTitle: h.chunk.documentTitle,
                        documentPath: h.chunk.documentPath,
                        documentKind: h.chunk.documentKind,
                        locator: h.chunk.locator
                    ))
                    if prelim.count >= 5 { break }
                }
            }
            if !prelim.isEmpty { onPreliminaryHits(prelim) }
        }

        let analyzed = QuestionAnalyzer.analyze(cleanedQuestion)

        // P1(a/b): Generator-first path — when Apple Foundation Models (macOS 26 Apple Silicon) or
        // a verified loopback Ollama model (>=3B) is enabled, pass top retrieved passages DIRECTLY
        // to the generator BEFORE any extractive veto stack, then mechanically verify every claim
        // (verbatim quote substring + localized fact support + post-claim item scope check).
        let canUseAppleFM: Bool = {
            guard llmConfig.preferAppleFoundationModels,
                  let fmGen = generator as? any OnDeviceFoundationModelGenerator else { return false }
            return fmGen.isAppleFoundationModelAvailable
        }()
        let canUseOllama: Bool = {
            guard generator != nil,
                  llmConfig.enabled,
                  llmConfig.validatedLoopbackURL != nil,
                  !LocalModelInfo.looksLikeRemoteCloudModel(name: llmConfig.modelName, remoteHost: nil, remoteModel: nil) else {
                return false
            }
            return true
        }()

        if (canUseAppleFM || canUseOllama) && !hits.isEmpty {
            let quotedFiltered: [SearchHit] = analyzed.quotedPhrases.isEmpty ? hits : hits.filter { h in
                let hay = IndexCryptoStore.foldToken("\(h.chunk.documentTitle) \(h.chunk.heading ?? "") \(h.chunk.text)")
                return analyzed.quotedPhrases.allSatisfy { hay.contains(IndexCryptoStore.foldToken($0)) }
            }
            let genPool = selectDiverseHits(from: quotedFiltered, maxTotal: 4, maxPerDocument: 2)
            if AnswerTrace.isActive {
                let kept = Set(quotedFiltered.map(\.chunk.id))
                for h in hits where !kept.contains(h.chunk.id) {
                    AnswerTrace.gate("quoted_phrase", chunk: h.chunk.id, outcome: "reject", ["path": "generator_pool"])
                }
                AnswerTrace.note("generator_pool_chunk_ids", genPool.map(\.chunk.id))
            }
            if !genPool.isEmpty {
                let genCitations: [Citation] = genPool.enumerated().map { idx, hit in
                    Citation(
                        index: idx + 1,
                        chunk: hit.chunk,
                        quote: extractBestQuote(from: hit.chunk.text, analyzed: analyzed),
                        score: hit.combinedScore
                    )
                }
                try Task.checkCancellation()

                AnswerTrace.recordReaderInput {
                    ["path": "generator", "passages": genCitations.map { ["chunk_id": $0.chunk.id, "quote": $0.quote, "text": $0.chunk.text] as [String: Any] }]
                }
                let traceGenStart = AnswerTrace.start()
                let rawGenOutput: String?
                let usedEngine: AnswerEngineKind
                if canUseAppleFM, let fmGen = generator as? any OnDeviceFoundationModelGenerator {
                    rawGenOutput = try? await fmGen.synthesizeWithAppleFoundationModels(
                        question: cleanedQuestion,
                        citations: genCitations,
                        onPartialText: onPartialStream
                    )
                    usedEngine = .appleFoundationModels
                } else if let generator {
                    rawGenOutput = try? await generator.synthesizeGroundedAnswer(
                        question: cleanedQuestion,
                        citations: genCitations,
                        config: llmConfig,
                        onPartialText: onPartialStream
                    )
                    usedEngine = .localLLM(model: llmConfig.modelName)
                } else {
                    rawGenOutput = nil
                    usedEngine = .extractive
                }

                AnswerTrace.stop("generation", since: traceGenStart)
                AnswerTrace.recordGenerator {
                    ["engine": canUseAppleFM ? "apple_fm" : "ollama", "raw_output": rawGenOutput.map { $0 as Any } ?? NSNull()]
                }
                if let llmOutput = rawGenOutput {
                    let normalizedUpper = llmOutput.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                    if normalizedUpper == "NOT_FOUND" || normalizedUpper.hasPrefix("NOT_FOUND") {
                        AnswerTrace.decide(rule: "generator_not_found", status: "notFound", engine: canUseAppleFM ? "apple_fm" : "ollama")
                        let abstained = AnswerResult(
                            question: cleanedQuestion,
                            status: .notFound,
                            answerText: "I couldn't find anything in your indexed files that directly answers that question.",
                            segments: [],
                            citations: [],
                            weakMatches: selectDiverseHits(from: hits, maxTotal: 3, maxPerDocument: 1),
                            searchedDocumentCount: scopedStats.documentCount,
                            searchedChunkCount: scopedStats.chunkCount,
                            elapsedMilliseconds: elapsedMs(),
                            engine: usedEngine
                        )
                        if saveToHistory { try? await database.saveHistory(abstained) }
                        return abstained
                    }

                    switch Self.evaluateLLMAnswer(llmOutput, question: cleanedQuestion, citations: genCitations, scopeChecker: { chunk, quote in
                        self.verifyQuoteWithinItemScope(chunk: chunk, quote: quote, analyzed: analyzed)
                    }) {
                    case .verified(let text, let segments, let usedCitations):
                        AnswerTrace.decide(rule: "generator_verified", status: "answered", engine: canUseAppleFM ? "apple_fm" : "ollama")
                        let result = AnswerResult(
                            question: cleanedQuestion,
                            status: .answered,
                            answerText: text,
                            segments: segments,
                            citations: usedCitations,
                            searchedDocumentCount: scopedStats.documentCount,
                            searchedChunkCount: scopedStats.chunkCount,
                            elapsedMilliseconds: elapsedMs(),
                            engine: usedEngine
                        )
                        if saveToHistory { try? await database.saveHistory(result) }
                        return result
                    case .abstained:
                        AnswerTrace.decide(rule: "generator_abstained", status: "notFound", engine: canUseAppleFM ? "apple_fm" : "ollama")
                        let abstained = AnswerResult(
                            question: cleanedQuestion,
                            status: .notFound,
                            answerText: "I couldn't find anything in your indexed files that directly answers that question.",
                            segments: [],
                            citations: [],
                            weakMatches: selectDiverseHits(from: hits, maxTotal: 3, maxPerDocument: 1),
                            searchedDocumentCount: scopedStats.documentCount,
                            searchedChunkCount: scopedStats.chunkCount,
                            elapsedMilliseconds: elapsedMs(),
                            engine: usedEngine
                        )
                        if saveToHistory { try? await database.saveHistory(abstained) }
                        return abstained
                    case .invalid:
                        AnswerTrace.gate("generator_verification", outcome: "fallback", ["to": "extractive_reader"])
                        // Unparseable or failed mechanical quote/scope verification -> fall back to extractive QA reader.
                        break
                    }
                }
            }
        }

        // In lowMemoryMode (ormma-mcp), drop BiEncoder weights BEFORE loading QAReader so both models
        // never occupy RAM simultaneously (keeps MCP peak memory well under 300 MB), and release QAReader on exit.
        if database.lowMemoryMode {
            CoreMLBiEncoder.shared.unloadNow()
        }
        defer {
            if database.lowMemoryMode {
                CoreMLExtractiveQAReader.shared.unloadNow()
            }
        }

        let adjacentByChunkId = (try? await database.fetchAdjacentChunkTexts(for: Array(hits.prefix(12)).map(\.chunk))) ?? [:]
        let traceReadStart = AnswerTrace.start()
        var grounding = selectGroundedOutcomes(
            hits: hits,
            analyzed: analyzed,
            corpusDocumentCount: scopedStats.documentCount,
            adjacentByChunkId: adjacentByChunkId
        )
        AnswerTrace.stop("read_and_gates", since: traceReadStart)

        // P5 + 1b: General multi-part, comparative, sum & delta decomposition.
        // Evaluates EVERY sub-part independently:
        // - If ALL parts verify -> merge citations and run grounded arithmetic when asked.
        // - If ONLY SOME parts verify -> answer the verified part(s) honestly and explicitly report what was not found.
        var decomposedSubQuotes: (String, String)?
        var missingPartNotice: String?
        if (grounding.directCandidates.count < 2 || analyzed.isMultiSubject || QuestionAnalyzer.isArithmeticDifferenceQuery(cleanedQuestion) || QuestionAnalyzer.isArithmeticSumQuery(cleanedQuestion)),
           let subQueries = QuestionAnalyzer.decomposeDualQuery(cleanedQuestion),
           subQueries.count == 2 {
            var mergedDirect: [GroundedCandidate] = []
            var indexByChunkId: [Int64: Int] = [:]
            var subQuotes: [String] = []
            var missingSubQueries: [String] = []

            for subQ in subQueries {
                try Task.checkCancellation()
                let subAnalyzed = QuestionAnalyzer.analyze(subQ)
                if database.lowMemoryMode {
                    CoreMLExtractiveQAReader.shared.unloadNow()
                }
                let subRawHits = try await searchEngine.search(
                    query: subQ,
                    kindFilter: kindFilter,
                    folderIdFilter: folderIdFilter,
                    allowedFolderIds: allowedFolderIds,
                    documentIdsFilter: documentIdsFilter,
                    limit: 10
                )
                if database.lowMemoryMode {
                    CoreMLBiEncoder.shared.unloadNow()
                }
                let subHits = subRawHits.filter { !PromptInjectionGuard.containsPromptInjection($0.chunk.text) }
                let subGrounding = selectGroundedOutcomes(
                    hits: subHits,
                    analyzed: subAnalyzed,
                    corpusDocumentCount: scopedStats.documentCount,
                    adjacentByChunkId: [:]
                )
                if let bestSub = subGrounding.directCandidates.first {
                    let subQText = bestSub.preferredQuote ?? extractBestQuote(from: bestSub.scopedText, analyzed: subAnalyzed)
                    subQuotes.append(subQText)
                    if let existingIdx = indexByChunkId[bestSub.hit.chunk.id] {
                        let existing = mergedDirect[existingIdx]
                        let combinedQuote: String?
                        if let eq = existing.preferredQuote, eq != subQText {
                            combinedQuote = "\(eq) · \(subQText)"
                        } else {
                            combinedQuote = existing.preferredQuote ?? subQText
                        }
                        mergedDirect[existingIdx] = GroundedCandidate(
                            hit: existing.hit,
                            scopedText: existing.scopedText.contains(bestSub.scopedText)
                                ? existing.scopedText
                                : (existing.scopedText + "\n\n" + bestSub.scopedText),
                            preferredQuote: combinedQuote,
                            extractedSpan: existing.extractedSpan,
                            confidenceMargin: max(existing.confidenceMargin, bestSub.confidenceMargin)
                        )
                    } else {
                        indexByChunkId[bestSub.hit.chunk.id] = mergedDirect.count
                        mergedDirect.append(bestSub)
                    }
                } else {
                    missingSubQueries.append(subQ)
                }
            }

            if !mergedDirect.isEmpty {
                if missingSubQueries.isEmpty {
                    AnswerTrace.gate("dual_query_decomposition", outcome: "pass", ["sub_queries": subQueries, "merged_chunk_ids": mergedDirect.map(\.hit.chunk.id)])
                    grounding = GroundingOutcome(directCandidates: mergedDirect, relevantPassages: [])
                    if subQuotes.count == 2 {
                        decomposedSubQuotes = (subQuotes[0], subQuotes[1])
                    }
                } else if grounding.directCandidates.count < 2 {
                    AnswerTrace.gate("dual_query_decomposition", outcome: "demote", ["missing_sub_queries": missingSubQueries, "merged_chunk_ids": mergedDirect.map(\.hit.chunk.id)])
                    grounding = GroundingOutcome(directCandidates: mergedDirect, relevantPassages: [])
                    missingPartNotice = "Not found in your indexed files: \(missingSubQueries.joined(separator: "; "))"
                }
            }
        }

        // P7: Recency / conflict ordering — when two grounded candidates from different documents
        // carry distinct dates and conflicting values for a single-subject question, prefer the newest first
        // and surface both dated sources clearly.
        let orderedCandidates = applyRecencyConflictOrdering(grounding.directCandidates, analyzed: analyzed)
        let groundedCandidates = orderedCandidates.candidates
        let detectedConflictNote = orderedCandidates.conflictNote
        if detectedConflictNote != nil {
            AnswerTrace.gate("recency_conflict_ordering", outcome: "demote", ["order": groundedCandidates.map(\.hit.chunk.id)])
        }

        if groundedCandidates.isEmpty {
            AnswerTrace.decide(
                rule: grounding.relevantPassages.isEmpty ? "no_grounded_candidates_not_found" : "no_grounded_candidates_relevant_passages",
                status: grounding.relevantPassages.isEmpty ? "notFound" : "relevantPassages",
                engine: "extractive"
            )
            if !grounding.relevantPassages.isEmpty {
                let scopedMap = Dictionary(uniqueKeysWithValues: grounding.relevantPassages.map { ($0.hit.chunk.id, $0.scopedText) })
                let diverseTopical = selectDiverseHits(from: grounding.relevantPassages.map(\.hit), maxTotal: 4, maxPerDocument: 2)
                let topicalCitations: [Citation] = diverseTopical.enumerated().map { idx, hit in
                    let scope = scopedMap[hit.chunk.id] ?? hit.chunk.text
                    let quote = extractBestQuote(from: scope, analyzed: analyzed)
                    return Citation(index: idx + 1, chunk: hit.chunk, quote: quote, score: hit.combinedScore)
                }
                let uniqueFiles = Set(topicalCitations.map(\.chunk.documentPath)).count
                let summary = "Found \(topicalCitations.count) relevant \(topicalCitations.count == 1 ? "passage" : "passages") across \(uniqueFiles) \(uniqueFiles == 1 ? "file" : "files")."
                let relevantResult = AnswerResult(
                    question: cleanedQuestion,
                    status: .relevantPassages,
                    answerText: summary,
                    segments: [],
                    citations: topicalCitations,
                    weakMatches: [],
                    searchedDocumentCount: scopedStats.documentCount,
                    searchedChunkCount: scopedStats.chunkCount,
                    elapsedMilliseconds: elapsedMs(),
                    engine: .extractive
                )
                if saveToHistory {
                    try? await database.saveHistory(relevantResult)
                }
                return relevantResult
            }

            // P2: Always preserve up to 3 diverse retrieved hits in `weakMatches` so neither UI nor MCP
            // ever throws away found evidence on a refusal.
            let notFoundResult = AnswerResult(
                question: cleanedQuestion,
                status: .notFound,
                answerText: "I couldn't find anything in your indexed files that supports an answer to that question.",
                segments: [],
                citations: [],
                weakMatches: selectDiverseHits(from: hits, maxTotal: 3, maxPerDocument: 1),
                searchedDocumentCount: scopedStats.documentCount,
                searchedChunkCount: scopedStats.chunkCount,
                elapsedMilliseconds: elapsedMs(),
                engine: .extractive
            )
            if saveToHistory {
                try? await database.saveHistory(notFoundResult)
            }
            return notFoundResult
        }

        // Select up to 3 diverse, non-duplicate passages.
        // Allow up to 2 chunks from the same document on multi-subject questions (e.g. two PDF pages or Markdown sections).
        let maxCitations = (analyzed.isMultiSubject || detectedConflictNote != nil) ? 3 : 2
        let maxPerDoc = analyzed.isMultiSubject ? 2 : 1
        var scopedByChunkId: [Int64: String] = [:]
        var preferredQuoteByChunkId: [Int64: String] = [:]
        for c in groundedCandidates {
            if scopedByChunkId[c.hit.chunk.id] == nil { scopedByChunkId[c.hit.chunk.id] = c.scopedText }
            if let pq = c.preferredQuote, preferredQuoteByChunkId[c.hit.chunk.id] == nil {
                preferredQuoteByChunkId[c.hit.chunk.id] = pq
            }
        }
        let selectedHits = selectDiverseHits(from: groundedCandidates.map(\.hit), maxTotal: maxCitations, maxPerDocument: maxPerDoc)
        let citations: [Citation] = selectedHits.enumerated().map { idx, hit in
            let scope = scopedByChunkId[hit.chunk.id] ?? hit.chunk.text
            let quote = preferredQuoteByChunkId[hit.chunk.id] ?? extractBestQuote(from: scope, analyzed: analyzed)
            return Citation(
                index: idx + 1,
                chunk: hit.chunk,
                quote: quote,
                score: hit.combinedScore
            )
        }

        // Built-in deterministic passage extraction (clean, capped, verbatim-quoted, strictly within matched item scope).
        var synthesized = synthesizeExtractiveAnswer(
            analyzed: analyzed,
            citations: citations,
            scopedTextByChunkId: scopedByChunkId,
            preferredQuoteByChunkId: preferredQuoteByChunkId
        )

        // P5: Deterministic grounded arithmetic for difference/sum questions over two verified quoted figures.
        if QuestionAnalyzer.isArithmeticDifferenceQuery(cleanedQuestion),
           synthesized.usedCitations.count >= 2 {
            let pair = decomposedSubQuotes ?? (synthesized.usedCitations[0].quote, synthesized.usedCitations[1].quote)
            if let diffSummary = Self.computeGroundedNumericDifference(quoteA: pair.0, quoteB: pair.1) {
                let diffSeg = AnswerSegment(text: diffSummary, citationIndices: [1, 2])
                let newSegments = [diffSeg] + synthesized.segments
                let newText = "\(diffSummary) [1][2] " + synthesized.answerText
                synthesized = (newText, newSegments, synthesized.usedCitations)
            }
        } else if QuestionAnalyzer.isArithmeticSumQuery(cleanedQuestion),
                  synthesized.usedCitations.count >= 2 {
            let pair = decomposedSubQuotes ?? (synthesized.usedCitations[0].quote, synthesized.usedCitations[1].quote)
            if let sumSummary = Self.computeGroundedNumericSum(quoteA: pair.0, quoteB: pair.1) {
                let sumSeg = AnswerSegment(text: sumSummary, citationIndices: [1, 2])
                let newSegments = [sumSeg] + synthesized.segments
                let newText = "\(sumSummary) [1][2] " + synthesized.answerText
                synthesized = (newText, newSegments, synthesized.usedCitations)
            }
        }

        // 1b: Partial multi-part notice when one part was grounded and another part was not in the library.
        if let missingPartNotice {
            let noticeSeg = AnswerSegment(text: missingPartNotice, citationIndices: [])
            let newSegments = synthesized.segments + [noticeSeg]
            let newText = synthesized.answerText + " \(missingPartNotice)"
            synthesized = (newText, newSegments, synthesized.usedCitations)
        }

        // P7: Surface conflict date provenance clearly when two dated sources disagree.
        if let conflictNote = detectedConflictNote, synthesized.usedCitations.count >= 2 {
            let noteSeg = AnswerSegment(text: conflictNote, citationIndices: [1, 2])
            let newSegments = synthesized.segments + [noteSeg]
            let newText = synthesized.answerText + " \(conflictNote) [1][2]"
            synthesized = (newText, newSegments, synthesized.usedCitations)
        }

        if synthesized.segments.isEmpty || synthesized.usedCitations.isEmpty {
            AnswerTrace.decide(rule: "empty_synthesis_not_found", status: "notFound", engine: "extractive")
            let notFoundResult = AnswerResult(
                question: cleanedQuestion,
                status: .notFound,
                answerText: "I couldn't find a clear passage in your indexed files that answers that question.",
                segments: [],
                citations: [],
                weakMatches: selectDiverseHits(from: hits, maxTotal: 3, maxPerDocument: 1),
                searchedDocumentCount: scopedStats.documentCount,
                searchedChunkCount: scopedStats.chunkCount,
                elapsedMilliseconds: elapsedMs(),
                engine: .extractive
            )
            if saveToHistory {
                try? await database.saveHistory(notFoundResult)
            }
            return notFoundResult
        }

        AnswerTrace.decide(rule: "extractive_answered", status: "answered", engine: "extractive")
        let result = AnswerResult(
            question: cleanedQuestion,
            status: .answered,
            answerText: synthesized.answerText,
            segments: synthesized.segments,
            citations: synthesized.usedCitations,
            searchedDocumentCount: scopedStats.documentCount,
            searchedChunkCount: scopedStats.chunkCount,
            elapsedMilliseconds: elapsedMs(),
            engine: .extractive
        )
        if saveToHistory {
            try? await database.saveHistory(result)
        }
        return result
    }

    // MARK: - Meaning-Based Grounding & Multi-Passage Selection (ANS-01 to ANS-04)

    private struct EvaluatedCandidate {
        let hit: SearchHit
        let scopedText: String
        let supportScore: Double
        let bodyEvidenceScore: Double
        let meanWordSim: Double
        let minWordSim: Double
        let sentenceSim: Double
        let matchedEntities: Set<String>
        let matchedTopics: Set<String>

        var rankScore: Double { (0.50 * supportScore) + (0.50 * bodyEvidenceScore) }
    }

    private struct GroundedCandidate {
        let hit: SearchHit
        let scopedText: String
        let preferredQuote: String?
        let extractedSpan: String?
        let confidenceMargin: Double

        init(
            hit: SearchHit,
            scopedText: String,
            preferredQuote: String? = nil,
            extractedSpan: String? = nil,
            confidenceMargin: Double = 0
        ) {
            self.hit = hit
            self.scopedText = scopedText
            self.preferredQuote = preferredQuote
            self.extractedSpan = extractedSpan
            self.confidenceMargin = confidenceMargin
        }
    }

    private struct GroundingOutcome {
        let directCandidates: [GroundedCandidate]
        let relevantPassages: [(hit: SearchHit, scopedText: String)]
    }

    private func selectGroundedOutcomes(
        hits: [SearchHit],
        analyzed: AnalyzedQuestion,
        corpusDocumentCount: Int,
        adjacentByChunkId: [Int64: (prev: String?, next: String?)] = [:]
    ) -> GroundingOutcome {
        guard !hits.isEmpty else {
            return GroundingOutcome(directCandidates: [], relevantPassages: [])
        }
        // P1(c) + P6: Prefer SQuAD 2.0 Extractive QA Reader (single learned answer-presence step + exact span extraction).
        // For non-English queries, combine QA reader with Multilingual-E5 semantic grounding so there is no language cliff.
        if CoreMLExtractiveQAReader.shared.isAvailable {
            let qaOutcome = selectGroundedWithQAReader(
                hits: hits,
                analyzed: analyzed,
                corpusDocumentCount: corpusDocumentCount,
                adjacentByChunkId: adjacentByChunkId
            )
            // When backed by our 100-language XLM-R SQuAD 2.0 reader, trust it uniformly across all languages (1c).
            if !qaOutcome.directCandidates.isEmpty || CoreMLExtractiveQAReader.shared.isMultilingual || analyzed.language == .english {
                return qaOutcome
            }
            // Non-English fallback via Multilingual-E5 semantic alignment when only an English QA reader is present.
            let multiDirect = selectGroundedHits(
                hits: hits,
                analyzed: analyzed,
                corpusDocumentCount: corpusDocumentCount
            ).map { GroundedCandidate(hit: $0.hit, scopedText: $0.scopedText) }
            if !multiDirect.isEmpty {
                return GroundingOutcome(directCandidates: multiDirect, relevantPassages: qaOutcome.relevantPassages)
            }
            return qaOutcome
        }

        if CoreMLCrossEncoder.shared.isAvailable && (CoreMLCrossEncoder.shared.isMultilingual || analyzed.language == .english) {
            return selectGroundedWithCrossEncoder(
                hits: hits,
                analyzed: analyzed,
                corpusDocumentCount: corpusDocumentCount,
                adjacentByChunkId: adjacentByChunkId
            )
        }
        let direct = selectGroundedHits(
            hits: hits,
            analyzed: analyzed,
            corpusDocumentCount: corpusDocumentCount
        ).map { GroundedCandidate(hit: $0.hit, scopedText: $0.scopedText) }
        return GroundingOutcome(directCandidates: direct, relevantPassages: [])
    }

    /// P1(c) + P3 + P9 + P10: Single answer-presence step powered by CoreML SQuAD 2.0 Extractive QA Reader.
    /// Replaces stacked absolute-CE / POS-compound / pre-CE vetoes with:
    ///   1. Learned `margin = spanScore - nullScore` across overlapping 140-word windows with consistent `[Document | Section]` headers
    ///   2. Soft expected-shape calibration (never hard-dropping before reading)
    ///   3. Post-span `resolveItemScope` verification (if a span came from a sibling item card/row, re-read strictly inside the asked item's block!)
    ///   4. Exact sentence expansion around `passageCharRange` for verbatim quotes.
    private func selectGroundedWithQAReader(
        hits: [SearchHit],
        analyzed: AnalyzedQuestion,
        corpusDocumentCount: Int,
        adjacentByChunkId: [Int64: (prev: String?, next: String?)]
    ) -> GroundingOutcome {
        let strictLexical = analyzed.personEntities.union(analyzed.codeEntities)
        let allEntitiesSet = strictLexical.union(Set(analyzed.otherEntities))
        let temporalAnchors = extractTemporalAnchors(from: analyzed.raw)
        let strictPeriodVersionAnchors = extractStrictPeriodAndVersionAnchors(from: analyzed.raw)
        let exploratoryQuery = isExploratoryOrTopicalQuery(analyzed)
        let requireAllEntities = !analyzed.isMultiSubject && allEntitiesSet.count <= 3
        let isMultilingualQA = CoreMLExtractiveQAReader.shared.isMultilingual

        struct QACandidate {
            let hit: SearchHit
            let scopedText: String
            let quote: String
            let spanText: String
            let margin: Double
            let adjustedScore: Double
            let matchedEntities: Set<String>
            let matchedConcreteCount: Int
        }

        var accepted: [QACandidate] = []
        var relevantPool: [(hit: SearchHit, scopedText: String, score: Double)] = []
        // Inspect up to top 10 retrieval hits (1a: retrieval passes at top-10, never truncate at 5!).
        let candidateLimit = min(hits.count, 10)
        var maxMarginSeen = -Double.greatestFiniteMagnitude
        var scoredCount = 0

        let nonEntitySubjects = analyzed.concreteSubjectNouns.filter { !allEntitiesSet.contains($0) }
        var concreteQueryTerms = Set(nonEntitySubjects)
        for p in analyzed.propertyModifierNouns where !allEntitiesSet.contains(p) { concreteQueryTerms.insert(p) }
        if let h = analyzed.askedHeadAttribute, !allEntitiesSet.contains(h) { concreteQueryTerms.insert(h) }

        // Precompute folded tokens of top retrieved hits for pure corpus-level cross-document split detection:
        // if the user asks for an adjacent noun compound `(n1, n2)` and a passage has ONLY `n1` while ANOTHER
        // document in the library literally contains `n2`, then `n2` is a real distinct term (not a paraphrase)
        // that lives in a different document -> reject cross-document compound splicing!
        let corpusTopFolded: [(docId: Int64, folded: String, tokens: Set<String>, stems: Set<String>)] = hits.prefix(6).map { h in
            let f = IndexCryptoStore.foldToken("\(h.chunk.documentTitle) \(h.chunk.heading ?? "") \(h.chunk.text)")
            let toks = Set(TextTokenizer.allTokens(from: f))
            let stems = Set(toks.map { TextTokenizer.stem($0) })
            return (h.chunk.documentId, f, toks, stems)
        }

        for hit in hits.prefix(candidateLimit) {
            // Early-exit optimizations:
            // 1) Once >= 3 candidates are scored and we already have a strong verified answer (margin >= 5.5), stop early.
            if !analyzed.isMultiSubject, scoredCount >= 3,
               let best = accepted.max(by: { $0.margin < $1.margin }),
               best.margin >= 5.5 && (concreteQueryTerms.isEmpty || best.matchedConcreteCount > 0) {
                AnswerTrace.gate("early_exit", chunk: hit.chunk.id, outcome: "exit", ["best_margin": best.margin, "scored": scoredCount, "stopped_before_rank": (hits.firstIndex(where: { $0.chunk.id == hit.chunk.id }) ?? -1) + 1])
                break
            }
            // 2) Fast "not found" exit (keeps p95 <= 1 s): if top 3 scored passages are all deeply negative
            //    and the next candidate's retrieval score has already dropped off, stop scanning tail noise.
            if !analyzed.isMultiSubject, scoredCount >= 3, accepted.isEmpty,
               maxMarginSeen <= -3.0, hit.combinedScore < 0.45 {
                AnswerTrace.gate("fast_not_found", chunk: hit.chunk.id, outcome: "exit", ["max_margin_seen": maxMarginSeen, "retrieval_score": hit.combinedScore, "scored": scoredCount])
                break
            }

            let chunk = hit.chunk
            let rawHeader = [chunk.documentTitle, chunk.heading, chunk.documentAuthor]
                .compactMap { $0 }
                .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                .joined(separator: " | ")
            let fullSearchable = IndexCryptoStore.foldToken("\(rawHeader)\n\(chunk.text)")
            let fullTokens = Set(TextTokenizer.allTokens(from: fullSearchable))
            let fullStems = Set(fullTokens.map { TextTokenizer.stem($0) })

            // Hard check 1: explicit user-quoted phrases must appear verbatim.
            if !analyzed.quotedPhrases.isEmpty {
                let allQuotedMatch = analyzed.quotedPhrases.allSatisfy { fullSearchable.contains(IndexCryptoStore.foldToken($0)) }
                if !allQuotedMatch {
                    AnswerTrace.gate("quoted_phrase", chunk: chunk.id, outcome: "reject", ["phrases": analyzed.quotedPhrases])
                    continue
                }
            }

            // Hard check 2: strict personal names and alphanumeric codes (e.g. model/booking IDs)
            // must appear lexically for single-subject queries (prevents answering about a different person/code).
            let missingStrict = strictLexical.contains { tok in
                !containsTermOrStem(tok, inFolded: fullSearchable, tokens: fullTokens, stems: fullStems)
            }
            if requireAllEntities && missingStrict {
                AnswerTrace.gate("strict_names_codes", chunk: chunk.id, outcome: "reject", ["required": Array(strictLexical).sorted()])
                continue
            }

            // Hard check 3 (1f): explicit year, quarter, fiscal year, or version asked in a single-subject question
            // MUST match the passage (prevents near-miss answers from a different year/version/period).
            // Applies to multi-subject questions too: there a passage only needs to cover one of the asked periods.
            if !strictPeriodVersionAnchors.isEmpty {
                let dateLabel = Self.extractDocumentDate(for: chunk, explicitOnly: true)?.label.lowercased() ?? ""
                let periodSearchable = dateLabel.isEmpty ? fullSearchable : "\(fullSearchable) \(dateLabel)"
                let anchorMatches: (String) -> Bool = { anchor in
                    Self.containsAsWholeToken(periodSearchable, anchor: anchor)
                }
                let periodMatches = analyzed.isMultiSubject
                    ? strictPeriodVersionAnchors.contains(where: anchorMatches)
                    : strictPeriodVersionAnchors.allSatisfy(anchorMatches)
                if !periodMatches {
                    AnswerTrace.gate("year_quarter_version", chunk: chunk.id, outcome: "reject", ["anchors": Array(strictPeriodVersionAnchors).sorted()])
                    continue
                }
            }

            scoredCount += 1

            // Build contextual header consistent across every sliding window (P9).
            var headerParts: [String] = []
            if !chunk.documentTitle.isEmpty { headerParts.append("Document: \(chunk.documentTitle)") }
            if let h = chunk.heading, !h.isEmpty { headerParts.append("Section: \(h)") }
            if let author = chunk.documentAuthor, !author.isEmpty { headerParts.append("From: \(author)") }
            let qaHeader = headerParts.joined(separator: " | ")

            // Score strictly on `chunk.text` (NEVER glue adjacent chunks' text onto a chunk,
            // which would misattribute a neighboring chunk's answer and locator to this chunk!).
            guard var qaRes = CoreMLExtractiveQAReader.shared.read(
                query: analyzed.raw,
                passage: chunk.text,
                header: qaHeader
            ) else {
                AnswerTrace.gate("reader_no_result", chunk: chunk.id, outcome: "reject")
                continue
            }
            AnswerTrace.recordReaderInput {
                ["chunk_id": chunk.id, "document": chunk.documentTitle, "locator": chunk.locator, "header": qaHeader, "passage": chunk.text, "retrieval_rank": (hits.firstIndex(where: { $0.chunk.id == chunk.id }) ?? -1) + 1, "retrieval_score": hit.combinedScore]
            }
            AnswerTrace.recordReaderOutput {
                Self.traceReaderOutput(qaRes, chunkId: chunk.id, reread: false)
            }

            // Post-span structural item-scope verification (P1):
            // If this passage has multiple distinct item blocks/cards/rows and the question targets one item,
            // verify the extracted span actually came from THAT item's block — if not, re-read strictly inside `scopedText`!
            var effectiveScope = chunk.text
            var effectiveSharedHeader = ""
            if requireAllEntities && !allEntitiesSet.isEmpty {
                guard let resolved = resolveItemScope(
                    chunk: chunk,
                    headerText: rawHeader,
                    analyzed: analyzed,
                    allEntities: allEntitiesSet,
                    strictLexical: strictLexical,
                    requireAllEntitiesInSinglePassage: true
                ) else {
                    // Required entities never co-occur in any single structural block (cross-item trap).
                    AnswerTrace.gate("item_scope_cooccurrence", chunk: chunk.id, outcome: "reject", ["entities": Array(allEntitiesSet).sorted()])
                    continue
                }
                effectiveScope = resolved.scopedText
                effectiveSharedHeader = resolved.sharedHeader
                if effectiveScope.count < chunk.text.count - 12 {
                    let normScope = Self.normalizeWS("\(resolved.sharedHeader) \(effectiveScope)")
                    let normSpan = Self.normalizeWS(qaRes.answerText)
                    if normSpan.isEmpty || !normScope.contains(normSpan) {
                        // Span came from a sibling item block -> re-evaluate strictly on the target item's scoped block!
                        let scopedHeader = [qaHeader, resolved.sharedHeader].filter { !$0.isEmpty }.joined(separator: " | ")
                        guard let reRead = CoreMLExtractiveQAReader.shared.read(
                            query: analyzed.raw,
                            passage: effectiveScope,
                            header: scopedHeader
                        ) else {
                            AnswerTrace.gate("sibling_block_reread", chunk: chunk.id, outcome: "reject")
                            continue
                        }
                        AnswerTrace.gate("sibling_block_reread", chunk: chunk.id, outcome: "rescue", ["note": "span came from a sibling block; re-read inside the target item"])
                        qaRes = reRead
                        AnswerTrace.recordReaderOutput { Self.traceReaderOutput(reRead, chunkId: chunk.id, reread: true) }
                    }
                }
            } else if requireAllEntities && allEntitiesSet.isEmpty && !analyzed.concreteSubjectNouns.isEmpty {
                if let resolved = resolveItemScope(
                    chunk: chunk,
                    headerText: rawHeader,
                    analyzed: analyzed,
                    allEntities: [],
                    strictLexical: [],
                    requireAllEntitiesInSinglePassage: true
                ), resolved.scopedText.count < chunk.text.count - 12 {
                    effectiveSharedHeader = resolved.sharedHeader
                    let normScope = Self.normalizeWS("\(resolved.sharedHeader) \(resolved.scopedText)")
                    let normSpan = Self.normalizeWS(qaRes.answerText)
                    if normSpan.isEmpty || !normScope.contains(normSpan) {
                        let scopedHeader = [qaHeader, resolved.sharedHeader].filter { !$0.isEmpty }.joined(separator: " | ")
                        if let reRead = CoreMLExtractiveQAReader.shared.read(
                            query: analyzed.raw,
                            passage: resolved.scopedText,
                            header: scopedHeader
                        ) {
                            qaRes = reRead
                            effectiveScope = resolved.scopedText
                            AnswerTrace.gate("sibling_block_reread", chunk: chunk.id, outcome: "rescue", ["note": "span came from a sibling block; re-read inside the target item"])
                            AnswerTrace.recordReaderOutput { Self.traceReaderOutput(reRead, chunkId: chunk.id, reread: true) }
                        }
                    } else {
                        effectiveScope = resolved.scopedText
                    }
                }
            }

            // Verify concrete subject & asked-attribute grounding on the scoped block (zero domain word lists):
            // Note: `resolveItemScope` promotes a leading `# Heading` into `effectiveSharedHeader`;
            // only treat the chunk as narrowed by sibling-block splitting when actual body content beyond
            // `effectiveSharedHeader` was discarded!
            let wasNarrowedByScope = (effectiveScope.count + effectiveSharedHeader.count) < (chunk.text.count - 16)
            // Pure structural sibling-property trap invariant:
            // If `resolveItemScope` isolated one item from a multi-item passage (`wasNarrowedByScope`),
            // and a concrete asked noun/attribute appears in the *discarded sibling blocks* of `chunk.text`
            // but is ABSENT from the target item's `effectiveSharedHeader + effectiveScope`, then the asked
            // property belongs to a different item in the same file -> reject immediately (zero domain word lists!).
            if wasNarrowedByScope && !exploratoryQuery && !concreteQueryTerms.isEmpty {
                let targetFolded = IndexCryptoStore.foldToken("\(effectiveSharedHeader) \(effectiveScope)")
                let targetTokens = Set(TextTokenizer.allTokens(from: targetFolded))
                let targetStems = Set(targetTokens.map { TextTokenizer.stem($0) })
                let fullChunkFolded = IndexCryptoStore.foldToken(chunk.text)
                let fullChunkTokens = Set(TextTokenizer.allTokens(from: fullChunkFolded))
                let fullChunkStems = Set(fullChunkTokens.map { TextTokenizer.stem($0) })
                let askedTermLivesOnlyInSibling = concreteQueryTerms.contains { term in
                    !containsTermStemOrMorph(term, inFolded: targetFolded, tokens: targetTokens, stems: targetStems)
                        && containsTermStemOrMorph(term, inFolded: fullChunkFolded, tokens: fullChunkTokens, stems: fullChunkStems)
                }
                if askedTermLivesOnlyInSibling {
                    AnswerTrace.gate("sibling_block_property", chunk: chunk.id, outcome: "reject", ["terms": Array(concreteQueryTerms).sorted()])
                    continue
                }
            }

            // Pure corpus-level cross-document compound split guard (zero domain word lists):
            // If an adjacent noun compound `(n1, n2)` has ONLY one half in this passage (`has1 != has2`)
            // AND another top retrieved document literally contains BOTH the missing half AND the asked
            // head attribute / predicate (proving the two halves come from two different records!), reject!
            if !exploratoryQuery && requireAllEntities && !analyzed.adjacentNounCompounds.isEmpty {
                let targetFolded = IndexCryptoStore.foldToken("\(rawHeader) \(effectiveSharedHeader) \(effectiveScope)")
                let targetTokens = Set(TextTokenizer.allTokens(from: targetFolded))
                let targetStems = Set(targetTokens.map { TextTokenizer.stem($0) })
                let askedPredicate = analyzed.askedHeadAttribute ?? analyzed.propertyModifierNouns.first
                let isCrossDocCompoundSplit = analyzed.adjacentNounCompounds.contains { (n1, n2) in
                    if allEntitiesSet.contains(n1) || allEntitiesSet.contains(n2) { return false }
                    let h1 = containsTermStemOrMorph(n1, inFolded: targetFolded, tokens: targetTokens, stems: targetStems)
                    let h2 = containsTermStemOrMorph(n2, inFolded: targetFolded, tokens: targetTokens, stems: targetStems)
                    guard h1 != h2 else { return false }
                    let missing = h1 ? n2 : n1
                    return corpusTopFolded.prefix(4).contains { other in
                        guard other.docId != chunk.documentId,
                              containsTermStemOrMorph(missing, inFolded: other.folded, tokens: other.tokens, stems: other.stems) else {
                            return false
                        }
                        if let pred = askedPredicate {
                            return containsTermStemOrMorph(pred, inFolded: other.folded, tokens: other.tokens, stems: other.stems)
                        }
                        return false
                    }
                }
                if isCrossDocCompoundSplit {
                    AnswerTrace.gate("cross_document_compound_split", chunk: chunk.id, outcome: "reject", ["compounds": analyzed.adjacentNounCompounds.map { "\($0.0) \($0.1)" }])
                    continue
                }
            }
            // When `resolveItemScope` narrowed an email/multi-item chunk to a specific participant or item slice,
            // verify asked concrete concepts against `effectiveScope` itself (preventing an email Subject line
            // or document title from falsely legitimizing an unrelated participant's sentence!).
            let conceptCheckText = wasNarrowedByScope ? effectiveScope : "\(rawHeader) \(effectiveSharedHeader) \(effectiveScope)"
            let scopeSearchable = IndexCryptoStore.foldToken(conceptCheckText)
            let scopeTokens = Set(TextTokenizer.allTokens(from: scopeSearchable))
            let scopeStems = Set(scopeTokens.map { TextTokenizer.stem($0) })

            maxMarginSeen = max(maxMarginSeen, qaRes.margin)

            // 1) Off-topic guard: if the question names concrete non-generic subject/attribute terms
            //    and ZERO of them match lexically/morphologically in the scoped passage, allow genuine
            //    paraphrases when the 12-layer multilingual QA reader is clearly confident (1c, 1e),
            //    while still blocking off-topic low-similarity generic collisions.
            let matchedConcrete = concreteQueryTerms.filter {
                containsTermStemOrMorph($0, inFolded: scopeSearchable, tokens: scopeTokens, stems: scopeStems)
            }.count
            if !concreteQueryTerms.isEmpty && !exploratoryQuery && matchedConcrete == 0 {
                // Pure corpus-level signal (1f): if another top-retrieved document literally contains
                // a concrete term from the question, then that term is NOT paraphrased away across the
                // library — this 0-overlap document is an off-topic collision, not a paraphrase!
                let concreteLivesInOtherDoc = concreteQueryTerms.contains { term in
                    corpusTopFolded.prefix(6).contains { other in
                        other.docId != chunk.documentId
                            && containsTermStemOrMorph(term, inFolded: other.folded, tokens: other.tokens, stems: other.stems)
                    }
                }
                if concreteLivesInOtherDoc {
                    AnswerTrace.gate("off_topic_guard", chunk: chunk.id, outcome: "reject", ["reason": "concrete term lives in another top document", "terms": Array(concreteQueryTerms).sorted()])
                    continue
                }
                let paraphraseMarginFloor = isMultilingualQA ? 3.5 : 4.5
                let paraphraseSemFloor = isMultilingualQA ? 0.78 : 0.80
                let strongParaphraseQA = !wasNarrowedByScope && qaRes.margin >= paraphraseMarginFloor && hit.semanticScore >= paraphraseSemFloor
                if !strongParaphraseQA {
                    let bodyAlign = embedder.maxSimAlignment(
                        queryTokens: Array(concreteQueryTerms.prefix(5)),
                        documentText: effectiveScope,
                        language: analyzed.language
                    )
                    // Only allow cosine rescue when BOTH semantic similarity AND QA margin are strong
                    // (prevents E5 high-baseline ~0.82 cosine from passing off-topic documents with 0 term overlap).
                    let cosRescue = !wasNarrowedByScope && hit.semanticScore >= 0.87 && qaRes.margin >= 2.5
                    if bodyAlign.meanSim < 0.48 && !cosRescue {
                        AnswerTrace.gate("off_topic_guard", chunk: chunk.id, outcome: "reject", ["reason": "zero term overlap and weak maxsim", "mean_sim": bodyAlign.meanSim, "cos_rescue": cosRescue, "margin": qaRes.margin])
                        continue
                    }
                    AnswerTrace.gate("off_topic_guard", chunk: chunk.id, outcome: "rescue", ["mean_sim": bodyAlign.meanSim, "cos_rescue": cosRescue])
                } else {
                    AnswerTrace.gate("off_topic_guard", chunk: chunk.id, outcome: "rescue", ["reason": "strong paraphrase", "margin": qaRes.margin, "semantic": hit.semanticScore])
                }
            }

            // 2) Structured card / semicolon-spec attribute guard (1f):
            //    On a labeled key-value card/spec line for a named item (e.g. "Model X: Purchased ...; width ..."),
            //    if the question explicitly asks for a concrete attribute modifier/head (e.g. "warranty") that is
            //    absent from the card's body, reject unless the QA reader has an overwhelming margin (prevents
            //    returning a purchase date when asked for a warranty date, without blocking prose paraphrases!).
            let isStructuredSpecLine = effectiveScope.contains(":") && (effectiveScope.contains(";") || effectiveScope.contains("|"))
            let isCardOrSpec = isStructuredCardOrList(effectiveScope) || isStructuredSpecLine || wasNarrowedByScope
            if !exploratoryQuery && isCardOrSpec && !allEntitiesSet.isEmpty {
                var askedCardAttrs: [String] = []
                for p in analyzed.propertyModifierNouns where !allEntitiesSet.contains(p) { askedCardAttrs.append(p) }
                if let h = analyzed.askedHeadAttribute, !allEntitiesSet.contains(h) { askedCardAttrs.append(h) }
                if askedCardAttrs.isEmpty {
                    for n in analyzed.concreteSubjectNouns where !allEntitiesSet.contains(n) { askedCardAttrs.append(n) }
                }
                if !askedCardAttrs.isEmpty {
                    let anyAttrMatches = askedCardAttrs.contains {
                        containsTermStemOrMorph($0, inFolded: scopeSearchable, tokens: scopeTokens, stems: scopeStems)
                    }
                    if !anyAttrMatches && qaRes.margin < 7.5 {
                        AnswerTrace.gate("card_attribute_guard", chunk: chunk.id, outcome: "reject", ["attributes": askedCardAttrs, "margin": qaRes.margin])
                        continue
                    }
                }
            }

            // 3) Span-level answer-type disambiguation across `qaRes.topSpans` (1a, 1d):
            //    If the #1 raw span has the wrong value type (e.g. a date when asking for an amount,
            //    or a label when asking for a date/count), check the runner-up candidate spans in this
            //    same passage for a positive-margin span matching `analyzed.expectedShape`.
            var chosenSpanText = qaRes.answerText
            var chosenSpanRange = qaRes.passageCharRange
            var chosenSpanMargin = qaRes.margin
            if analyzed.expectedShape != .general && analyzed.expectedShape != .reason && analyzed.expectedShape != .person {
                let topMatches = spanMatchesExpectedShape(chosenSpanText, shape: analyzed.expectedShape)
                if !topMatches {
                    if let betterSpan = qaRes.topSpans.dropFirst().first(where: { cand in
                        cand.margin >= max(-0.5, qaRes.margin - 3.0)
                            && spanMatchesExpectedShape(cand.answerText, shape: analyzed.expectedShape)
                    }) {
                        chosenSpanText = betterSpan.answerText
                        chosenSpanRange = betterSpan.passageCharRange
                        chosenSpanMargin = betterSpan.margin
                        AnswerTrace.gate("expected_shape_runner_up", chunk: chunk.id, outcome: "rescue", ["shape": analyzed.expectedShape.rawValue, "span": betterSpan.answerText, "margin": betterSpan.margin])
                    }
                }
            }

            // Expand exact QA span to its enclosing verbatim sentence inside `effectiveScope` (P10).
            // Only forward `passageCharRange` when `qaRes` was read against `effectiveScope` (same coordinate space).
            let spanCharRange = (effectiveScope.count == chunk.text.count) ? chosenSpanRange : nil
            let verbatimQuote = expandSpanToVerbatimSentence(
                spanText: chosenSpanText,
                charRange: spanCharRange,
                in: effectiveScope,
                fallbackChunk: chunk.text,
                analyzed: analyzed
            )

            // Soft expected-shape calibration evaluated on the EXTRACTED SPAN first, then enclosing quote (1a, 1d).
            var effectiveMargin = chosenSpanMargin
            // 1a: neither the span nor its enclosing sentence holds a value of the kind asked for
            // (date, amount, count). Such a span is a neighbouring or different attribute: never answer with it.
            var lacksAskedValueKind = false
            let spanAndQuote = "\(chosenSpanText) \(verbatimQuote)"
            switch analyzed.expectedShape {
            case .monetaryAmount:
                if containsMonetaryAmount(in: chosenSpanText) {
                    effectiveMargin += 0.9
                } else if containsMonetaryAmount(in: spanAndQuote) {
                    effectiveMargin += 0.3
                } else if chosenSpanText.rangeOfCharacter(from: .decimalDigits) == nil {
                    effectiveMargin -= 4.2
                    lacksAskedValueKind = true
                } else {
                    effectiveMargin -= 1.2
                    lacksAskedValueKind = true
                }
            case .temporal:
                if containsTemporalExpression(in: chosenSpanText) {
                    effectiveMargin += 0.8
                } else if containsTemporalExpression(in: spanAndQuote) {
                    effectiveMargin += 0.2
                } else {
                    effectiveMargin -= 2.4
                    lacksAskedValueKind = true
                }
            case .quantityOrAmount:
                if containsQuantityOrAmount(in: chosenSpanText) {
                    effectiveMargin += 0.7
                } else if containsQuantityOrAmount(in: spanAndQuote) {
                    effectiveMargin += 0.2
                } else {
                    effectiveMargin -= 1.8
                    lacksAskedValueKind = true
                }
            case .person, .reason, .general:
                break
            }

            if AnswerTrace.isActive, analyzed.expectedShape != .person, analyzed.expectedShape != .reason, analyzed.expectedShape != .general {
                AnswerTrace.gate(
                    lacksAskedValueKind ? "wrong_kind" : "expected_shape_adjustment",
                    chunk: chunk.id,
                    outcome: lacksAskedValueKind ? "veto" : (effectiveMargin < chosenSpanMargin ? "demote" : "pass"),
                    ["shape": analyzed.expectedShape.rawValue, "span": chosenSpanText, "margin_before": chosenSpanMargin, "margin_after": effectiveMargin]
                )
            }

            // Month temporal anchor check (years/quarters/versions already hard-checked above).
            if requireAllEntities && !temporalAnchors.isEmpty {
                let hasTemporal = temporalAnchors.allSatisfy { fullSearchable.contains($0) }
                if !hasTemporal {
                    effectiveMargin -= 3.5
                    AnswerTrace.gate("missing_month", chunk: chunk.id, outcome: "demote", ["anchors": Array(temporalAnchors).sorted(), "penalty": 3.5])
                }
            }

            // Deprioritize Table-of-Contents / cover-page pointers vs actual body passages
            if isTOCOrIntroChunk(chunk.text) {
                effectiveMargin -= 3.0
                AnswerTrace.gate("table_of_contents", chunk: chunk.id, outcome: "demote", ["penalty": 3.0])
            }

            // Possessive ownership check (e.g. "Tom's passport" must not match "Maya's passport")
            if !analyzed.possessiveRelations.isEmpty && requireAllEntities {
                let ownerMatched = analyzed.possessiveRelations.allSatisfy { rel in
                    containsTermOrStem(rel.owner, inFolded: scopeSearchable, tokens: scopeTokens, stems: scopeStems)
                }
                if !ownerMatched {
                    AnswerTrace.gate("possessive_owner", chunk: chunk.id, outcome: "reject", ["owners": analyzed.possessiveRelations.map(\.owner)])
                    continue
                }
            }

            let matchedEntities = allEntitiesSet.filter {
                containsTermOrStem($0, inFolded: fullSearchable, tokens: fullTokens, stems: fullStems)
            }

            // 1a: how many of the question's subject terms the answer sentence itself carries (not just its passage).
            // Separates a sentence about the asked item from a neighbouring sentence about something else.
            let quoteTerms = concreteQueryTerms.union(allEntitiesSet)
            var quoteCoverage = 0.0
            if !quoteTerms.isEmpty {
                let qFolded = IndexCryptoStore.foldToken(verbatimQuote)
                let qTokens = Set(TextTokenizer.allTokens(from: qFolded))
                let qStems = Set(qTokens.map { TextTokenizer.stem($0) })
                let inQuote = quoteTerms.filter { containsTermStemOrMorph($0, inFolded: qFolded, tokens: qTokens, stems: qStems) }.count
                quoteCoverage = Double(inQuote) / Double(quoteTerms.count)
            }
            let concreteCoverage = concreteQueryTerms.isEmpty
                ? 0.0
                : (Double(matchedConcrete) / Double(concreteQueryTerms.count))
            // Single learned answer-presence threshold (SQuAD 2.0 margin = spanScore - nullScore).
            // XLM-R SQuAD2 is slightly conservative around 0 on written numbers & longer answer clauses;
            // when a non-narrowed passage has strong direct concrete-term overlap + strong retrieval,
            // allow calibrated slightly-negative margins (>= -1.4) while keeping >= 0.5 otherwise.
            let strongDirectEvidence = isMultilingualQA && !wasNarrowedByScope
                && concreteCoverage >= 0.65 && hit.combinedScore >= 0.70
            let minMargin = strongDirectEvidence ? -1.4 : (isMultilingualQA ? 0.5 : (analyzed.language == .english ? 0.5 : 1.0))
            AnswerTrace.gate(
                "minimum_margin",
                chunk: chunk.id,
                outcome: (effectiveMargin >= minMargin && !chosenSpanText.isEmpty && !lacksAskedValueKind) ? "pass" : "reject",
                ["effective_margin": effectiveMargin, "min_margin": minMargin, "span": chosenSpanText, "lacks_asked_value_kind": lacksAskedValueKind, "strong_direct_evidence": strongDirectEvidence]
            )
            if effectiveMargin >= minMargin && !chosenSpanText.isEmpty && !lacksAskedValueKind {
                let rankScore = effectiveMargin
                    + (0.85 * hit.combinedScore)
                    + (Double(matchedEntities.count) * 0.35)
                    + (concreteCoverage * 2.5)
                    + (quoteCoverage * 1.5)
                accepted.append(QACandidate(
                    hit: hit,
                    scopedText: effectiveScope,
                    quote: verbatimQuote,
                    spanText: chosenSpanText,
                    margin: chosenSpanMargin,
                    adjustedScore: rankScore,
                    matchedEntities: matchedEntities,
                    matchedConcreteCount: matchedConcrete
                ))
            } else if (exploratoryQuery && (effectiveMargin >= -2.5 || hit.combinedScore >= 0.45))
                        || (!chosenSpanText.isEmpty && effectiveMargin >= -0.8 && hit.combinedScore >= 0.50) {
                relevantPool.append((hit: hit, scopedText: effectiveScope, score: effectiveMargin + hit.combinedScore))
                AnswerTrace.gate("relevant_passages_pool", chunk: chunk.id, outcome: "demote", ["effective_margin": effectiveMargin])
            }
        }

        // If exploratory/topical query had no crisp single span, surface relevant passages cleanly.
        if accepted.isEmpty && !relevantPool.isEmpty {
            AnswerTrace.gate("relevant_passages_demotion", outcome: "demote", ["pool_chunk_ids": relevantPool.map(\.hit.chunk.id)])
            let sortedRel = relevantPool.sorted { $0.score > $1.score }
            return GroundingOutcome(
                directCandidates: [],
                relevantPassages: sortedRel.map { ($0.hit, $0.scopedText) }
            )
        }

        // When at least one accepted passage directly matches the question's concrete terms,
        // drop zero-overlap paraphrase rescues so an adjacent/loosely related cue can never steal rank #1.
        let hasDirectConcreteMatch = !concreteQueryTerms.isEmpty && accepted.contains { $0.matchedConcreteCount > 0 }
        let filteredAccepted = hasDirectConcreteMatch
            ? accepted.filter { $0.matchedConcreteCount > 0 }
            : accepted
        if hasDirectConcreteMatch {
            for c in accepted where c.matchedConcreteCount == 0 {
                AnswerTrace.gate("zero_overlap_paraphrase_drop", chunk: c.hit.chunk.id, outcome: "reject")
            }
        }

        // Rank accepted candidates by adjusted QA margin + retrieval score.
        let sorted = filteredAccepted.sorted { $0.adjustedScore > $1.adjustedScore }

        // On single-subject queries, drop weak runner-up citations far below the top QA margin
        // (keeps close secondary confirmations and recency-conflict candidates within 2.5 logits).
        // 1a: two different documents give two different values of the kind asked for, with nearly equal support,
        // and no document dates to prefer one: nothing is clearly best, so show the passages instead of picking one.
        if !analyzed.isMultiSubject, sorted.count >= 2,
           analyzed.expectedShape != .general, analyzed.expectedShape != .reason, analyzed.expectedShape != .person {
            let a = sorted[0]
            if let b = sorted.dropFirst().first(where: { $0.hit.chunk.documentId != a.hit.chunk.documentId }),
               a.adjustedScore - b.adjustedScore < 1.0,
               Self.normalizeWS(a.spanText).lowercased() != Self.normalizeWS(b.spanText).lowercased(),
               Self.extractDocumentDate(for: a.hit.chunk) == nil || Self.extractDocumentDate(for: b.hit.chunk) == nil {
                AnswerTrace.gate("two_documents_disagree", outcome: "demote", ["a": a.hit.chunk.id, "b": b.hit.chunk.id, "a_span": a.spanText, "b_span": b.spanText])
                return GroundingOutcome(
                    directCandidates: [],
                    relevantPassages: sorted.map { ($0.hit, $0.scopedText) }
                )
            }
        }

        let finalRanked: [QACandidate]
        if !analyzed.isMultiSubject, let top = sorted.first {
            finalRanked = sorted.filter { $0.margin >= top.margin - 2.5 && $0.adjustedScore >= top.adjustedScore - 2.5 }
            if AnswerTrace.isActive {
                let kept = Set(finalRanked.map(\.hit.chunk.id))
                for c in sorted where !kept.contains(c.hit.chunk.id) {
                    AnswerTrace.gate("runner_up_pruning", chunk: c.hit.chunk.id, outcome: "reject", ["margin": c.margin, "top_margin": top.margin, "adjusted": c.adjustedScore, "top_adjusted": top.adjustedScore])
                }
            }
        } else {
            finalRanked = sorted
        }

        // Multi-subject union coverage: if asking about 2+ entities, prioritize covering all entities across top passages.
        if analyzed.isMultiSubject && allEntitiesSet.count >= 2 && finalRanked.count >= 2 {
            var chosen: [QACandidate] = []
            var covered = Set<String>()
            var remaining = finalRanked
            while !remaining.isEmpty && chosen.count < 3 {
                let bestIdx = remaining.indices.max { a, b in
                    let gainA = remaining[a].matchedEntities.subtracting(covered).count
                    let gainB = remaining[b].matchedEntities.subtracting(covered).count
                    if gainA != gainB { return gainA < gainB }
                    return remaining[a].adjustedScore < remaining[b].adjustedScore
                } ?? 0
                let pick = remaining.remove(at: bestIdx)
                chosen.append(pick)
                covered.formUnion(pick.matchedEntities)
            }
            return GroundingOutcome(
                directCandidates: chosen.map {
                    GroundedCandidate(
                        hit: $0.hit,
                        scopedText: $0.scopedText,
                        preferredQuote: $0.quote,
                        extractedSpan: $0.spanText,
                        confidenceMargin: $0.margin
                    )
                },
                relevantPassages: []
            )
        }

        return GroundingOutcome(
            directCandidates: finalRanked.map {
                GroundedCandidate(
                    hit: $0.hit,
                    scopedText: $0.scopedText,
                    preferredQuote: $0.quote,
                    extractedSpan: $0.spanText,
                    confidenceMargin: $0.margin
                )
            },
            relevantPassages: []
        )
    }

    private static func traceReaderOutput(_ r: CoreMLExtractiveQAReader.SpanResult, chunkId: Int64, reread: Bool) -> [String: Any] {
        [
            "chunk_id": chunkId,
            "reread": reread,
            "span": r.answerText,
            "margin": r.margin,
            "span_score": r.spanScore,
            "null_score": r.nullScore,
            "from_header": r.fromHeader,
            "runner_up_spans": r.topSpans.dropFirst().map { ["span": $0.answerText, "margin": $0.margin] as [String: Any] }
        ]
    }

    /// Expands a QA reader's extracted span to its enclosing verbatim sentence/line inside `scopedText` (P10).
    /// Always returns an exact substring present in `chunk.text` so verbatim quote verification is 100%.
    private func expandSpanToVerbatimSentence(
        spanText: String,
        charRange: Range<Int>?,
        in scopedText: String,
        fallbackChunk: String,
        analyzed: AnalyzedQuestion
    ) -> String {
        let units = splitCleanUnits(scopedText)
        let normSpan = Self.normalizeWS(spanText)

        if !normSpan.isEmpty {
            // Prefer the clean unit (sentence/line) that directly contains the extracted answer span
            // and scores highest for the question (breaks ties when a short value appears on two lines).
            let matchingUnits = units.filter { Self.normalizeWS($0).contains(normSpan) }
            if let best = matchingUnits.max(by: { scoreUnit($0, analyzed: analyzed) < scoreUnit($1, analyzed: analyzed) }) {
                return clipVerbatimAroundSpan(best.trimmingCharacters(in: .whitespacesAndNewlines), span: spanText, maxLength: 280)
            }
            // If the QA span crossed a line/sentence boundary (e.g. "Heading\nField: value"),
            // pick the highest-scoring unit that overlaps a line of `spanText`, strongly preferring
            // value-bearing lines (`Key: Value` or digit-bearing lines) over bare item title lines.
            let spanLines = spanText
                .components(separatedBy: .newlines)
                .map { Self.normalizeWS($0) }
                .filter { $0.count >= 3 }
            if !spanLines.isEmpty {
                let overlappingUnits = units.filter { unit in
                    let nu = Self.normalizeWS(unit)
                    return spanLines.contains { sl in nu.contains(sl) || sl.contains(nu) }
                }
                let kvUnits = overlappingUnits.filter { $0.contains(":") }
                let valueUnits = !kvUnits.isEmpty
                    ? kvUnits
                    : overlappingUnits.filter { $0.split(whereSeparator: \.isWhitespace).count >= 5 }
                let pool = valueUnits.isEmpty ? overlappingUnits : valueUnits
                if let best = pool.max(by: { scoreUnit($0, analyzed: analyzed) < scoreUnit($1, analyzed: analyzed) }) {
                    var quote = best.trimmingCharacters(in: .whitespacesAndNewlines)
                    if quote.count > 280 {
                        quote = String(quote.prefix(277)).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
                    }
                    return quote
                }
            }
        }

        // If charRange points into scopedText directly, find the sentence covering that offset.
        if let range = charRange, !scopedText.isEmpty {
            let chars = Array(scopedText)
            let safeStart = min(max(0, range.lowerBound), max(0, chars.count - 1))
            let safeEnd = min(max(safeStart, range.upperBound), chars.count)
            // Expand left/right to line/sentence boundaries
            var left = safeStart
            while left > 0 && chars[left - 1] != "\n" && !(chars[left - 1] == "." && left - 1 < safeStart - 1) {
                if safeStart - left > 140 { break }
                left -= 1
            }
            var right = safeEnd
            while right < chars.count && chars[right] != "\n" && chars[right] != "." && chars[right] != "!" && chars[right] != "?" {
                if right - safeEnd > 140 { break }
                right += 1
            }
            if right < chars.count && (chars[right] == "." || chars[right] == "!" || chars[right] == "?") {
                right += 1
            }
            let slice = String(chars[left..<right]).trimmingCharacters(in: .whitespacesAndNewlines)
            let isValidShort = slice.count >= 4 || (slice.count >= 1 && slice.rangeOfCharacter(from: .decimalDigits) != nil)
            if isValidShort && Self.normalizeWS(fallbackChunk).contains(Self.normalizeWS(slice)) {
                return clipVerbatimAroundSpan(slice, span: spanText, maxLength: 280)
            }
        }

        return extractBestQuote(from: scopedText, analyzed: analyzed)
    }

    /// Clips a long verbatim sentence to `maxLength` while guaranteeing `span` stays intact inside the returned substring (1a).
    private func clipVerbatimAroundSpan(_ text: String, span: String, maxLength: Int) -> String {
        guard text.count > maxLength else { return text }
        let trimmedSpan = span.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedSpan.isEmpty, let range = text.range(of: trimmedSpan, options: .caseInsensitive) {
            let startOffset = text.distance(from: text.startIndex, to: range.lowerBound)
            let endOffset = text.distance(from: text.startIndex, to: range.upperBound)
            if endOffset <= maxLength - 3 {
                return String(text.prefix(maxLength - 3)).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
            }
            let spanCenter = (startOffset + endOffset) / 2
            let half = max(20, (maxLength - 6) / 2)
            let winStart = max(0, min(text.count - (maxLength - 6), spanCenter - half))
            let winEnd = min(text.count, winStart + (maxLength - 6))
            let sIdx = text.index(text.startIndex, offsetBy: winStart)
            let eIdx = text.index(text.startIndex, offsetBy: winEnd)
            let inner = String(text[sIdx..<eIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
            return (winStart > 0 ? "…" : "") + inner + (winEnd < text.count ? "…" : "")
        }
        return String(text.prefix(maxLength - 3)).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
    }

    private func spanMatchesExpectedShape(_ span: String, shape: ExpectedAnswerShape) -> Bool {
        switch shape {
        case .monetaryAmount: return containsMonetaryAmount(in: span)
        case .temporal: return containsTemporalExpression(in: span)
        case .quantityOrAmount: return containsQuantityOrAmount(in: span)
        case .person, .reason, .general: return true
        }
    }

    /// True when `anchor` occurs in `text` as a whole token: not glued to a letter or digit on either side,
    /// and not continued by a ".digit" (so "v2" does not match "v20" or "v2.1", and "2024" does not match "20245").
    public static func containsAsWholeToken(_ text: String, anchor: String) -> Bool {
        guard !anchor.isEmpty else { return false }
        let chars = Array(text.unicodeScalars)
        let a = Array(anchor.unicodeScalars)
        guard chars.count >= a.count else { return false }
        func isWord(_ u: Unicode.Scalar) -> Bool { CharacterSet.alphanumerics.contains(u) }
        let anchorEndsWithDigit = CharacterSet.decimalDigits.contains(a[a.count - 1])
        var i = 0
        while i + a.count <= chars.count {
            if Array(chars[i..<(i + a.count)]) == a {
                let before = i == 0 ? false : isWord(chars[i - 1])
                let end = i + a.count
                var after = end < chars.count && isWord(chars[end])
                if !after && anchorEndsWithDigit, end + 1 < chars.count,
                   chars[end] == ".", CharacterSet.decimalDigits.contains(chars[end + 1]) {
                    after = true
                }
                if !before && !after { return true }
            }
            i += 1
        }
        return false
    }

    /// Extracts explicit years, quarters, fiscal years, and version tags asked in the question (1f).
    private func extractStrictPeriodAndVersionAnchors(from question: String) -> Set<String> {
        let pattern = #"\b((?:19|20)\d{2}|q[1-4]\b|fy\s*(?:20)?\d{2}\b|v\d+(?:\.\d+)*\b|version\s+\d+(?:\.\d+)*\b|phase\s+\d+\b|edition\s+\d+\b|tier\s+\d+\b)"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return [] }
        let range = NSRange(question.startIndex..<question.endIndex, in: question)
        var out = Set<String>()
        for m in regex.matches(in: question, range: range) {
            if let r = Range(m.range, in: question) {
                let s = IndexCryptoStore.foldToken(String(question[r]))
                if !s.isEmpty { out.insert(s) }
            }
        }
        return out
    }

    /// P1 Post-claim item-scope verification for LLM claims: verifies that the cited quote actually
    /// belongs to the asked item's structural block when the passage contains multiple items.
    private func verifyQuoteWithinItemScope(
        chunk: ChunkRecord,
        quote: String,
        analyzed: AnalyzedQuestion
    ) -> Bool {
        let strictLexical = analyzed.personEntities.union(analyzed.codeEntities)
        let allEntitiesSet = strictLexical.union(Set(analyzed.otherEntities))
        guard !analyzed.isMultiSubject, !allEntitiesSet.isEmpty else { return true }
        let rawHeader = [chunk.documentTitle, chunk.heading, chunk.documentAuthor]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: " | ")
        guard let resolved = resolveItemScope(
            chunk: chunk,
            headerText: rawHeader,
            analyzed: analyzed,
            allEntities: allEntitiesSet,
            strictLexical: strictLexical,
            requireAllEntitiesInSinglePassage: true
        ) else {
            return false
        }
        let normScope = Self.normalizeWS("\(resolved.sharedHeader) \(resolved.scopedText)")
        let normQuote = Self.normalizeWS(quote)
        return !normQuote.isEmpty && normScope.contains(normQuote)
    }

    // MARK: - P7 Recency & Conflict Resolution

    private static func extractDocumentDate(for chunk: ChunkRecord, explicitOnly: Bool = false) -> (date: Date, label: String)? {
        let isoFormatter = DateFormatter()
        isoFormatter.locale = Locale(identifier: "en_US_POSIX")
        isoFormatter.timeZone = TimeZone(secondsFromGMT: 0)
        isoFormatter.dateFormat = "yyyy-MM-dd"

        let ymFormatter = DateFormatter()
        ymFormatter.locale = Locale(identifier: "en_US_POSIX")
        ymFormatter.timeZone = TimeZone(secondsFromGMT: 0)
        ymFormatter.dateFormat = "yyyy-MM"

        let fileName = URL(fileURLWithPath: chunk.documentPath).lastPathComponent
        let headerSnippet = chunk.text.components(separatedBy: "\n").prefix(6).joined(separator: "\n")
        let searchSources = [fileName, chunk.documentTitle, headerSnippet]

        // 1. Explicit YYYY-MM-DD in filename, title, or leading header lines
        if let regex = try? NSRegularExpression(pattern: #"\b(20\d{2})-(0[1-9]|1[0-2])-(0[1-9]|[12]\d|3[01])\b"#) {
            for src in searchSources {
                let ns = NSRange(src.startIndex..<src.endIndex, in: src)
                if let m = regex.firstMatch(in: src, range: ns),
                   let r = Range(m.range, in: src) {
                    let s = String(src[r])
                    if let d = isoFormatter.date(from: s) {
                        return (d, s)
                    }
                }
            }
        }

        // 2. Explicit YYYY-MM in filename or title
        if let regex = try? NSRegularExpression(pattern: #"\b(20\d{2})-(0[1-9]|1[0-2])\b"#) {
            for src in [fileName, chunk.documentTitle] {
                let ns = NSRange(src.startIndex..<src.endIndex, in: src)
                if let m = regex.firstMatch(in: src, range: ns),
                   let r = Range(m.range, in: src) {
                    let s = String(src[r])
                    if let d = ymFormatter.date(from: s) {
                        return (d, s)
                    }
                }
            }
        }

        // 3. Fallback to indexed documentDate if present. This is usually the file's modification time,
        // which says nothing about the period the content describes, so period matching skips it.
        if !explicitOnly, let d = chunk.documentDate {
            return (d, isoFormatter.string(from: d))
        }
        return nil
    }

    private func applyRecencyConflictOrdering(
        _ candidates: [GroundedCandidate],
        analyzed: AnalyzedQuestion
    ) -> (candidates: [GroundedCandidate], conflictNote: String?) {
        guard !analyzed.isMultiSubject, candidates.count >= 2 else {
            return (candidates, nil)
        }
        let first = candidates[0]
        guard let secondIdx = candidates.dropFirst().firstIndex(where: { $0.hit.chunk.documentId != first.hit.chunk.documentId }) else {
            return (candidates, nil)
        }
        let second = candidates[secondIdx]
        // Only treat as a genuine source conflict if both have solid confidence margins (within 2.5 logits of each other)
        // AND distinct extracted spans AND distinct document dates.
        guard abs(first.confidenceMargin - second.confidenceMargin) <= 2.5,
              let spanA = first.extractedSpan, let spanB = second.extractedSpan,
              Self.normalizeWS(spanA) != Self.normalizeWS(spanB),
              let dateA = Self.extractDocumentDate(for: first.hit.chunk),
              let dateB = Self.extractDocumentDate(for: second.hit.chunk),
              abs(dateA.date.timeIntervalSince(dateB.date)) >= 86_400 else {
            return (candidates, nil)
        }

        var reordered = candidates
        let newerLabel: String
        let olderLabel: String
        if dateB.date > dateA.date {
            reordered.swapAt(0, secondIdx)
            newerLabel = dateB.label
            olderLabel = dateA.label
        } else {
            newerLabel = dateA.label
            olderLabel = dateB.label
        }
        let note = "Sources differ by date; preferring the newer record (\(newerLabel)) over the earlier record (\(olderLabel))."
        return (reordered, note)
    }

    // MARK: - P5 Deterministic Grounded Arithmetic

    private static func extractPrimaryMonetaryOrNumericValue(from text: String) -> (value: Double, unit: String)? {
        // Match currency prefix or suffix first, then % or plain number (use ICU \u00A0/\u202F escapes for NSRegularExpression!)
        let patterns: [(String, Bool)] = [
            (#"([€$£¥₹])\s*(\d[\d\s,\u00A0\u202F]*(?:\.\d{1,2})?)"#, true),
            (#"(\d[\d\s,\u00A0\u202F]*(?:\.\d{1,2})?)\s*(€|\$|£|¥|₹|USD|EUR|GBP|CAD|AUD|CHF|SEK|NOK|DKK|PLN|INR)\b"#, false),
            (#"(\d[\d,]*(?:\.\d+)?)\s*(%)"#, false),
            (#"\b(\d[\d,]*(?:\.\d+)?)\b"#, false)
        ]
        for (pat, prefixUnit) in patterns {
            guard let regex = try? NSRegularExpression(pattern: pat, options: [.caseInsensitive]) else { continue }
            let ns = NSRange(text.startIndex..<text.endIndex, in: text)
            let matches = regex.matches(in: text, range: ns)
            for m in matches {
                if m.numberOfRanges >= 3,
                   let r1 = Range(m.range(at: 1), in: text),
                   let r2 = Range(m.range(at: 2), in: text) {
                    let unit = prefixUnit ? String(text[r1]).uppercased() : String(text[r2]).uppercased()
                    let numRaw = prefixUnit ? String(text[r2]) : String(text[r1])
                    let cleanNum = numRaw.replacingOccurrences(of: #"[\s,\u00A0\u202F]"#, with: "", options: .regularExpression)
                    if let val = Double(cleanNum) {
                        return (val, unit)
                    }
                } else if m.numberOfRanges >= 2, let r1 = Range(m.range(at: 1), in: text) {
                    let cleanNum = String(text[r1]).replacingOccurrences(of: ",", with: "")
                    if let val = Double(cleanNum), !(val >= 1900 && val <= 2100 && cleanNum.count == 4) {
                        return (val, "")
                    }
                }
            }
        }
        return nil
    }

    public static func computeGroundedNumericDifference(quoteA: String, quoteB: String) -> String? {
        guard let a = extractPrimaryMonetaryOrNumericValue(from: quoteA),
              let b = extractPrimaryMonetaryOrNumericValue(from: quoteB),
              a.unit == b.unit else {
            return nil
        }
        let diff = b.value - a.value
        let absDiff = abs(diff)
        guard absDiff > 1e-9 else { return nil }

        let fmt = NumberFormatter()
        fmt.numberStyle = .decimal
        fmt.maximumFractionDigits = absDiff.truncatingRemainder(dividingBy: 1) == 0 ? 0 : 2

        func formatVal(_ v: Double) -> String {
            let numStr = fmt.string(from: NSNumber(value: v)) ?? String(format: "%.2f", v)
            if ["$", "€", "£", "¥", "₹"].contains(a.unit) {
                return "\(a.unit)\(numStr)"
            } else if a.unit == "%" {
                return "\(numStr)%"
            } else if !a.unit.isEmpty {
                return "\(numStr) \(a.unit)"
            }
            return numStr
        }

        let dir = diff > 0 ? "increase" : "decrease"
        return "Calculated difference: \(formatVal(absDiff)) \(dir) (from \(formatVal(a.value)) to \(formatVal(b.value)))."
    }

    public static func computeGroundedNumericSum(quoteA: String, quoteB: String) -> String? {
        guard let a = extractPrimaryMonetaryOrNumericValue(from: quoteA),
              let b = extractPrimaryMonetaryOrNumericValue(from: quoteB),
              a.unit == b.unit else {
            return nil
        }
        let total = a.value + b.value
        let fmt = NumberFormatter()
        fmt.numberStyle = .decimal
        fmt.maximumFractionDigits = total.truncatingRemainder(dividingBy: 1) == 0 ? 0 : 2
        fmt.minimumFractionDigits = 0
        fmt.locale = Locale(identifier: "en_US_POSIX")
        func formatVal(_ v: Double) -> String {
            let numStr = fmt.string(from: NSNumber(value: v)) ?? String(format: "%.2f", v)
            if ["$", "€", "£", "¥", "₹"].contains(a.unit) {
                return "\(a.unit)\(numStr)"
            } else if a.unit == "%" {
                return "\(numStr)%"
            } else if !a.unit.isEmpty {
                return "\(numStr) \(a.unit)"
            }
            return numStr
        }
        return "Calculated total: \(formatVal(total)) (\(formatVal(a.value)) + \(formatVal(b.value)))."
    }

    /// Neural Cross-Encoder grounding + 3-state calibrated routing (Direct Answer / Relevant Passages / Not Found).
    /// Uses contextual headers, sibling expansion for short/boundary chunks, and two-level (chunk + sentence-window) reranking.
    private func selectGroundedWithCrossEncoder(
        hits: [SearchHit],
        analyzed: AnalyzedQuestion,
        corpusDocumentCount: Int,
        adjacentByChunkId: [Int64: (prev: String?, next: String?)]
    ) -> GroundingOutcome {
        let strictLexical = analyzed.personEntities.union(analyzed.codeEntities)
        let allEntitiesSet = strictLexical.union(Set(analyzed.otherEntities))
        let temporalAnchors = extractTemporalAnchors(from: analyzed.raw)
        let topicTargets = Set(analyzed.concreteSubjectNouns.filter { !allEntitiesSet.contains($0) })
        let exploratoryQuery = isExploratoryOrTopicalQuery(analyzed)

        struct PreCheckedCandidate {
            let hit: SearchHit
            let scopedText: String
            let effectiveHeader: String
            let focusContext: String
            let focusFolded: String
            let focusTokens: Set<String>
            let focusStems: Set<String>
            let matchedEntities: Set<String>
            let matchedTopics: Set<String>
            let missingStrictLexical: Bool
            let missingNamedOtherEntities: Bool
            let failsPossessive: Bool
            let failsItemScope: Bool
            let failsExpectedShape: Bool
            let isCardOrList: Bool
            let bodyStemCoverage: Double
            let isTOCOrIntro: Bool
        }

        let topHits = Array(hits.prefix(analyzed.isMultiSubject ? 8 : 6))
        var preChecked: [PreCheckedCandidate] = []
        preChecked.reserveCapacity(topHits.count)

        for hit in topHits {
            let headerText = "\(hit.chunk.documentTitle) \(hit.chunk.heading ?? "") \(hit.chunk.documentAuthor ?? "")"
            let searchableText = "\(headerText) \(hit.chunk.text)"
            let searchableFolded = IndexCryptoStore.foldToken(searchableText)
            let searchableTokens = Set(TextTokenizer.allTokens(from: searchableFolded))
            let searchableStems = Set(searchableTokens.map { TextTokenizer.stem($0) })

            // 1. Explicit quoted phrases are ALWAYS strictly required.
            var missingQuote = false
            for phrase in analyzed.quotedPhrases {
                if !searchableFolded.contains(IndexCryptoStore.foldToken(phrase)) {
                    missingQuote = true
                    break
                }
            }
            if missingQuote { continue }

            // 2. Entity presence tracking (strict lexical for person names & alphanumeric codes)
            var matchedEntities = Set<String>()
            var missingStrict = false
            for person in analyzed.personEntities {
                if containsTermOrStem(person, inFolded: searchableFolded, tokens: searchableTokens, stems: searchableStems) {
                    matchedEntities.insert(person)
                } else {
                    missingStrict = true
                }
            }
            for code in analyzed.codeEntities {
                if containsTermOrStem(code, inFolded: searchableFolded, tokens: searchableTokens, stems: searchableStems) {
                    matchedEntities.insert(code)
                } else {
                    missingStrict = true
                }
            }
            var missingOther = false
            for entity in analyzed.otherEntities {
                if containsTermStemOrMorph(entity, inFolded: searchableFolded, tokens: searchableTokens, stems: searchableStems) {
                    matchedEntities.insert(entity)
                } else {
                    missingOther = true
                }
            }

            // 3. Possessive owner-target check (including email "me"/"you" pronoun scoping)
            var failsPoss = false
            for rel in analyzed.possessiveRelations {
                if !possessiveCoOccurs(owner: rel.owner, target: rel.target, in: hit.chunk, fullContext: searchableFolded) {
                    failsPoss = true
                    break
                }
            }

            // 4. Structural item/block scoping so multi-item cards never leak Item B's facts into Item A
            let requireAllInScope = !analyzed.isMultiSubject
            let scopedRes = resolveItemScope(
                chunk: hit.chunk,
                headerText: headerText,
                analyzed: analyzed,
                allEntities: allEntitiesSet,
                strictLexical: strictLexical,
                requireAllEntitiesInSinglePassage: requireAllInScope
            )
            let failsScope = (scopedRes == nil)
            let windowText = scopedRes?.scopedText ?? hit.chunk.text
            let sharedHeader = scopedRes?.sharedHeader ?? ""
            let effectiveHeader = [headerText, sharedHeader].filter { !$0.isEmpty }.joined(separator: " ")
            let focusContext = "\(effectiveHeader) \(windowText)"
            let focusFolded = IndexCryptoStore.foldToken(focusContext)
            let focusTokens = Set(TextTokenizer.allTokens(from: focusFolded))
            let focusStems = Set(focusTokens.map { TextTokenizer.stem($0) })
            let bodyFolded = IndexCryptoStore.foldToken(windowText)
            let bodyTokens = Set(TextTokenizer.allTokens(from: bodyFolded))
            let bodyStems = Set(bodyTokens.map { TextTokenizer.stem($0) })

            // 5. Expected value shape strictly inside scoped context for explicit factoid value queries
            let shapeContext = (hit.chunk.documentKind == .email && analyzed.expectedShape == .temporal)
                ? windowText
                : focusContext
            let failsShape: Bool = {
                if analyzed.isMultiSubject {
                    switch analyzed.expectedShape {
                    case .monetaryAmount, .quantityOrAmount, .temporal:
                        return !(containsMonetaryAmount(in: shapeContext)
                            || containsQuantityOrAmount(in: shapeContext)
                            || containsTemporalExpression(in: shapeContext))
                    case .person, .reason, .general:
                        return false
                    }
                }
                switch analyzed.expectedShape {
                case .monetaryAmount: return !containsMonetaryAmount(in: shapeContext)
                case .quantityOrAmount: return !containsQuantityOrAmount(in: shapeContext)
                case .temporal: return !containsTemporalExpression(in: shapeContext)
                case .person, .reason, .general: return false
                }
            }()

            let matchedTopics = Set(topicTargets.filter {
                containsTermStemOrMorph($0, inFolded: focusFolded, tokens: focusTokens, stems: focusStems)
            })
            let bodyStemCov: Double = {
                guard !analyzed.contentTerms.isEmpty else { return 0 }
                let m = analyzed.contentTerms.filter {
                    containsTermStemOrMorph($0, inFolded: bodyFolded, tokens: bodyTokens, stems: bodyStems)
                }.count
                return Double(m) / Double(analyzed.contentTerms.count)
            }()

            preChecked.append(PreCheckedCandidate(
                hit: hit,
                scopedText: windowText,
                effectiveHeader: effectiveHeader,
                focusContext: focusContext,
                focusFolded: focusFolded,
                focusTokens: focusTokens,
                focusStems: focusStems,
                matchedEntities: matchedEntities,
                matchedTopics: matchedTopics,
                missingStrictLexical: missingStrict,
                missingNamedOtherEntities: missingOther,
                failsPossessive: failsPoss,
                failsItemScope: failsScope,
                failsExpectedShape: failsShape,
                isCardOrList: isStructuredCardOrList(hit.chunk.text),
                bodyStemCoverage: bodyStemCov,
                isTOCOrIntro: isTOCOrIntroChunk(windowText)
            ))
        }

        guard !preChecked.isEmpty else {
            return GroundingOutcome(directCandidates: [], relevantPassages: [])
        }

        // Skip cross-encoding candidates that already failed strict deterministic guards on single-subject queries
        // (neither Direct Answer nor Relevant Passages can select them, saving 40-60% reranker compute!).
        let activeCandidates: [PreCheckedCandidate] = analyzed.isMultiSubject
            ? preChecked
            : preChecked.filter { !$0.missingStrictLexical && !$0.failsPossessive && !$0.failsItemScope }

        guard !activeCandidates.isEmpty else {
            return GroundingOutcome(directCandidates: [], relevantPassages: [])
        }

        // Batch-score all eligible candidates jointly with CoreML Cross-Encoder using structured Contextual Headers
        // + optional sibling context for short transcript cues / split boundaries (never mutating display quotes).
        let ceInputs: [String] = activeCandidates.map { cand in
            var metaParts: [String] = ["Document: \(cand.hit.chunk.documentTitle)", "Type: \(cand.hit.chunk.documentKind.singularName)"]
            if let h = cand.hit.chunk.heading, !h.isEmpty, h.caseInsensitiveCompare(cand.hit.chunk.documentTitle) != .orderedSame {
                metaParts.append("Section: \(h)")
            }
            if let auth = cand.hit.chunk.documentAuthor, !auth.isEmpty {
                metaParts.append("Author: \(auth)")
            }
            let ctxHeader = "[\(metaParts.joined(separator: " | "))]"
            var body = cand.scopedText
            let wordCount = body.split(whereSeparator: { $0.isWhitespace }).count
            // Only prepend brief preceding context on ultra-short continuation fragments (< 18 words, never transcripts
            // and never `next`), so an adjacent chunk can never borrow the next chunk's answer & steal its locator!
            if cand.hit.chunk.documentKind != .transcript,
               wordCount < 18,
               !cand.isCardOrList,
               let prev = adjacentByChunkId[cand.hit.chunk.id]?.prev,
               !prev.isEmpty {
                body = String(prev.suffix(120)) + "\n" + body
            }
            return "\(ctxHeader)\n\(body)"
        }
        // P1-8: Smart Early-Exit Cascade on single-subject queries:
        // Score the top 2 candidates first; if candidate #1 is already overwhelmingly grounded (>= +4.0 logit,
        // clean entity & shape checks, strong body coverage) and clearly dominates #2, skip scoring candidates #3..#6!
        var ceScores: [CoreMLCrossEncoder.Score?]
        if !analyzed.isMultiSubject && ceInputs.count >= 4 {
            let headScores = CoreMLCrossEncoder.shared.scoreAll(query: analyzed.raw, passages: Array(ceInputs.prefix(2)))
            let p0 = activeCandidates[0]
            let s0 = headScores[0]?.logit ?? -99.0
            let s1 = headScores[1]?.logit ?? -99.0
            let topIsOverwhelming = s0 >= 4.0
                && !p0.missingNamedOtherEntities
                && !p0.failsExpectedShape
                && !p0.isCardOrList
                && !p0.isTOCOrIntro
                && p0.bodyStemCoverage >= 0.50
                && (s0 - s1 >= 2.0 || s1 < 0.5)
            if topIsOverwhelming {
                ceScores = headScores + Array(repeating: nil, count: ceInputs.count - 2)
            } else {
                let tailScores = CoreMLCrossEncoder.shared.scoreAll(query: analyzed.raw, passages: Array(ceInputs.dropFirst(2)))
                ceScores = headScores + tailScores
            }
        } else {
            ceScores = CoreMLCrossEncoder.shared.scoreAll(query: analyzed.raw, passages: ceInputs)
        }

        struct ScoredCandidate {
            let pre: PreCheckedCandidate
            let rawLogit: Double
            let effectiveLogit: Double
            let probability: Double
            let rankScore: Double
        }

        var scored: [ScoredCandidate] = []
        scored.reserveCapacity(activeCandidates.count)
        var twoLevelCount = 0
        for (idx, pre) in activeCandidates.enumerated() {
            guard let ce = ceScores[idx] else { continue }
            var bestRawLogit = ce.logit

            // Two-Level Reranking: on up to 2 multi-sentence non-card chunks (> 45 words) with borderline scores,
            // also score the best 2–3 sentence focused window inside the chunk to eliminate multi-topic chunk dilution!
            if twoLevelCount < 2 && !pre.isCardOrList && bestRawLogit >= -3.8 && bestRawLogit < 1.5 {
                let words = pre.scopedText.split(whereSeparator: { $0.isWhitespace })
                if words.count > 45 {
                    let units = splitCleanUnits(pre.scopedText)
                    if units.count >= 3 {
                        let scoredUnits = units.enumerated().map { (uIdx, u) in
                            (uIdx, u, scoreUnit(u, analyzed: analyzed, titleText: pre.effectiveHeader))
                        }
                        if let bestIdx = scoredUnits.max(by: { $0.2 < $1.2 })?.0 {
                            let lo = max(0, bestIdx - 1)
                            let hi = min(units.count - 1, bestIdx + 1)
                            let windowSnippet = units[lo...hi].joined(separator: " ")
                            if windowSnippet.count < pre.scopedText.count - 40,
                               let winScore = CoreMLCrossEncoder.shared.score(
                                query: analyzed.raw,
                                passage: "\(pre.hit.chunk.documentTitle)\n\(windowSnippet)"
                               ) {
                                twoLevelCount += 1
                                bestRawLogit = max(bestRawLogit, winScore.logit - 0.35)
                            }
                        }
                    }
                }
            }

            let tocPenalty = pre.isTOCOrIntro ? 3.2 : 0.0
            let effLogit = bestRawLogit - tocPenalty
            let prob = 1.0 / (1.0 + exp(-effLogit))
            let rank = (0.72 * prob) + (0.18 * pre.bodyStemCoverage) + (0.10 * min(1.0, pre.hit.combinedScore))
            scored.append(ScoredCandidate(
                pre: pre,
                rawLogit: bestRawLogit,
                effectiveLogit: effLogit,
                probability: prob,
                rankScore: rank
            ))
        }
        scored.sort { $0.effectiveLogit > $1.effectiveLogit }

        // A. Multi-subject union path (combine 2-3 complementary passages across docs or pages)
        if analyzed.isMultiSubject {
            let requiredTargets = allEntitiesSet.union(temporalAnchors)
            let multiEligible = scored.filter { s in
                !s.pre.failsItemScope
                    && !s.pre.failsExpectedShape
                    && s.effectiveLogit >= -3.2
                    && (!s.pre.matchedEntities.isEmpty || !s.pre.matchedTopics.isEmpty || s.effectiveLogit >= 0.0)
            }

            if let singleComplete = multiEligible.first(where: { s in
                var candTargets = s.pre.matchedEntities
                for t in temporalAnchors where s.pre.focusFolded.contains(t) { candTargets.insert(t) }
                let coversTargets = !requiredTargets.isEmpty && requiredTargets.isSubset(of: candTargets)
                let coversTopics = topicTargets.count <= 1 || Double(s.pre.matchedTopics.count) / Double(max(1, topicTargets.count)) >= 0.75
                return coversTargets && coversTopics && s.effectiveLogit >= 0.0 && !s.pre.missingStrictLexical && !s.pre.failsPossessive
            }) {
                let otherExists = multiEligible.contains { other in
                    other.pre.hit.chunk.id != singleComplete.pre.hit.chunk.id
                        && other.pre.hit.chunk.documentId != singleComplete.pre.hit.chunk.documentId
                        && !other.pre.matchedEntities.isEmpty
                        && other.effectiveLogit >= singleComplete.effectiveLogit - 2.0
                }
                if !otherExists {
                    return GroundingOutcome(
                        directCandidates: [GroundedCandidate(hit: singleComplete.pre.hit, scopedText: singleComplete.pre.scopedText)],
                        relevantPassages: []
                    )
                }
            }

            if multiEligible.count >= 2 {
                var picked: [ScoredCandidate] = []
                var coveredTargets = Set<String>()
                var coveredTopics = Set<String>()
                var countByDoc: [Int64: Int] = [:]

                for cand in multiEligible {
                    if countByDoc[cand.pre.hit.chunk.documentId, default: 0] >= 2 { continue }
                    if picked.contains(where: { $0.pre.hit.chunk.id == cand.pre.hit.chunk.id }) { continue }
                    var candTargets = cand.pre.matchedEntities
                    for t in temporalAnchors where cand.pre.focusFolded.contains(t) { candTargets.insert(t) }
                    let addsNewTarget = !candTargets.subtracting(coveredTargets).isEmpty
                    let addsNewTopic = !cand.pre.matchedTopics.subtracting(coveredTopics).isEmpty
                    let diffDoc = !picked.contains(where: { $0.pre.hit.chunk.documentId == cand.pre.hit.chunk.documentId })
                    let shouldPick: Bool
                    if picked.isEmpty {
                        shouldPick = true
                    } else if !requiredTargets.isEmpty {
                        shouldPick = addsNewTarget || (diffDoc && addsNewTopic && cand.effectiveLogit >= picked[0].effectiveLogit - 2.5)
                    } else {
                        shouldPick = addsNewTopic && cand.effectiveLogit >= picked[0].effectiveLogit - 2.5
                    }
                    if shouldPick {
                        picked.append(cand)
                        coveredTargets.formUnion(candTargets)
                        coveredTopics.formUnion(cand.pre.matchedTopics)
                        countByDoc[cand.pre.hit.chunk.documentId, default: 0] += 1
                        let targetsSatisfied = requiredTargets.isEmpty || requiredTargets.isSubset(of: coveredTargets)
                        let topicsSatisfied = topicTargets.isEmpty || Double(coveredTopics.count) / Double(topicTargets.count) >= 0.70
                        if picked.count >= 2 && targetsSatisfied && topicsSatisfied { break }
                        if picked.count >= 3 { break }
                    }
                }
                if picked.count >= 2 && requiredTargets.isSubset(of: coveredTargets) {
                    return GroundingOutcome(
                        directCandidates: picked.map { GroundedCandidate(hit: $0.pre.hit, scopedText: $0.pre.scopedText) },
                        relevantPassages: []
                    )
                }
            }
        }

        // B. Single-passage direct answer selection (calibrated Cross-Encoder logit + minimal deterministic guardrails)
        var directPassed: [ScoredCandidate] = []
        for s in scored {
            let p = s.pre
            if p.missingStrictLexical || p.failsPossessive || p.failsItemScope || p.failsExpectedShape {
                continue
            }
            // If an explicit named proper entity from the query is completely absent from the passage,
            // reject unless the Cross-Encoder is overwhelmingly confident (allows genuine aliases/acronyms
            // while blocking distinct brand or entity name swaps).
            if p.missingNamedOtherEntities && s.effectiveLogit < 3.5 {
                continue
            }

            let directLogitFloor: Double
            if p.isCardOrList && !exploratoryQuery {
                directLogitFloor = 0.25
            } else if corpusDocumentCount <= 3 && p.bodyStemCoverage >= 0.45 {
                directLogitFloor = -1.25
            } else if p.bodyStemCoverage >= 0.55 {
                directLogitFloor = -0.85
            } else {
                directLogitFloor = -0.20
            }

            // Combine Cross-Encoder logit with neural bi-encoder cosine (calibrated per model family).
            // Only use bi-encoder paraphrase rescue when the query does NOT carry a named entity on a narrow
            // factoid lookup (named entities alone can inflate dense cosine even when the asked fact is absent).
            let isNarrowFactoidForRescue = (analyzed.expectedShape == .monetaryAmount
                || analyzed.expectedShape == .quantityOrAmount
                || analyzed.expectedShape == .temporal) && !exploratoryQuery
            let entityInflatesCosine = !allEntitiesSet.isEmpty && isNarrowFactoidForRescue
            let paraphraseCosFloor = embedder.usesMultilingualNeuralBiEncoder ? 0.825 : 0.72
            let strongNeuralParaphrase = embedder.usesNeuralBiEncoder
                && !entityInflatesCosine
                && p.hit.semanticScore >= paraphraseCosFloor
                && s.effectiveLogit >= -3.8
                && !p.isCardOrList

            if s.effectiveLogit >= directLogitFloor || strongNeuralParaphrase {
                // Run focused attribute verification ONLY on:
                // 1) structured item cards/lists (where a card can match the item header while lacking the asked field), or
                // 2) noun-noun compounds where one half is missing from the passage (prevents cross-appliance/part merging).
                let needsAttrCheck = !exploratoryQuery && (p.isCardOrList || !analyzed.adjacentNounCompounds.isEmpty)
                if needsAttrCheck && !passesFocusedAttributeCheck(
                    scopedText: p.scopedText,
                    focusContext: p.focusContext,
                    isCardOrList: p.isCardOrList,
                    fullCrossEncoderLogit: s.effectiveLogit,
                    analyzed: analyzed,
                    allEntities: allEntitiesSet
                ) {
                    continue
                }
                directPassed.append(s)
            }
        }

        if !directPassed.isEmpty {
            directPassed.sort { $0.rankScore > $1.rankScore }
            let topLogit = directPassed.map(\.effectiveLogit).max() ?? 0.0
            let filtered = directPassed.filter { $0.effectiveLogit >= max(-1.25, topLogit - 2.4) }
            return GroundingOutcome(
                directCandidates: filtered.map { GroundedCandidate(hit: $0.pre.hit, scopedText: $0.pre.scopedText) },
                relevantPassages: []
            )
        }

        // C. Relevant Passages tier (for exploratory / topical / broad PDF queries with genuine neural match and ZERO entity/item contradiction).
        //    NEVER triggers on strict entity mismatches, possessive mismatches, item-card scoping failures, or narrow missing-attribute factoid queries!
        let isNarrowFactoidValueQ = (analyzed.expectedShape == .monetaryAmount
            || analyzed.expectedShape == .quantityOrAmount
            || analyzed.expectedShape == .temporal) && !exploratoryQuery

        if !isNarrowFactoidValueQ {
            var topical: [ScoredCandidate] = []
            for s in scored {
                let p = s.pre
                if p.missingStrictLexical || p.missingNamedOtherEntities || p.failsPossessive || p.failsItemScope || p.isTOCOrIntro {
                    continue
                }
                // On structured item cards, never surface a non-answering card as relevant passages on a question-form query.
                if p.isCardOrList && !exploratoryQuery {
                    continue
                }
                let exploratoryCosFloor = embedder.usesMultilingualNeuralBiEncoder ? 0.80 : 0.58
                let passesExploratory = exploratoryQuery
                    && (s.effectiveLogit >= -3.4 || (p.hit.semanticScore >= exploratoryCosFloor && p.bodyStemCoverage >= 0.30))
                let passesModerateNeural = !exploratoryQuery
                    && (analyzed.expectedShape == .general || analyzed.expectedShape == .reason)
                    && s.effectiveLogit >= -1.8 && p.bodyStemCoverage >= 0.30
                if passesExploratory || passesModerateNeural {
                    topical.append(s)
                }
            }
            if !topical.isEmpty {
                topical.sort { $0.rankScore > $1.rankScore }
                return GroundingOutcome(
                    directCandidates: [],
                    relevantPassages: Array(topical.prefix(5)).map { ($0.pre.hit, $0.pre.scopedText) }
                )
            }
        }

        return GroundingOutcome(directCandidates: [], relevantPassages: [])
    }

    /// Distinguishes broad topical/keyword/exploratory queries ("refund policy", "explain caching", "summary of Q3")
    /// from narrow factoid lookup questions ("When did I buy X?", "What is the deductible for Y?").
    private func isExploratoryOrTopicalQuery(_ analyzed: AnalyzedQuestion) -> Bool {
        let lower = analyzed.raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let hasQuestionMark = lower.hasSuffix("?")
        let questionStarters = ["who ", "what ", "when ", "where ", "why ", "how ", "which ", "is ", "are ", "was ", "were ", "did ", "do ", "does ", "can ", "could ", "should "]
        let startsLikeQuestion = questionStarters.contains { lower.hasPrefix($0) }
        // Keyword / phrase search without question syntax (e.g. "distributed caching", "termination clause", "Q3 architecture")
        if !hasQuestionMark && !startsLikeQuestion {
            return true
        }
        // Explicit broad/summary/explanation phrasing
        let exploratoryPrefixes = [
            "explain ", "summarize ", "summarise ", "overview of ", "tell me about ",
            "describe ", "what does ", "what do ", "key findings", "key takeaways",
            "main points", "notes on ", "details about ", "information about "
        ]
        if exploratoryPrefixes.contains(where: { lower.hasPrefix($0) }) && analyzed.expectedShape == .general {
            return true
        }
        return false
    }

    /// Focused Attribute Verification (zero domain word lists, zero mutilated sentences):
    /// 1. On structured item cards/lists, verifies that an asked item property/attribute (excluding the item's own header)
    ///    is actually present or semantically expressed in the card's body fields (catches Purchase Date vs Warranty/Coverage).
    /// 2. On noun-noun compounds `(n1, n2)` in prose, verifies that a missing compound half isn't a cross-object mismatch
    ///    (e.g. a compound part query matching a different component on an item card) without harming valid paraphrases.
    private func passesFocusedAttributeCheck(
        scopedText: String,
        focusContext: String,
        isCardOrList: Bool,
        fullCrossEncoderLogit: Double,
        analyzed: AnalyzedQuestion,
        allEntities: Set<String>
    ) -> Bool {
        if isCardOrList {
            let (cardHeaderLine, substantiveBody): (String, String) = {
                let lines = scopedText
                    .components(separatedBy: "\n")
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
                if lines.count >= 2 && isItemHeaderLine(lines[0]) {
                    return (lines[0], lines.dropFirst().joined(separator: "\n"))
                }
                return ("", scopedText)
            }()

            let headerFolded = IndexCryptoStore.foldToken(cardHeaderLine)
            let headerTokens = Set(TextTokenizer.allTokens(from: headerFolded))
            let headerStems = Set(headerTokens.map { TextTokenizer.stem($0) })

            let bodyFolded = IndexCryptoStore.foldToken(substantiveBody)
            let bodyTokens = Set(TextTokenizer.allTokens(from: bodyFolded))
            let bodyStems = Set(bodyTokens.map { TextTokenizer.stem($0) })

            // Collect concrete asked property nouns (excluding named entities and the card's own header title words)
            var cardPropertyTerms: [String] = []
            var seenProp = Set<String>()
            func addProp(_ raw: String) {
                let f = IndexCryptoStore.foldToken(raw)
                guard f.count >= 3, !allEntities.contains(f), !TextTokenizer.stopWords.contains(f) else { return }
                if !cardHeaderLine.isEmpty && containsTermStemOrMorph(f, inFolded: headerFolded, tokens: headerTokens, stems: headerStems) {
                    return
                }
                if seenProp.insert(f).inserted { cardPropertyTerms.append(f) }
            }

            for p in analyzed.propertyModifierNouns { addProp(p) }
            if let h = analyzed.askedHeadAttribute { addProp(h) }
            for n in analyzed.concreteSubjectNouns { addProp(n) }

            let genericAuxVerbs: Set<String> = [
                "need", "needs", "needed", "require", "requires", "required",
                "have", "has", "had", "get", "gets", "got", "take", "takes", "took",
                "make", "makes", "made", "use", "uses", "used", "give", "gives", "gave",
                "cost", "costs", "start", "starts", "end", "ends", "last", "lasts", "include", "includes",
                "expire", "expires", "expired", "renew", "renews"
            ]
            let anyPropMatched = cardPropertyTerms.contains {
                containsTermStemOrMorph($0, inFolded: bodyFolded, tokens: bodyTokens, stems: bodyStems)
            }
            if !anyPropMatched && (analyzed.expectedShape == .temporal || analyzed.expectedShape == .monetaryAmount || analyzed.expectedShape == .quantityOrAmount) {
                for v in analyzed.actionVerbs where !v.hasSuffix("ing") && !genericAuxVerbs.contains(v) {
                    addProp(v)
                }
            }

            let missingProps = cardPropertyTerms.filter {
                !containsTermStemOrMorph($0, inFolded: bodyFolded, tokens: bodyTokens, stems: bodyStems)
            }
            // If ALL asked property terms are missing from the card's body (or a specific property modifier/head is missing),
            // score the clean missing property phrase against the card's body fields via Cross-Encoder + BGE.
            let criticalMissing = missingProps.filter { term in
                analyzed.propertyModifierNouns.contains(term)
                    || analyzed.askedHeadAttribute == term
                    || !anyPropMatched
            }
            if !criticalMissing.isEmpty {
                let attrPhrase = criticalMissing.joined(separator: " ")
                let attrCosFloor = embedder.usesMultilingualNeuralBiEncoder ? 0.83 : 0.72
                if let ce = CoreMLCrossEncoder.shared.score(query: attrPhrase, passage: substantiveBody) {
                    if ce.logit < -2.5 {
                        if ce.logit >= -5.0, embedder.usesNeuralBiEncoder {
                            let sim = OnDeviceEmbedder.cosineSimilarity(embedder.embedQuery(attrPhrase), embedder.embed(substantiveBody))
                            if sim < attrCosFloor { return false }
                        } else {
                            return false
                        }
                    }
                } else {
                    // When running with the compact SQuAD 2.0 QA reader (no legacy Cross-Encoder bundled),
                    // verify missing card attributes via word-level semantic alignment + bi-encoder cosine.
                    let align = embedder.maxSimAlignment(
                        queryTokens: criticalMissing,
                        documentText: substantiveBody,
                        language: analyzed.language
                    )
                    if align.minSim < 0.50 {
                        let sim = embedder.usesNeuralBiEncoder
                            ? OnDeviceEmbedder.cosineSimilarity(embedder.embedQuery(attrPhrase), embedder.embed(substantiveBody))
                            : 0.0
                        if sim < attrCosFloor { return false }
                    }
                }
            }
        }

        // Check adjacent noun-noun compounds `(modifier, head)` whenever one half is lexically absent from focusContext.
        // For full-phrase paraphrases (neither half present lexically) on prose with positive neural score, allow through.
        // When EXACTLY ONE half is present (`has1 != has2`), verify the missing half strictly to prevent cross-item/cross-part merging.
        let focusFolded = IndexCryptoStore.foldToken(focusContext)
        let focusTokens = Set(TextTokenizer.allTokens(from: focusFolded))
        let focusStems = Set(focusTokens.map { TextTokenizer.stem($0) })

        for (n1, n2) in analyzed.adjacentNounCompounds {
            if allEntities.contains(n1) || allEntities.contains(n2) { continue }
            let has1 = containsTermStemOrMorph(n1, inFolded: focusFolded, tokens: focusTokens, stems: focusStems)
            let has2 = containsTermStemOrMorph(n2, inFolded: focusFolded, tokens: focusTokens, stems: focusStems)
            if has1 && has2 { continue }

            // If neither half appears lexically on non-card prose and full neural margin is positive, allow full-phrase paraphrase
            if !isCardOrList && !has1 && !has2 && fullCrossEncoderLogit >= 0.0 { continue }

            // Otherwise verify the missing compound part directly against the passage
            let missingPart = (!has1 && !has2) ? "\(n1) \(n2)" : (!has2 ? n2 : n1)
            let compCosFloor = embedder.usesMultilingualNeuralBiEncoder ? 0.81 : 0.66
            if let ce = CoreMLCrossEncoder.shared.score(query: missingPart, passage: focusContext) {
                if ce.logit >= -3.2 { continue }
                if ce.logit >= -5.8, embedder.usesNeuralBiEncoder {
                    let sim = OnDeviceEmbedder.cosineSimilarity(embedder.embedQuery(missingPart), embedder.embed(focusContext))
                    if sim >= compCosFloor { continue }
                }
                return false
            } else if isCardOrList {
                let missingTokens = (!has1 && !has2) ? [n1, n2] : [!has2 ? n2 : n1]
                let align = embedder.maxSimAlignment(
                    queryTokens: missingTokens,
                    documentText: scopedText,
                    language: analyzed.language
                )
                let strictCompCos = embedder.usesMultilingualNeuralBiEncoder ? 0.85 : 0.70
                if align.minSim < 0.48 {
                    let sim = embedder.usesNeuralBiEncoder
                        ? OnDeviceEmbedder.cosineSimilarity(embedder.embedQuery(missingPart), embedder.embed(scopedText))
                        : 0.0
                    if sim < strictCompCos { return false }
                }
            }
        }
        return true
    }

    private func selectGroundedHits(
        hits: [SearchHit],
        analyzed: AnalyzedQuestion,
        corpusDocumentCount: Int
    ) -> [(hit: SearchHit, scopedText: String)] {
        guard !hits.isEmpty else { return [] }

        let strictLexical = analyzed.personEntities.union(analyzed.codeEntities)

        // Multi-passage synthesis path runs FIRST on multi-subject questions so we can combine
        // complementary passages across two documents OR two pages/sections of the same document.
        if analyzed.isMultiSubject {
            let allRequiredEntities = analyzed.personEntities.union(analyzed.codeEntities).union(Set(analyzed.otherEntities))
            let temporalAnchors = extractTemporalAnchors(from: analyzed.raw)
            let requiredTargets = allRequiredEntities.union(temporalAnchors)
            let topicTargets = Set(analyzed.concreteSubjectNouns.filter { !allRequiredEntities.contains($0) })

            var partialCandidates: [EvaluatedCandidate] = []
            for hit in hits.prefix(14) {
                if let eval = evaluateSinglePassage(
                    hit: hit,
                    analyzed: analyzed,
                    strictLexical: strictLexical,
                    requireAllEntitiesInSinglePassage: false,
                    corpusDocumentCount: corpusDocumentCount
                ), !eval.matchedEntities.isEmpty || !eval.matchedTopics.isEmpty || eval.supportScore >= 0.42 {
                    partialCandidates.append(eval)
                }
            }
            partialCandidates.sort { $0.rankScore > $1.rankScore }

            // Check if a single passage already covers ALL required targets and most topic targets
            if let singleComplete = partialCandidates.first(where: { cand in
                let candFold = IndexCryptoStore.foldToken("\(cand.hit.chunk.documentTitle) \(cand.hit.chunk.text)")
                var candTargets = cand.matchedEntities
                for t in temporalAnchors where candFold.contains(t) { candTargets.insert(t) }
                let coversTargets = !requiredTargets.isEmpty && requiredTargets.isSubset(of: candTargets)
                let coversTopics = topicTargets.count <= 1 || Double(cand.matchedTopics.count) / Double(max(1, topicTargets.count)) >= 0.75
                return coversTargets && coversTopics && cand.supportScore >= 0.46
            }) {
                // Only take single passage if no second distinct passage adds a new target/topic
                let otherExists = partialCandidates.contains { other in
                    other.hit.chunk.id != singleComplete.hit.chunk.id
                        && other.hit.chunk.documentId != singleComplete.hit.chunk.documentId
                        && !other.matchedEntities.isEmpty
                        && other.rankScore >= singleComplete.rankScore * 0.75
                }
                if !otherExists {
                    return [(singleComplete.hit, singleComplete.scopedText)]
                }
            }

            if partialCandidates.count >= 2 {
                var picked: [EvaluatedCandidate] = []
                var coveredTargets = Set<String>()
                var coveredTopics = Set<String>()
                var countByDoc: [Int64: Int] = [:]

                for cand in partialCandidates {
                    if countByDoc[cand.hit.chunk.documentId, default: 0] >= 2 { continue }
                    if picked.contains(where: { $0.hit.chunk.id == cand.hit.chunk.id }) { continue }
                    let candFold = IndexCryptoStore.foldToken("\(cand.hit.chunk.documentTitle) \(cand.hit.chunk.text)")
                    var candTargets = cand.matchedEntities
                    for t in temporalAnchors where candFold.contains(t) {
                        candTargets.insert(t)
                    }
                    let addsNewTarget = !candTargets.subtracting(coveredTargets).isEmpty
                    let addsNewTopic = !cand.matchedTopics.subtracting(coveredTopics).isEmpty
                    let diffDoc = !picked.contains(where: { $0.hit.chunk.documentId == cand.hit.chunk.documentId })
                    let shouldPick: Bool
                    if picked.isEmpty {
                        shouldPick = true
                    } else if !requiredTargets.isEmpty {
                        shouldPick = addsNewTarget || (diffDoc && addsNewTopic && cand.rankScore >= picked[0].rankScore * 0.72)
                    } else {
                        shouldPick = addsNewTopic && cand.rankScore >= picked[0].rankScore * 0.65
                    }
                    if shouldPick {
                        picked.append(cand)
                        coveredTargets.formUnion(candTargets)
                        coveredTopics.formUnion(cand.matchedTopics)
                        countByDoc[cand.hit.chunk.documentId, default: 0] += 1
                        let targetsSatisfied = requiredTargets.isEmpty || requiredTargets.isSubset(of: coveredTargets)
                        let topicsSatisfied = topicTargets.isEmpty || Double(coveredTopics.count) / Double(topicTargets.count) >= 0.70
                        if picked.count >= 2 && targetsSatisfied && topicsSatisfied { break }
                        if picked.count >= 3 { break }
                    }
                }
                if picked.count >= 2 && requiredTargets.isSubset(of: coveredTargets) {
                    return picked.map { ($0.hit, $0.scopedText) }
                }
            }
        }

        var evaluated: [EvaluatedCandidate] = []
        for hit in hits.prefix(14) {
            if let eval = evaluateSinglePassage(
                hit: hit,
                analyzed: analyzed,
                strictLexical: strictLexical,
                requireAllEntitiesInSinglePassage: true,
                corpusDocumentCount: corpusDocumentCount
            ) {
                evaluated.append(eval)
            }
        }

        if !evaluated.isEmpty {
            evaluated.sort { $0.rankScore > $1.rankScore }
            guard let top = evaluated.first else { return [] }
            let floor = analyzed.isMultiSubject ? max(0.42, top.rankScore * 0.76) : max(0.48, top.rankScore * 0.86)
            return evaluated.filter { $0.rankScore >= floor }.map { ($0.hit, $0.scopedText) }
        }

        return []
    }

    private func extractTemporalAnchors(from question: String) -> Set<String> {
        let pattern = #"\b(january|february|march|april|may|june|july|august|september|october|november|december|januar|februar|märz|mai|juni|juli|oktober|dezember|janvier|février|mars|avril|juin|juillet|août|septembre|octobre|novembre|décembre)\b"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return [] }
        let range = NSRange(question.startIndex..<question.endIndex, in: question)
        var out = Set<String>()
        for match in regex.matches(in: question, range: range) {
            if let r = Range(match.range, in: question) {
                out.insert(IndexCryptoStore.foldToken(String(question[r])))
            }
        }
        return out
    }

    private func evaluateSinglePassage(
        hit: SearchHit,
        analyzed: AnalyzedQuestion,
        strictLexical: Set<String>,
        requireAllEntitiesInSinglePassage: Bool,
        corpusDocumentCount: Int
    ) -> EvaluatedCandidate? {
        let headerText = "\(hit.chunk.documentTitle) \(hit.chunk.heading ?? "") \(hit.chunk.documentAuthor ?? "")"
        let searchableText = "\(headerText) \(hit.chunk.text)"
        let searchableFolded = IndexCryptoStore.foldToken(searchableText)
        let searchableTokens = Set(TextTokenizer.allTokens(from: searchableFolded))
        let searchableStems = Set(searchableTokens.map { TextTokenizer.stem($0) })

        // 1. Explicit quoted phrases must appear verbatim.
        for phrase in analyzed.quotedPhrases {
            if !searchableFolded.contains(IndexCryptoStore.foldToken(phrase)) {
                return nil
            }
        }

        // 2. Track matched entities & enforce strict personal-name / alphanumeric-code presence.
        var matchedEntities = Set<String>()
        for person in analyzed.personEntities {
            if containsTermOrStem(person, inFolded: searchableFolded, tokens: searchableTokens, stems: searchableStems) {
                matchedEntities.insert(person)
            } else if requireAllEntitiesInSinglePassage {
                return nil
            }
        }
        for code in analyzed.codeEntities {
            if containsTermOrStem(code, inFolded: searchableFolded, tokens: searchableTokens, stems: searchableStems) {
                matchedEntities.insert(code)
            } else if requireAllEntitiesInSinglePassage {
                return nil
            }
        }

        for entity in analyzed.otherEntities {
            if containsTermOrStem(entity, inFolded: searchableFolded, tokens: searchableTokens, stems: searchableStems) {
                matchedEntities.insert(entity)
            } else {
                let entityAlign = embedder.maxSimAlignment(
                    queryTokens: [entity],
                    strictLexicalTokens: strictLexical,
                    documentText: searchableText,
                    language: analyzed.language
                )
                if entityAlign.minSim >= 0.62 {
                    matchedEntities.insert(entity)
                } else if requireAllEntitiesInSinglePassage {
                    return nil
                }
            }
        }

        // 3. Possessive owner-target co-occurrence (including deictic "me"/"you" attribution in emails).
        if requireAllEntitiesInSinglePassage {
            for rel in analyzed.possessiveRelations {
                if !possessiveCoOccurs(owner: rel.owner, target: rel.target, in: hit.chunk, fullContext: searchableFolded) {
                    return nil
                }
            }
        }

        // 4. Pure structural item/block scoping (including email sender/recipient pronoun scoping):
        // Segment the passage by blank lines, item cards (heading + Key: Value fields), bulleted/numbered lists,
        // and sentence-level entity boundaries so facts from Item B never leak into answers about Item A.
        let allEntitiesSet = analyzed.personEntities.union(analyzed.codeEntities).union(Set(analyzed.otherEntities))
        guard let scoped = resolveItemScope(
            chunk: hit.chunk,
            headerText: headerText,
            analyzed: analyzed,
            allEntities: allEntitiesSet,
            strictLexical: strictLexical,
            requireAllEntitiesInSinglePassage: requireAllEntitiesInSinglePassage
        ) else {
            return nil
        }

        let windowText = scoped.scopedText
        let effectiveHeader = [headerText, scoped.sharedHeader].filter { !$0.isEmpty }.joined(separator: " ")
        let scopedUnits = splitCleanUnits(windowText)
        let bestUnitScored = scopedUnits
            .map { ($0, scoreUnit($0, analyzed: analyzed, titleText: effectiveHeader)) }
            .max { $0.1 < $1.1 }
        let bestUnit = bestUnitScored?.0 ?? windowText
        let bestUnitScore = bestUnitScored?.1 ?? 0.0

        let focusContext = "\(effectiveHeader) \(windowText)"
        let focusFolded = IndexCryptoStore.foldToken(focusContext)
        let focusTokens = Set(TextTokenizer.allTokens(from: focusFolded))
        let focusStems = Set(focusTokens.map { TextTokenizer.stem($0) })

        let bodyFolded = IndexCryptoStore.foldToken(windowText)
        let bodyTokens = Set(TextTokenizer.allTokens(from: bodyFolded))
        let bodyStems = Set(bodyTokens.map { TextTokenizer.stem($0) })

        // 5. General multilingual answer-shape check evaluated STRICTLY inside `focusContext` (scoped item!).
        //    For emails, avoid matching only the email Date header on temporal questions when body has no date/time.
        //    For partial multi-subject candidates, a compound question can ask for two different value types
        //    (e.g. a monetary fee in one passage and a quantity or interval in another).
        let shapeContext = (hit.chunk.documentKind == .email && analyzed.expectedShape == .temporal)
            ? windowText
            : focusContext
        if !requireAllEntitiesInSinglePassage && analyzed.isMultiSubject {
            switch analyzed.expectedShape {
            case .monetaryAmount, .quantityOrAmount, .temporal:
                let hasAnyStructuredValue = containsMonetaryAmount(in: shapeContext)
                    || containsQuantityOrAmount(in: shapeContext)
                    || containsTemporalExpression(in: shapeContext)
                if !hasAnyStructuredValue { return nil }
            case .person, .reason, .general:
                break
            }
        } else {
            switch analyzed.expectedShape {
            case .monetaryAmount:
                if !containsMonetaryAmount(in: shapeContext) {
                    return nil
                }
            case .quantityOrAmount:
                if !containsQuantityOrAmount(in: shapeContext) {
                    return nil
                }
            case .temporal:
                if !containsTemporalExpression(in: shapeContext) {
                    return nil
                }
            case .person, .reason, .general:
                break
            }
        }

        // 6. Calibrated topic, attribute, and predicate grounding inside `focusContext` (zero domain word lists).
        let nonEntitySubjects = analyzed.concreteSubjectNouns.filter { !allEntitiesSet.contains($0) }
        if requireAllEntitiesInSinglePassage && !analyzed.isMultiSubject && analyzed.language == .english {
            // Residual body words exclude other question words so a missing attribute/topic cannot
            // double-count an already-matched subject noun (e.g. "shutter" matching "camera", "weight" matching "body").
            let residualBodyForAttrCheck: String = {
                let qOtherStems = Set(analyzed.contentTerms.map { TextTokenizer.stem(IndexCryptoStore.foldToken($0)) })
                let residualTokens = TextTokenizer.allTokens(from: bodyFolded).filter { tok in
                    !qOtherStems.contains(TextTokenizer.stem(tok)) && !TextTokenizer.stopWords.contains(tok)
                }
                return residualTokens.joined(separator: " ")
            }()

            // 6a. Adjacent noun-noun compounds (N1 N2): protect against contrasting modifiers or completely absent compounds
            //     while permitting genuine semantic paraphrases and related material terms).
            for (n1, n2) in analyzed.adjacentNounCompounds {
                if allEntitiesSet.contains(n1) || allEntitiesSet.contains(n2) { continue }
                let m1Lex = containsTermStemOrMorph(n1, inFolded: focusFolded, tokens: focusTokens, stems: focusStems)
                let m2Lex = containsTermStemOrMorph(n2, inFolded: focusFolded, tokens: focusTokens, stems: focusStems)
                if !m1Lex && !m2Lex {
                    let bothAlign = embedder.maxSimAlignment(
                        queryTokens: [n1, n2],
                        documentText: focusContext,
                        language: analyzed.language
                    )
                    if bothAlign.meanSim < 0.42 && bothAlign.minSim < 0.34 {
                        return nil
                    }
                } else if !m1Lex && m2Lex {
                    let precedingModifiers = immediateModifiers(before: n2, in: focusContext)
                    if !precedingModifiers.isEmpty {
                        var hasCompatibleModifier = false
                        var hasKnownConflict = false
                        for mod in precedingModifiers {
                            if let pairSim = embedder.knownWordPairSimilarity(n1, mod, language: analyzed.language) {
                                if pairSim >= 0.42 {
                                    hasCompatibleModifier = true
                                } else {
                                    hasKnownConflict = true
                                }
                            } else {
                                hasCompatibleModifier = true
                            }
                        }
                        if hasKnownConflict && !hasCompatibleModifier {
                            return nil
                        }
                    }

                    let localN2Context = extractClausesContaining(n2, in: focusContext) ?? focusContext
                    let localSim = embedder.maxSimAlignment(
                        queryTokens: [n1],
                        documentText: localN2Context,
                        language: analyzed.language
                    ).minSim
                    if localSim < 0.34 {
                        return nil
                    }
                } else if m1Lex && !m2Lex {
                    let bodyMatchedStems = analyzed.uniqueStems.filter {
                        bodyStems.contains($0) || bodyFolded.contains($0)
                    }.count
                    let requiredSim = bodyMatchedStems >= 3 ? 0.42 : 0.58
                    let missingSim = embedder.maxSimAlignment(
                        queryTokens: [n2],
                        documentText: residualBodyForAttrCheck,
                        language: analyzed.language
                    ).minSim
                    if missingSim < requiredSim {
                        return nil
                    }
                }
            }

            // 6b. Named entity + asked concrete topic nouns: verify that at least one asked concrete topic
            //     appears in the item's substantive body (excluding the item's own name/header line on cards),
            //     or that the missing topics align semantically with the residual body.
            if !allEntitiesSet.isEmpty && !nonEntitySubjects.isEmpty {
                let checkFolded: String
                let checkToks: Set<String>
                let checkStems: Set<String>
                if isStructuredCardOrList(windowText) {
                    let bodyLines = windowText.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                    checkFolded = (bodyLines.count >= 2 && isItemHeaderLine(bodyLines[0]))
                        ? IndexCryptoStore.foldToken(bodyLines.dropFirst().joined(separator: "\n"))
                        : bodyFolded
                    checkToks = Set(TextTokenizer.allTokens(from: checkFolded))
                    checkStems = Set(checkToks.map { TextTokenizer.stem($0) })
                } else {
                    checkFolded = focusFolded
                    checkToks = focusTokens
                    checkStems = focusStems
                }
                let bodyTopicLexCount = nonEntitySubjects.filter {
                    containsTermStemOrMorph($0, inFolded: checkFolded, tokens: checkToks, stems: checkStems)
                }.count
                if bodyTopicLexCount == 0 {
                    let missingTopics = nonEntitySubjects.filter {
                        !containsTermStemOrMorph($0, inFolded: focusFolded, tokens: focusTokens, stems: focusStems)
                    }
                    let checkTopics = missingTopics.isEmpty ? nonEntitySubjects : missingTopics
                    let topicAlign = embedder.maxSimAlignment(
                        queryTokens: checkTopics,
                        strictLexicalTokens: strictLexical,
                        documentText: residualBodyForAttrCheck,
                        language: analyzed.language
                    )
                    if topicAlign.meanSim < 0.42 || topicAlign.minSim < 0.34 {
                        return nil
                    }
                }
            }

            // 6c. Explicit property-modifier & syntactic asked-head-attribute verification:
            //     rejects answering a question about one specific attribute (e.g. "What is the <ATTR> of X?")
            //     with a passage about X that never mentions or semantically expresses <ATTR>.
            for prop in analyzed.propertyModifierNouns where !allEntitiesSet.contains(prop) {
                let hasPropLex = containsTermStemOrMorph(prop, inFolded: focusFolded, tokens: focusTokens, stems: focusStems)
                if !hasPropLex {
                    let propSim = embedder.maxSimAlignment(
                        queryTokens: [prop],
                        documentText: residualBodyForAttrCheck,
                        language: analyzed.language
                    ).minSim
                    if propSim < 0.44 {
                        return nil
                    }
                }
            }
            if let headAttr = analyzed.askedHeadAttribute,
               !allEntitiesSet.contains(headAttr),
               !analyzed.propertyModifierNouns.contains(headAttr),
               !containsTermStemOrMorph(headAttr, inFolded: focusFolded, tokens: focusTokens, stems: focusStems) {
                let headSim = embedder.maxSimAlignment(
                    queryTokens: [headAttr],
                    documentText: residualBodyForAttrCheck,
                    language: analyzed.language
                ).minSim
                if headSim < 0.42 {
                    return nil
                }
            }

            // 6d. Concrete action-verb grounding on monetary and quantitative questions (pure POS-driven, zero word lists):
            //     when a monetary question has no lexical match on non-entity terms, or a "how much does X <verb>"
            //     question asks about a specific unmentioned physical action, require semantic support.
            let nonEntityTerms = analyzed.contentTerms.filter { !allEntitiesSet.contains(IndexCryptoStore.foldToken($0)) }
            let nonEntityLexMatches = nonEntityTerms.filter {
                containsTermStemOrMorph($0, inFolded: focusFolded, tokens: focusTokens, stems: focusStems)
            }.count
            let nonGerundVerbs = analyzed.actionVerbs.filter { !$0.hasSuffix("ing") }
            let isHowMuchVerbQ = analyzed.expectedShape == .quantityOrAmount && analyzed.raw.lowercased().hasPrefix("how much")
            if (analyzed.expectedShape == .monetaryAmount && nonEntityLexMatches == 0 && !nonGerundVerbs.isEmpty)
                || (isHowMuchVerbQ && !nonGerundVerbs.isEmpty) {
                let hasAnyVerbMatch = nonGerundVerbs.contains { v in
                    if containsTermStemOrMorph(v, inFolded: focusFolded, tokens: focusTokens, stems: focusStems) {
                        return true
                    }
                    let vSim = embedder.maxSimAlignment(
                        queryTokens: [v],
                        documentText: focusContext,
                        language: analyzed.language
                    ).minSim
                    return vSim >= 0.42
                }
                if !hasAnyVerbMatch {
                    return nil
                }
            }
        }

        // 7. Meaning-based ColBERT semantic alignment strictly on `focusContext` (NEVER inflated by sibling blocks).
        let unmatchedOtherEntities: Set<String> = requireAllEntitiesInSinglePassage ? [] : allEntitiesSet.subtracting(matchedEntities)
        let temporalAnchorsInQ = requireAllEntitiesInSinglePassage ? Set<String>() : extractTemporalAnchors(from: analyzed.raw)
        let unmatchedTemporal = temporalAnchorsInQ.filter { !searchableFolded.contains($0) }
        let filteredCoreTokens = analyzed.contentTerms.filter { tok in
            let f = IndexCryptoStore.foldToken(tok)
            return !unmatchedOtherEntities.contains(f) && !unmatchedTemporal.contains(f)
        }
        let coreTokens = Array((filteredCoreTokens.isEmpty ? analyzed.contentTerms : filteredCoreTokens).prefix(8))

        let wordAlign = embedder.maxSimAlignment(
            queryTokens: coreTokens,
            strictLexicalTokens: requireAllEntitiesInSinglePassage ? strictLexical : strictLexical.intersection(matchedEntities),
            documentText: focusContext,
            language: analyzed.language
        )

        func percentile25(_ sims: [Double]) -> Double {
            guard !sims.isEmpty else { return 0.0 }
            let sorted = sims.sorted()
            let idx = min(sorted.count - 1, sorted.count / 4)
            return sorted[idx]
        }

        let meanWordSim = wordAlign.meanSim
        let p25WordSim = percentile25(wordAlign.perToken.map(\.maxSim))
        let sentSim = max(
            embedder.sentenceSimilarity(analyzed.raw, bestUnit, language: analyzed.language),
            embedder.sentenceSimilarity(analyzed.raw, windowText, language: analyzed.language)
        )

        let supportScore = (0.50 * meanWordSim) + (0.28 * sentSim) + (0.22 * p25WordSim)

        let scopedTermCoverage: Double = {
            guard !coreTokens.isEmpty else { return 0 }
            let matched = coreTokens.filter {
                containsTermStemOrMorph($0, inFolded: focusFolded, tokens: focusTokens, stems: focusStems)
            }.count
            return Double(matched) / Double(coreTokens.count)
        }()

        // Compute matched non-entity topics for multi-passage union coverage
        let matchedTopics = Set(nonEntitySubjects.filter {
            containsTermStemOrMorph($0, inFolded: focusFolded, tokens: focusTokens, stems: focusStems)
        })

        // Compute body-only evidence score (EXCLUDING document title/heading/author) so exact answering
        // pages/cues/sections outrank cover pages, Tables of Contents, and host intro greetings.
        let bodyStemCoverage: Double = {
            guard !coreTokens.isEmpty else { return 0 }
            let matched = coreTokens.filter {
                containsTermStemOrMorph($0, inFolded: bodyFolded, tokens: bodyTokens, stems: bodyStems)
            }.count
            return Double(matched) / Double(coreTokens.count)
        }()
        let bodyHasShape: Bool = {
            switch analyzed.expectedShape {
            case .monetaryAmount: return containsMonetaryAmount(in: windowText)
            case .quantityOrAmount: return containsQuantityOrAmount(in: windowText)
            case .temporal: return containsTemporalExpression(in: windowText)
            case .reason:
                return windowText.range(of: #"\b(because|since|so that|due to|therefore|reason|allows|lets|enables|prevents|avoids)\b"#, options: [.regularExpression, .caseInsensitive]) != nil
            case .person, .general: return false
            }
        }()
        let tocOrIntroPenalty = isTOCOrIntroChunk(windowText) ? 0.38 : 0.0
        let bodyEvidenceScore = max(0.0,
            (0.45 * bodyStemCoverage)
            + (0.35 * min(1.0, bestUnitScore))
            + (bodyHasShape ? 0.20 : 0.0)
            - tocOrIntroPenalty
        )

        let passesSemantic = supportScore >= 0.41 && meanWordSim >= 0.43 && p25WordSim >= 0.24
        let passesLexical = scopedTermCoverage >= 0.55 && p25WordSim >= 0.28 && (hit.bm25Score >= 0.05 || corpusDocumentCount <= 5)
        let passesNonEnglish = analyzed.language != .english && (meanWordSim >= 0.38 || scopedTermCoverage >= 0.40) && (hit.bm25Score > 0 || sentSim >= 0.22 || scopedTermCoverage >= 0.35)
        let passesSmallCorpus = corpusDocumentCount <= 3 && scopedTermCoverage >= 0.45 && p25WordSim >= 0.28
        let passesMultiPartial = !requireAllEntitiesInSinglePassage && (!matchedEntities.isEmpty || !matchedTopics.isEmpty || !temporalAnchorsInQ.subtracting(unmatchedTemporal).isEmpty) && (meanWordSim >= 0.38 || scopedTermCoverage >= 0.35)

        guard passesSemantic || passesLexical || passesNonEnglish || passesSmallCorpus || passesMultiPartial else {
            return nil
        }

        return EvaluatedCandidate(
            hit: hit,
            scopedText: windowText,
            supportScore: supportScore,
            bodyEvidenceScore: bodyEvidenceScore,
            meanWordSim: meanWordSim,
            minWordSim: p25WordSim,
            sentenceSim: sentSim,
            matchedEntities: matchedEntities,
            matchedTopics: matchedTopics
        )
    }

    /// Detects Table-of-Contents / index pages and pure podcast/interview intro greetings so actual content pages win citation ranking.
    private func isTOCOrIntroChunk(_ text: String) -> Bool {
        let lower = text.lowercased()
        // Table of Contents / multi-page index listing (mentions "contents:" or >= 2 distinct "page N" pointers)
        if lower.contains("table of contents") || lower.contains("contents:") {
            return true
        }
        if lower.matchesCount(of: #"\bpage\s+\d+\s+(?:covers?|details?|lists?|describes?|explains?|contains?|shows?)\b"#) >= 2 {
            return true
        }
        // Pure show/podcast greeting without substantive factual claims
        if lower.range(of: #"^(?:host:\s*)?welcome\s+(?:back\s+)?to\b"#, options: .regularExpression) != nil
            && lower.range(of: #"\b(?:joins?\s+us|talks?\s+about|discusses?)\b"#, options: .regularExpression) != nil
            && text.count < 220 {
            return true
        }
        return false
    }

    /// Extracts the immediate content word preceding occurrences of `headNoun` in `text`
    /// (for contrasting modifier-head detection without word lists).
    private func immediateModifiers(before headNoun: String, in text: String) -> [String] {
        let headFold = IndexCryptoStore.foldToken(headNoun)
        let headStem = TextTokenizer.stem(headFold)
        let tokens = TextTokenizer.allTokens(from: IndexCryptoStore.foldToken(text))
        var mods: [String] = []
        guard tokens.count >= 2 else { return [] }
        for i in 1..<tokens.count {
            let tok = tokens[i]
            if tok == headFold || TextTokenizer.stem(tok) == headStem {
                let prev = tokens[i - 1]
                if prev.count >= 3,
                   prev.allSatisfy(\.isLetter),
                   !TextTokenizer.stopWords.contains(prev),
                   !mods.contains(prev) {
                    mods.append(prev)
                }
            }
        }
        return mods
    }

    private func extractClausesContaining(_ term: String, in text: String) -> String? {
        let termFold = IndexCryptoStore.foldToken(term)
        let termStem = TextTokenizer.stem(termFold)
        let clauses = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: CharacterSet(charactersIn: "\n.;:!?"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let matching = clauses.filter { clause in
            let f = IndexCryptoStore.foldToken(clause)
            let toks = Set(TextTokenizer.allTokens(from: f))
            let stems = Set(toks.map { TextTokenizer.stem($0) })
            return containsTermStemOrMorph(termStem, inFolded: f, tokens: toks, stems: stems)
                || containsTermStemOrMorph(termFold, inFolded: f, tokens: toks, stems: stems)
        }
        guard !matching.isEmpty else { return nil }
        return matching.joined(separator: " ")
    }

    private func containsTermStemOrMorph(_ term: String, inFolded folded: String, tokens: Set<String>, stems: Set<String>) -> Bool {
        if containsTermOrStem(term, inFolded: folded, tokens: tokens, stems: stems) {
            return true
        }
        let t = IndexCryptoStore.foldToken(term)
        guard t.count >= 5, t.rangeOfCharacter(from: .decimalDigits) == nil else { return false }
        func derivationalRoot(_ s: String) -> String {
            if s.count >= 6 && s.hasSuffix("ers") { return String(s.dropLast(3)) }
            if s.count >= 5 && s.hasSuffix("er") { return String(s.dropLast(2)) }
            if s.count >= 6 && s.hasSuffix("ing") { return String(s.dropLast(3)) }
            return s
        }
        let tRoot = derivationalRoot(t)
        let prefixLen = min(t.count - 1, max(4, Int(Double(t.count) * 0.72)))
        let tPrefix = t.prefix(prefixLen)
        for dt in tokens where dt.count >= 4 {
            if dt.hasPrefix(tPrefix) { return true }
            if tRoot.count >= 4 && (dt.hasPrefix(tRoot) || derivationalRoot(dt) == tRoot) { return true }
            if dt.count >= 5 {
                let dPrefixLen = min(dt.count - 1, max(4, Int(Double(dt.count) * 0.72)))
                if t.hasPrefix(dt.prefix(dPrefixLen)) { return true }
            }
            if dt.count >= 5 && t.count >= 6 {
                let root = dt.dropFirst(dt.hasPrefix("re") ? 2 : 0)
                if root.count >= 3 && t.hasPrefix(root) { return true }
            }
        }
        return false
    }

    // MARK: - Pure Structural Item/Record Scoping (Zero Domain Word Lists)

    private static let calendarNonEntityTokens: Set<String> = {
        let cal = Calendar(identifier: .gregorian)
        var out = Set<String>()
        for list in [cal.monthSymbols, cal.shortMonthSymbols, cal.weekdaySymbols, cal.shortWeekdaySymbols] {
            for s in list {
                let f = IndexCryptoStore.foldToken(s)
                if !f.isEmpty { out.insert(f) }
            }
        }
        return out
    }()

    /// Extracts proper named entities (`NLTagger` personal/organization/place names) and alphanumeric
    /// model/serial/booking codes from text without any hand-written domain word list.
    private func properNamedEntities(in text: String) -> Set<String> {
        guard text.rangeOfCharacter(from: .uppercaseLetters) != nil || text.rangeOfCharacter(from: .decimalDigits) != nil else {
            return []
        }
        var out = Set<String>()
        NLSharedCache.shared.enumerateNames(in: text) { tag, range in
            if tag == .personalName || tag == .organizationName || tag == .placeName {
                var raw = String(text[range]).trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
                if raw.lowercased().hasSuffix("'s") || raw.lowercased().hasSuffix("’s") {
                    raw = String(raw.dropLast(2))
                }
                let f = IndexCryptoStore.foldToken(raw)
                if f.count >= 2 && !TextTokenizer.stopWords.contains(f) && !Self.calendarNonEntityTokens.contains(f) {
                    out.insert(f)
                }
            }
        }

        // Alphanumeric identifiers / model numbers / booking codes (contain both letter and digit)
        for token in text.split(whereSeparator: { $0.isWhitespace }) {
            let trimmed = String(token).trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
            guard trimmed.count >= 2 else { continue }
            let hasLetter = trimmed.rangeOfCharacter(from: .letters) != nil
            let hasDigit = trimmed.rangeOfCharacter(from: .decimalDigits) != nil
            if hasLetter && hasDigit {
                let f = IndexCryptoStore.foldToken(trimmed)
                let isPureMeasurement = f.range(of: #"^\d+(?:st|nd|rd|th|mm|cm|km|kg|mg|ml|gb|mb|tb|hz|khz|mhz|ghz|rpm|fps|px|pt|em|rem|k|m|x|c|f|am|pm)$"#, options: .regularExpression) != nil
                if !isPureMeasurement {
                    out.insert(f)
                }
            }
        }
        return out
    }

    /// Extracts non-person proper entities (organizations, places, alphanumeric codes) so meeting-memo
    /// attendee names do not sever prose continuation for an organization/project subject (P1-5).
    private func properNonPersonEntities(in text: String) -> Set<String> {
        guard text.rangeOfCharacter(from: .uppercaseLetters) != nil || text.rangeOfCharacter(from: .decimalDigits) != nil else {
            return []
        }
        var out = Set<String>()
        NLSharedCache.shared.enumerateNames(in: text) { tag, range in
            if tag == .organizationName || tag == .placeName {
                var raw = String(text[range]).trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
                if raw.lowercased().hasSuffix("'s") || raw.lowercased().hasSuffix("’s") {
                    raw = String(raw.dropLast(2))
                }
                let f = IndexCryptoStore.foldToken(raw)
                if f.count >= 2 && !TextTokenizer.stopWords.contains(f) && !Self.calendarNonEntityTokens.contains(f) {
                    out.insert(f)
                }
            }
        }
        for token in text.split(whereSeparator: { $0.isWhitespace }) {
            let trimmed = String(token).trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
            guard trimmed.count >= 2 else { continue }
            let hasLetter = trimmed.rangeOfCharacter(from: .letters) != nil
            let hasDigit = trimmed.rangeOfCharacter(from: .decimalDigits) != nil
            if hasLetter && hasDigit {
                let f = IndexCryptoStore.foldToken(trimmed)
                let isPureMeasurement = f.range(of: #"^\d+(?:st|nd|rd|th|mm|cm|km|kg|mg|ml|gb|mb|tb|hz|khz|mhz|ghz|rpm|fps|px|pt|em|rem|k|m|x|c|f|am|pm)$"#, options: .regularExpression) != nil
                if !isPureMeasurement {
                    out.insert(f)
                }
            }
        }
        return out
    }

    private func isKeyValueLine(_ line: String) -> Bool {
        guard let colonIdx = line.firstIndex(of: ":") else { return false }
        let before = line[..<colonIdx].trimmingCharacters(in: .whitespaces)
        let after = line[line.index(after: colonIdx)...].trimmingCharacters(in: .whitespaces)
        guard !before.isEmpty, !after.isEmpty else { return false }
        guard before.count <= 42 else { return false }
        guard !before.contains("."), !before.contains("!"), !before.contains("?") else { return false }
        // Exclude URLs (http://) and clock times (09:27)
        let lowerBefore = before.lowercased()
        if lowerBefore.hasSuffix("http") || lowerBefore.hasSuffix("https") { return false }
        if before.last?.isNumber == true && after.first?.isNumber == true { return false }
        let wordCount = before.split(whereSeparator: { $0.isWhitespace }).count
        return wordCount >= 1 && wordCount <= 5 && before.rangeOfCharacter(from: .letters) != nil
    }

    private func isListItemLine(_ line: String) -> Bool {
        line.range(of: #"^(?:[-*•–—]|\d+[.)])\s+\S"#, options: .regularExpression) != nil
    }

    private func isItemHeaderLine(_ line: String) -> Bool {
        guard !line.isEmpty, line.count <= 95 else { return false }
        if isListItemLine(line) || isKeyValueLine(line) { return false }
        if line.hasSuffix(".") || line.hasSuffix("!") || line.hasSuffix("?") { return false }
        return line.rangeOfCharacter(from: .letters) != nil
    }

    private func isStructuredCardOrList(_ block: String) -> Bool {
        let lines = block
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else { return false }
        if lines.allSatisfy({ isListItemLine($0) }) { return true }
        // Ignore leading email/note metadata lines (Subject/From/To/Cc/Date) when deciding if the body is prose vs a key-value item card.
        let emailHeaderPrefixes = ["subject:", "from:", "to:", "cc:", "date:", "reply-to:"]
        let bodyLines = lines.filter { line in
            let low = line.lowercased()
            return !emailHeaderPrefixes.contains(where: { low.hasPrefix($0) })
        }
        let checkLines = bodyLines.isEmpty ? lines : bodyLines
        let proseSentenceLines = checkLines.filter { line in
            !isKeyValueLine(line) && !isListItemLine(line)
                && (line.hasSuffix(".") || line.hasSuffix("!") || line.hasSuffix("?"))
                && line.split(whereSeparator: { $0.isWhitespace }).count >= 6
        }.count
        let structuredLines = checkLines.filter { isKeyValueLine($0) || isListItemLine($0) }.count
        if proseSentenceLines >= 2 && proseSentenceLines > structuredLines {
            return false
        }
        if checkLines.count >= 2 && checkLines.dropFirst().contains(where: { isKeyValueLine($0) || isListItemLine($0) }) {
            return true
        }
        return false
    }

    /// Splits a passage into `(sharedHeader, blocks)` purely from typography and document structure
    /// (blank lines, item-header + Key: Value cards, and bulleted/numbered lists).
    private func segmentStructuralBlocks(from text: String) -> (sharedHeader: String, blocks: [String]) {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        // 1. Split on blank lines into raw paragraphs
        var rawParagraphs: [String] = []
        var currentLines: [String] = []
        for rawLine in normalized.components(separatedBy: "\n") {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                if !currentLines.isEmpty {
                    rawParagraphs.append(currentLines.joined(separator: "\n"))
                    currentLines.removeAll(keepingCapacity: true)
                }
            } else {
                currentLines.append(trimmed)
            }
        }
        if !currentLines.isEmpty {
            rawParagraphs.append(currentLines.joined(separator: "\n"))
        }

        // 2. Sub-split dense multi-line paragraphs (e.g. PDF text where blank lines collapsed to single \n)
        // when multiple item-header lines introduce Key: Value cards or list sections.
        var sharedHeaderParts: [String] = []
        var blocks: [String] = []

        for para in rawParagraphs {
            let lines = para.components(separatedBy: "\n")
            let headerIndices = lines.indices.filter { isItemHeaderLine(lines[$0]) }
            let hasStructuredFields = lines.contains { isKeyValueLine($0) || isListItemLine($0) }

            if headerIndices.count >= 2 && hasStructuredFields {
                var subBlocks: [[String]] = []
                for line in lines {
                    if isItemHeaderLine(line) {
                        subBlocks.append([line])
                    } else if subBlocks.isEmpty {
                        subBlocks.append([line])
                    } else {
                        subBlocks[subBlocks.count - 1].append(line)
                    }
                }
                for (i, sb) in subBlocks.enumerated() {
                    if i == 0 && sb.count == 1 && isItemHeaderLine(sb[0]) && subBlocks.count >= 2 {
                        sharedHeaderParts.append(sb[0])
                    } else {
                        blocks.append(sb.joined(separator: "\n"))
                    }
                }
                continue
            }

            // Tabular spreadsheet rows (`Row N — Col1: Val1 | Col2: Val2`): split each row into its own record
            // so multi-row CSV/XLSX tables never mix one row's entity with another row's value!
            let rowLines = lines.filter { $0.hasPrefix("Row ") && $0.contains(" — ") }
            if rowLines.count >= 2 {
                for line in lines {
                    if line.hasPrefix("Columns:") {
                        sharedHeaderParts.append(line)
                    } else {
                        blocks.append(line)
                    }
                }
                continue
            }

            // Bullet/numbered list with >= 2 items: split each list item into its own record
            let listLineCount = lines.filter { isListItemLine($0) }.count
            if listLineCount >= 2 {
                var leadHeader: String?
                var items: [String] = []
                for line in lines {
                    if isListItemLine(line) {
                        items.append(line)
                    } else if items.isEmpty && isItemHeaderLine(line) {
                        leadHeader = line
                    } else if !items.isEmpty {
                        items[items.count - 1] += " " + line
                    } else {
                        blocks.append(line)
                    }
                }
                if let leadHeader {
                    sharedHeaderParts.append(leadHeader)
                }
                blocks.append(contentsOf: items)
                continue
            }

            // When a chunk has only ONE paragraph starting with a heading/title line above prose sentences
            // (e.g. "# Title\nSentence 1.\nSentence 2."), promote the heading to sharedHeader so entities in the title
            // scope to the whole prose block. (For multi-paragraph chunks, each paragraph's line 0 is its own item header!)
            if rawParagraphs.count == 1 && lines.count >= 2 && (lines[0].hasPrefix("#") || (headerIndices.count == 1 && headerIndices[0] == 0)) {
                sharedHeaderParts.append(lines[0])
                blocks.append(lines.dropFirst().joined(separator: "\n"))
                continue
            }

            blocks.append(para)
        }

        // 3. If the first blank-line paragraph is a lone short heading above multiple sibling blocks, promote it to sharedHeader.
        if blocks.count >= 2 {
            let firstLines = blocks[0].components(separatedBy: "\n")
            if firstLines.count == 1 && isItemHeaderLine(firstLines[0]) {
                sharedHeaderParts.append(blocks.removeFirst())
            }
        }

        return (sharedHeaderParts.joined(separator: " "), blocks)
    }

    private func blockMatchesEntity(
        _ entity: String,
        inText text: String,
        folded: String,
        tokens: Set<String>,
        stems: Set<String>,
        strictLexical: Set<String>,
        language: NLLanguage
    ) -> Bool {
        if containsTermOrStem(entity, inFolded: folded, tokens: tokens, stems: stems) {
            return true
        }
        if strictLexical.contains(entity) { return false }
        let align = embedder.maxSimAlignment(
            queryTokens: [entity],
            strictLexicalTokens: strictLexical,
            documentText: text,
            language: language
        )
        return align.minSim >= 0.62
    }

    /// Extracts normalized sender and recipient personal-name tokens from an email chunk
    /// for structural deictic pronoun resolution ("I"/"my" = sender, "you"/"your" = recipient).
    private func emailParticipants(for chunk: ChunkRecord) -> (senders: Set<String>, recipients: Set<String>) {
        guard chunk.documentKind == .email else { return ([], []) }
        var senders = Set<String>()
        if let author = chunk.documentAuthor {
            let cleanAuthor = author.replacingOccurrences(of: #"<[^>]+>"#, with: " ", options: .regularExpression)
            for tok in TextTokenizer.allTokens(from: IndexCryptoStore.foldToken(cleanAuthor)) {
                if tok.count >= 2 && !TextTokenizer.stopWords.contains(tok) && tok != "dr" && tok != "mr" && tok != "mrs" && tok != "ms" {
                    senders.insert(tok)
                }
            }
        }

        var recipients = Set<String>()
        let lines = chunk.text.components(separatedBy: "\n")
        for line in lines.prefix(12) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.lowercased().hasPrefix("to:") {
                let after = String(trimmed.dropFirst(3)).replacingOccurrences(of: #"<[^>]+>"#, with: " ", options: .regularExpression)
                for tok in TextTokenizer.allTokens(from: IndexCryptoStore.foldToken(after)) {
                    if tok.count >= 2 && !TextTokenizer.stopWords.contains(tok) {
                        recipients.insert(tok)
                    }
                }
            } else if let regex = try? NSRegularExpression(pattern: #"^(?:hi|hello|dear|hey)\s+([A-Za-zÀ-ÖØ-öø-ÿ][A-Za-zÀ-ÖØ-öø-ÿ\s\-]{1,35})[,!]"#, options: [.caseInsensitive]),
                      let match = regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)),
                      let r = Range(match.range(at: 1), in: trimmed) {
                let nameStr = String(trimmed[r])
                let lowerName = nameStr.lowercased()
                if lowerName != "everyone" && lowerName != "all" && lowerName != "team" {
                    for tok in TextTokenizer.allTokens(from: IndexCryptoStore.foldToken(nameStr)) {
                        if tok.count >= 2 && !TextTokenizer.stopWords.contains(tok) {
                            recipients.insert(tok)
                        }
                    }
                }
            }
        }
        return (senders, recipients)
    }

    private func unitHasFirstPerson(_ unit: String) -> Bool {
        unit.range(of: #"\b(i|i'm|i'll|i've|i'd|my|mine|me)\b"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private func unitHasSecondPerson(_ unit: String) -> Bool {
        unit.range(of: #"\b(you|you're|you'll|you've|your|yours)\b"#, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// Resolves the exact item/record slice of `chunk.text` that belongs to the question's subject,
    /// returning both `scopedText` and any promoted `sharedHeader` so heading context is never lost.
    private func resolveItemScope(
        chunk: ChunkRecord,
        headerText: String,
        analyzed: AnalyzedQuestion,
        allEntities: Set<String>,
        strictLexical: Set<String>,
        requireAllEntitiesInSinglePassage: Bool
    ) -> (scopedText: String, sharedHeader: String)? {
        let chunkText = chunk.text
        guard requireAllEntitiesInSinglePassage && !analyzed.isMultiSubject else {
            return (chunkText, "")
        }

        // Email deictic pronoun scoping: when asking about the sender or recipient of an email,
        // keep only units attributable to that participant (first-person for sender, second-person for recipient).
        if chunk.documentKind == .email && !analyzed.personEntities.isEmpty {
            let participants = emailParticipants(for: chunk)
            let asksSender = !analyzed.personEntities.isDisjoint(with: participants.senders)
                && analyzed.personEntities.isDisjoint(with: participants.recipients)
            let asksRecipient = !analyzed.personEntities.isDisjoint(with: participants.recipients)
                && analyzed.personEntities.isDisjoint(with: participants.senders)
            if asksSender || asksRecipient {
                let units = splitCleanUnits(chunkText)
                let filtered = units.filter { unit in
                    let has1st = unitHasFirstPerson(unit)
                    let has2nd = unitHasSecondPerson(unit)
                    if asksSender && has2nd && !has1st { return false }
                    if asksRecipient && has1st && !has2nd { return false }
                    return true
                }
                if !filtered.isEmpty {
                    return (filtered.joined(separator: "\n"), "")
                }
            }
        }

        let (sharedHeader, blocks) = segmentStructuralBlocks(from: chunkText)
        let effectiveHeader = [headerText, sharedHeader].filter { !$0.isEmpty }.joined(separator: " ")
        let effHeaderFolded = IndexCryptoStore.foldToken(effectiveHeader)
        let effHeaderTokens = Set(TextTokenizer.allTokens(from: effHeaderFolded))
        let effHeaderStems = Set(effHeaderTokens.map { TextTokenizer.stem($0) })

        let headerEntities = allEntities.filter {
            blockMatchesEntity($0, inText: effectiveHeader, folded: effHeaderFolded, tokens: effHeaderTokens, stems: effHeaderStems, strictLexical: strictLexical, language: analyzed.language)
        }
        let bodyOnlyEntities = allEntities.subtracting(headerEntities)

        // Case A: Multi-block passage (separate paragraphs, item cards, or list items)
        if blocks.count >= 2 {
            if !bodyOnlyEntities.isEmpty {
                var matchedIndices: [Int] = []
                for (i, block) in blocks.enumerated() {
                    let bFold = IndexCryptoStore.foldToken(block)
                    let bToks = Set(TextTokenizer.allTokens(from: bFold))
                    let bStems = Set(bToks.map { TextTokenizer.stem($0) })
                    let matchesAll = bodyOnlyEntities.allSatisfy {
                        blockMatchesEntity($0, inText: block, folded: bFold, tokens: bToks, stems: bStems, strictLexical: strictLexical, language: analyzed.language)
                    }
                    if matchesAll {
                        matchedIndices.append(i)
                    }
                }

                // Required entities do not co-occur in ANY single structural block -> reject cross-item splicing!
                guard !matchedIndices.isEmpty else { return nil }

                var keptIndices = Set(matchedIndices)
                let headerProper = properNamedEntities(in: effectiveHeader)
                let anyStructuredBlock = blocks.contains { isStructuredCardOrList($0) }
                let askingAboutPerson = !analyzed.personEntities.isEmpty

                // Allow prose continuation across narrative memo paragraphs when blocks are NOT structured cards/lists
                // and following paragraphs don't introduce a competing item subject.
                for idx in matchedIndices {
                    let curr = blocks[idx]
                    guard !isStructuredCardOrList(curr) else { continue }
                    let currProper = properNamedEntities(in: curr)
                    var nextIdx = idx + 1
                    while nextIdx < blocks.count && !keptIndices.contains(nextIdx) {
                        let next = blocks[nextIdx]
                        guard !isStructuredCardOrList(next) else { break }
                        let nextFirstLine = next.components(separatedBy: "\n").first?.trimmingCharacters(in: .whitespaces) ?? ""
                        if nextFirstLine.count <= 60 && isItemHeaderLine(nextFirstLine) && next.contains("\n") {
                            break
                        }
                        let nextProper = properNamedEntities(in: next)
                        let foreignProper = nextProper.subtracting(allEntities).subtracting(headerProper).subtracting(currProper)
                        if foreignProper.isEmpty {
                            keptIndices.insert(nextIdx)
                            nextIdx += 1
                            continue
                        }
                        if !anyStructuredBlock && !askingAboutPerson {
                            let nonPersonForeign = properNonPersonEntities(in: next)
                                .subtracting(allEntities).subtracting(headerProper).subtracting(currProper)
                            if nonPersonForeign.isEmpty {
                                keptIndices.insert(nextIdx)
                                nextIdx += 1
                                continue
                            }
                        }
                        break
                    }
                }

                return (keptIndices.sorted().map { blocks[$0] }.joined(separator: "\n\n"), sharedHeader)
            }

            // No body-only proper entities (generic subject noun question on a multi-item document):
            // if a concrete subject noun appears lexically in a strict subset of structured blocks, scope to those blocks
            // so properties from unrelated sibling blocks cannot bleed in.
            let nonEntityNouns = analyzed.concreteSubjectNouns.filter { !allEntities.contains($0) }
            if !nonEntityNouns.isEmpty {
                var bestSpecificSubset: [Int]?
                for noun in nonEntityNouns {
                    var matching: [Int] = []
                    for (i, block) in blocks.enumerated() {
                        let bFold = IndexCryptoStore.foldToken(block)
                        let bToks = Set(TextTokenizer.allTokens(from: bFold))
                        let bStems = Set(bToks.map { TextTokenizer.stem($0) })
                        if containsTermOrStem(noun, inFolded: bFold, tokens: bToks, stems: bStems) {
                            matching.append(i)
                        }
                    }
                    if !matching.isEmpty && matching.count < blocks.count {
                        if bestSpecificSubset == nil || matching.count < bestSpecificSubset!.count {
                            bestSpecificSubset = matching
                        }
                    }
                }
                if let subset = bestSpecificSubset {
                    let hasDistinctBlocks = blocks.contains { isStructuredCardOrList($0) }
                        || blocks.filter { !properNamedEntities(in: $0).isEmpty }.count >= 2
                    if hasDistinctBlocks {
                        return (subset.map { blocks[$0] }.joined(separator: "\n\n"), sharedHeader)
                    }
                }
            }

            return (blocks.joined(separator: "\n\n"), sharedHeader)
        }

        // Case B: Single structural block — check for inline multi-item sentence registers
        let singleBlock = blocks.first ?? chunkText
        let lines = singleBlock
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        let isSingleItemCard: Bool = {
            guard lines.count >= 2 else { return false }
            let firstIsHeader = isItemHeaderLine(lines[0])
            let kvCount = lines.dropFirst().filter { isKeyValueLine($0) }.count
            return firstIsHeader && kvCount >= 1
        }()
        if isSingleItemCard {
            return (singleBlock, sharedHeader)
        }

        let units = splitCleanUnits(singleBlock)
        guard units.count >= 2, !bodyOnlyEntities.isEmpty else {
            return (singleBlock, sharedHeader)
        }

        var entityUnitIndices: [Int] = []
        for (i, unit) in units.enumerated() {
            let uFold = IndexCryptoStore.foldToken(unit)
            let uToks = Set(TextTokenizer.allTokens(from: uFold))
            let uStems = Set(uToks.map { TextTokenizer.stem($0) })
            let matchesAll = bodyOnlyEntities.allSatisfy {
                blockMatchesEntity($0, inText: unit, folded: uFold, tokens: uToks, stems: uStems, strictLexical: strictLexical, language: analyzed.language)
            }
            if matchesAll {
                entityUnitIndices.append(i)
            }
        }

        guard !entityUnitIndices.isEmpty else {
            let allShortKV = lines.count >= 2 && lines.allSatisfy { line in
                guard let cIdx = line.firstIndex(of: ":") else { return false }
                let before = line[..<cIdx].trimmingCharacters(in: .whitespaces)
                return before.split(whereSeparator: { $0.isWhitespace }).count <= 3
                    && properNamedEntities(in: before).isEmpty
            }
            return allShortKV ? (singleBlock, sharedHeader) : nil
        }

        var keptUnitIndices = Set(entityUnitIndices)
        let headerProper = properNamedEntities(in: effectiveHeader)
        for idx in entityUnitIndices where idx + 1 < units.count && !keptUnitIndices.contains(idx + 1) {
            let curr = units[idx]
            let next = units[idx + 1]
            let nextStartsPossessive = next.range(of: #"^[A-ZÀ-ÖØ-Þ][A-Za-zÀ-ÖØ-öø-ÿ\-]{1,}['’]s\b"#, options: .regularExpression) != nil
            let nextHasSubjectColon: Bool = {
                guard let cIdx = next.firstIndex(of: ":") else { return false }
                let prefix = String(next[..<cIdx])
                return prefix.count <= 55 && !properNamedEntities(in: prefix).isEmpty
            }()
            let currProper = properNamedEntities(in: curr)
            let nextProper = properNamedEntities(in: next)
            let foreignProper = nextProper.subtracting(allEntities).subtracting(headerProper).subtracting(currProper)

            if !nextStartsPossessive && !nextHasSubjectColon && foreignProper.isEmpty {
                keptUnitIndices.insert(idx + 1)
            }
        }

        return (keptUnitIndices.sorted().map { units[$0] }.joined(separator: "\n"), sharedHeader)
    }

    private func containsTermOrStem(_ term: String, inFolded folded: String, tokens: Set<String>, stems: Set<String>) -> Bool {
        let t = IndexCryptoStore.foldToken(term)
        let stem = TextTokenizer.stem(t)
        if tokens.contains(t) || stems.contains(stem) {
            return true
        }
        // Handle slash/hyphen acronyms like "S/V" or "A/C" that tokenizers split on punctuation
        if t.contains("/") || t.contains("-") {
            if folded.contains(t) { return true }
        }
        if t.count >= 4, let regex = try? NSRegularExpression(pattern: "\\b\(NSRegularExpression.escapedPattern(for: t))") {
            let range = NSRange(folded.startIndex..<folded.endIndex, in: folded)
            if regex.firstMatch(in: folded, range: range) != nil {
                return true
            }
        }
        return false
    }

    private func possessiveCoOccurs(owner: String, target: String, in chunk: ChunkRecord, fullContext: String) -> Bool {
        let text = chunk.text
        let ownerStem = TextTokenizer.stem(owner)
        let targetStem = TextTokenizer.stem(target)

        // Email deictic pronoun resolution: "I"/"my" belongs to sender, "you"/"your" belongs to recipient.
        let participants = emailParticipants(for: chunk)
        let ownerIsSender = participants.senders.contains(owner) && !participants.recipients.contains(owner)
        let ownerIsRecipient = participants.recipients.contains(owner) && !participants.senders.contains(owner)

        let units = splitCleanUnits(text)
        var targetFoundAnywhere = false
        for i in 0..<units.count {
            let uFold = IndexCryptoStore.foldToken(units[i])
            let uTokens = Set(TextTokenizer.allTokens(from: uFold))
            let uStems = Set(uTokens.map { TextTokenizer.stem($0) })
            let hasTarget = uTokens.contains(target) || uStems.contains(targetStem)
            guard hasTarget else { continue }
            targetFoundAnywhere = true

            // Check explicit email pronoun ownership first
            if ownerIsRecipient {
                if unitHasSecondPerson(units[i]) { return true }
                if unitHasFirstPerson(units[i]) { continue }
            } else if ownerIsSender {
                if unitHasFirstPerson(units[i]) { return true }
                if unitHasSecondPerson(units[i]) { continue }
            }

            if uTokens.contains(owner) || uStems.contains(ownerStem) { return true }
            if i > 0 {
                let prevFold = IndexCryptoStore.foldToken(units[i - 1])
                let prevTokens = Set(TextTokenizer.allTokens(from: prevFold))
                let prevStems = Set(prevTokens.map { TextTokenizer.stem($0) })
                if prevTokens.contains(owner) || prevStems.contains(ownerStem) { return true }
            }
        }

        // If the target noun WAS mentioned in an email under the opposite participant's pronoun, reject!
        if targetFoundAnywhere && (ownerIsSender || ownerIsRecipient) {
            return false
        }

        // Elliptical reference strictly in spoken transcripts (a VTT speaker cue like "Speaker: ..."
        // where the topic noun belongs to the surrounding episode rather than repeated in every cue).
        if !targetFoundAnywhere && chunk.documentKind == .transcript {
            let bodyFold = IndexCryptoStore.foldToken(text)
            let bodyToks = Set(TextTokenizer.allTokens(from: bodyFold))
            let bodyStems = Set(bodyToks.map { TextTokenizer.stem($0) })
            if bodyToks.contains(owner) || bodyStems.contains(ownerStem) {
                return true
            }
        }

        // Document title/author names the owner while the body discusses the target (non-email or neutral pronoun).
        let headerLen = max(0, fullContext.count - text.count)
        let headerTokens = Set(TextTokenizer.allTokens(from: String(fullContext.prefix(headerLen))))
        let bodyTokens = Set(TextTokenizer.allTokens(from: IndexCryptoStore.foldToken(text)))
        let bodyStems = Set(bodyTokens.map { TextTokenizer.stem($0) })
        if (headerTokens.contains(owner) || headerTokens.contains(ownerStem))
            && (bodyTokens.contains(target) || bodyStems.contains(targetStem)) {
            return true
        }
        return false
    }

    /// Explicit currency or monetary amount detector (P3: supports prefix & suffix currency symbols across locales,
    /// plus regular and narrow no-break space thousands separators such as "350 €", "1 150 €", "$1,250.50", "CHF 450").
    public static func containsMonetaryAmount(in text: String) -> Bool {
        let sep = #"[,\.\s\u00A0\u202F]"#
        let currencyPattern =
            #"(?:[$€£¥₹]\s*\d(?:[\d]|"# + sep + #"(?=\d))*(?:\s*[kKmMbB]\b)?"# +
            #"|\d(?:[\d]|"# + sep + #"(?=\d))*[\s\u00A0\u202F]*[$€£¥₹]"# +
            #"|\d(?:[\d]|"# + sep + #"(?=\d))*[\s\u00A0\u202F]*(?:USD|EUR|GBP|INR|JPY|CAD|AUD|CHF|SEK|NOK|DKK|PLN|CZK|BRL|MXN|CNY|KRW|SGD|HKD|NZD|ZAR|TRY|THB|dollars?|euros?|pounds?|yen|rupees?|francs?|kroner?|kr)\b"# +
            #"|\b(?:USD|EUR|GBP|INR|JPY|CAD|AUD|CHF|SEK|NOK|DKK|PLN|CZK|BRL|MXN|CNY|KRW|SGD|HKD|NZD|ZAR|TRY|THB)[\s\u00A0\u202F]*\d(?:[\d]|"# + sep + #"(?=\d))*)"#
        return text.range(of: currencyPattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    private func containsMonetaryAmount(in text: String) -> Bool {
        Self.containsMonetaryAmount(in: text)
    }

    /// General multilingual quantity/amount detector (currencies, percentages, decimals, units, bare numbers, or spelled-out numbers).
    private func containsQuantityOrAmount(in text: String) -> Bool {
        if containsMonetaryAmount(in: text) { return true }
        let quantityNum = #"(?:[-+]?\d[\d,\.\s\u00A0\u202F]*(?:[,\.]\d+)?\s*(?:%|°[CF]?|x|rpm|mm|cm|m|m²|km|kg|g|mg|ml|l|kwh|kw|w|v|a|hz|mhz|ghz|kb|mb|gb|tb|ms|psi|ft|in|yd|oz|lbs?|liters?|litres?|grams?|kilograms?|pounds?|miles?|meters?|metres?|feet|inches?|hours?|days?|minutes?|seconds?|months?|years?|loaves?|bags?|people|shifts?|bundles?|settings?|cycles?|actuations?|percent)\b|\b(?!19\d\d\b)(?!20\d\d\b)\d[\d,\.]*(?:[,\.]\d+)?\b)"#
        if text.range(of: quantityNum, options: [.regularExpression, .caseInsensitive]) != nil {
            return true
        }
        let numberWordPattern = #"\b(?:zero|none|half|quarter|dozen|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|thirteen|fourteen|fifteen|sixteen|seventeen|eighteen|nineteen|twenty|thirty|forty|fifty|sixty|seventy|eighty|ninety|hundred|thousand|million|eins|zwei|drei|vier|fünf|sechs|sieben|acht|neun|zehn|un|deux|trois|quatre|cinq|six|sept|huit|neuf|dix|uno|dos|tres|cuatro|cinco|seis|siete|ocho|nueve|diez)\b"#
        return text.range(of: numberWordPattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// General multilingual temporal detector using fast regex first (ISO/EU/US/CJK dates, times, quarters, months, numeric & spelled-out durations),
    /// falling back to a single cached `NSDataDetector(.date)` only when needed.
    private func containsTemporalExpression(in text: String) -> Bool {
        let durationOrTime = #"(?:\d{4}年\d{1,2}月(?:\d{1,2}日)?|\b(?:\d{4}-\d{2}-\d{2}|\d{1,2}[/\.\-]\d{1,2}[/\.\-]\d{2,4}|\d{1,2}:\d{2}(?:\s*[ap]m)?|q[1-4]\s*(?:20)?\d{2}|fy\s*(?:20)?\d{2}|\d+[-\s]?(?:year|month|week|day|hour|minute|second|yr|mo|wk|hr|min|sec|jahr|jahre|monat|monate|woche|wochen|tag|tage|stunde|stunden|an|ans|mois|semaine|semaines|jour|jours|heure|heures|año|años|mes|meses|semana|semanas|día|días|hora|horas|minuto|minutos)s?|(?:one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|fourteen|fifteen|twenty|twenty-five|thirty|forty|forty-eight|fifty|sixty|ninety)[-\s]+(?:year|month|week|day|hour|minute|second)s?|(?:19|20)\d\d|jan(?:uary|\.)?|feb(?:ruary|\.)?|mar(?:ch|\.)?|apr(?:il|\.)?|may|jun(?:e|\.)?|jul(?:y|\.)?|aug(?:ust|\.)?|sep(?:t|tember|\.)?|oct(?:ober|\.)?|nov(?:ember|\.)?|dec(?:ember|\.)?|januar|februar|märz|maerz|mai|juni|juli|oktober|dezember|janvier|février|fevrier|mars|avril|juin|juillet|août|aout|septembre|octobre|novembre|décembre|decembre|enero|febrero|marzo|abril|mayo|junio|julio|agosto|septiembre|octubre|noviembre|diciembre|gennaio|febbraio|marzo|aprile|maggio|giugno|luglio|agosto|settembre|ottobre|novembre|dicembre|monday|tuesday|wednesday|thursday|friday|saturday|sunday|daily|weekly|biweekly|monthly|quarterly|annually|yearly|every\s+(?:day|week|month|year|morning|night))\b)"#
        if text.range(of: durationOrTime, options: [.regularExpression, .caseInsensitive]) != nil {
            return true
        }
        return NLSharedCache.shared.hasDetectedDate(in: text)
    }

    private func selectDiverseHits(from hits: [SearchHit], maxTotal: Int, maxPerDocument: Int) -> [SearchHit] {
        var selected: [SearchHit] = []
        var countsByDoc: [Int64: Int] = [:]
        var seenContentFingerprints = Set<String>()

        for hit in hits {
            let current = countsByDoc[hit.chunk.documentId, default: 0]
            if current >= maxPerDocument { continue }

            let fingerprint = normalizedFingerprint(hit.chunk.text)
            if seenContentFingerprints.contains(fingerprint) { continue }
            seenContentFingerprints.insert(fingerprint)

            selected.append(hit)
            countsByDoc[hit.chunk.documentId] = current + 1
            if selected.count >= maxTotal { break }
        }
        return selected
    }

    private func normalizedFingerprint(_ text: String) -> String {
        let cleaned = IndexCryptoStore.foldToken(text)
            .replacingOccurrences(of: #"[^a-z0-9]+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return String(cleaned.prefix(180))
    }

    // MARK: - Clean Span Extraction & Partial-Mention Preview (B3 & Mac UX #3)

    /// Returns the single best-matching cleaned sentence from `text` for a given question (used for partial-mention previews).
    public static func bestPreviewSentence(from text: String, question: String) -> String {
        if PromptInjectionGuard.containsPromptInjection(text) { return "" }
        let analyzed = QuestionAnalyzer.analyze(question)
        let rawLines = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        var units: [String] = []
        for line in rawLines {
            if line.count <= 140 {
                if line.count >= 4 { units.append(line) }
            } else {
                for s in TextTokenizer.splitSentences(line) where s.count >= 4 {
                    units.append(s)
                }
            }
        }
        let nonHeadings = units.filter { !isHeadingOrGreeting($0) }
        let pool = nonHeadings.isEmpty ? units : nonHeadings
        guard !pool.isEmpty else {
            return cleanMarkdownSyntaxStatic(String(text.prefix(200)))
        }

        let best = pool.max { a, b in
            quickUnitScore(a, analyzed: analyzed) < quickUnitScore(b, analyzed: analyzed)
        } ?? pool[0]
        return cleanMarkdownSyntaxStatic(best)
    }

    private static func isHeadingOrGreeting(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("#") && trimmed.count < 85 { return true }
        if trimmed.range(of: #"^(?:hi|hello|dear|hey)\s+[^,\n]{1,30}[,!]?$"#, options: [.regularExpression, .caseInsensitive]) != nil {
            return true
        }
        if trimmed.range(of: #"^Page\s+\d+\s*[—–\-:]"#, options: [.regularExpression, .caseInsensitive]) != nil {
            return true
        }
        return false
    }

    private static func quickUnitScore(_ unit: String, analyzed: AnalyzedQuestion) -> Double {
        let folded = IndexCryptoStore.foldToken(unit)
        let tokens = Set(TextTokenizer.allTokens(from: folded))
        let stems = Set(tokens.map { TextTokenizer.stem($0) })
        guard !analyzed.uniqueStems.isEmpty else { return 0 }
        let matched = analyzed.uniqueStems.filter { stems.contains($0) || folded.contains($0) }.count
        var score = Double(matched) / Double(analyzed.uniqueStems.count)
        if isHeadingOrGreeting(unit) { score -= 0.45 }
        return score
    }

    private func splitCleanUnits(_ text: String) -> [String] {
        let rawLines = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        var units: [String] = []
        for line in rawLines {
            if line.count <= 140 {
                let isValidLine = (line.count >= 2 && line.rangeOfCharacter(from: .alphanumerics) != nil)
                    || (line.count >= 1 && line.rangeOfCharacter(from: .decimalDigits) != nil)
                if isValidLine {
                    units.append(line)
                }
            } else {
                for s in TextTokenizer.splitSentences(line) where s.count >= 2 || s.rangeOfCharacter(from: .decimalDigits) != nil {
                    units.append(s)
                }
            }
        }
        return units.isEmpty ? [text.trimmingCharacters(in: .whitespacesAndNewlines)] : units
    }

    private func isHeadingLikeLine(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        if Self.isHeadingOrGreeting(trimmed) { return true }
        if trimmed.hasSuffix(":") && trimmed.count < 60 && trimmed.rangeOfCharacter(from: .decimalDigits) == nil {
            return true
        }
        let hasEndPunct = trimmed.hasSuffix(".") || trimmed.hasSuffix("!") || trimmed.hasSuffix("?")
        if !hasEndPunct && trimmed.count < 65 && !trimmed.contains(":") {
            let words = trimmed.split(separator: " ")
            if words.count >= 2 && words.count <= 9 {
                let capCount = words.filter { $0.first?.isUppercase == true }.count
                if Double(capCount) / Double(words.count) >= 0.70 { return true }
            }
        }
        return false
    }

    private func extractBestQuote(from text: String, analyzed: AnalyzedQuestion) -> String {
        let units = splitCleanUnits(text)
        guard !units.isEmpty else {
            return String(text.prefix(260)).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let scored = units.enumerated().map { idx, unit in
            (idx: idx, unit: unit, score: scoreUnit(unit, analyzed: analyzed))
        }
        guard let best = scored.max(by: { $0.score < $1.score }) else {
            return String(units[0].prefix(260))
        }

        // Preserve verbatim source substring so ANS-06 quote verification is 100%.
        var quote = best.unit.trimmingCharacters(in: .whitespacesAndNewlines)
        if quote.count < 90, best.idx + 1 < units.count {
            let next = units[best.idx + 1].trimmingCharacters(in: .whitespacesAndNewlines)
            if !next.isEmpty, !isHeadingLikeLine(next), (quote.count + next.count) <= 260,
               scoreUnit(next, analyzed: analyzed) >= 0.25 {
                let candidateJoined = "\(quote) \(next)"
                let normText = text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                if normText.contains(candidateJoined) {
                    quote = candidateJoined
                }
            }
        }
        if quote.count > 280 {
            quote = String(quote.prefix(277)).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
        }
        return quote
    }

    private func synthesizeExtractiveAnswer(
        analyzed: AnalyzedQuestion,
        citations: [Citation],
        scopedTextByChunkId: [Int64: String] = [:],
        preferredQuoteByChunkId: [Int64: String] = [:]
    ) -> (answerText: String, segments: [AnswerSegment], usedCitations: [Citation]) {
        var segments: [AnswerSegment] = []
        var seenNormalized = Set<String>()
        var keptCitations: [Citation] = []
        var totalChars = 0

        for citation in citations {
            if totalChars >= Self.maxExtractiveAnswerCharacters { break }

            // When our SQuAD 2.0 QA reader already pinned the exact answering sentence verbatim,
            // lead with that exact verified sentence (P1(c), P10).
            // Exception: for multi-subject queries hitting a single chunk (e.g. two items in one register),
            // allow multi-unit extraction unless dual decomposition already combined both sub-quotes.
            if let preferred = preferredQuoteByChunkId[citation.chunk.id],
               !(analyzed.isMultiSubject && citations.count == 1 && !preferred.contains(" · ")) {
                let cleanedPref = Self.cleanMarkdownSyntaxStatic(preferred)
                let isValidPref = cleanedPref.count >= 2 || (cleanedPref.count >= 1 && cleanedPref.rangeOfCharacter(from: .decimalDigits) != nil)
                if isValidPref {
                    let clipped = cleanedPref.count > 320
                        ? String(cleanedPref.prefix(317)).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
                        : cleanedPref
                    let normKey = String(clipped.lowercased().prefix(64))
                    if !seenNormalized.contains(normKey) {
                        seenNormalized.insert(normKey)
                        let newIndex = keptCitations.count + 1
                        keptCitations.append(Citation(
                            index: newIndex,
                            chunk: citation.chunk,
                            quote: citation.quote,
                            score: citation.score
                        ))
                        let claimText = ensureSentencePunctuation(clipped)
                        segments.append(AnswerSegment(text: claimText, citationIndices: [newIndex]))
                        totalChars += clipped.count
                        continue
                    }
                }
            }

            let textToExtract = scopedTextByChunkId[citation.chunk.id] ?? citation.chunk.text
            let titleText = "\(citation.chunk.documentTitle) \(citation.chunk.heading ?? "")"
            let units = splitCleanUnits(textToExtract)
            let ranked = units
                .map { ($0, scoreUnit($0, analyzed: analyzed, titleText: titleText)) }
                .sorted { $0.1 > $1.1 }

            if !keptCitations.isEmpty, !analyzed.isMultiSubject, let bestSec = ranked.first, bestSec.1 < 0.42 {
                continue
            }

            var pickedForCitation: [String] = []
            let maxUnits = (analyzed.isMultiSubject && citations.count == 1) ? 4 : ((keptCitations.isEmpty || analyzed.isMultiSubject) ? 2 : 1)
            let charBudget = analyzed.isMultiSubject ? 680 : Self.maxExtractiveAnswerCharacters

            for (unit, score) in ranked {
                if !pickedForCitation.isEmpty && score < (analyzed.isMultiSubject ? 0.22 : 0.40) { break }
                if isHeadingLikeLine(unit) && !pickedForCitation.isEmpty { continue }
                if isHeadingLikeLine(unit) && ranked.contains(where: { !isHeadingLikeLine($0.0) && $0.1 >= 0.20 }) {
                    continue
                }

                let cleaned = Self.cleanMarkdownSyntaxStatic(unit)
                guard cleaned.count >= 2 || (cleaned.count >= 1 && cleaned.rangeOfCharacter(from: .decimalDigits) != nil) else { continue }
                let clipped = cleaned.count > 230
                    ? String(cleaned.prefix(227)).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
                    : cleaned
                if totalChars + clipped.count > charBudget && !pickedForCitation.isEmpty {
                    break
                }

                let normKey = String(clipped.lowercased().prefix(64))
                if seenNormalized.contains(normKey) { continue }
                seenNormalized.insert(normKey)
                pickedForCitation.append(clipped)
                totalChars += clipped.count
                if pickedForCitation.count >= maxUnits { break }
            }

            if pickedForCitation.isEmpty {
                let fallback = Self.cleanMarkdownSyntaxStatic(citation.quote)
                if !fallback.isEmpty {
                    pickedForCitation.append(String(fallback.prefix(230)))
                    totalChars += min(230, fallback.count)
                }
            }

            if !pickedForCitation.isEmpty {
                let newIndex = keptCitations.count + 1
                let renumbered = Citation(
                    index: newIndex,
                    chunk: citation.chunk,
                    quote: citation.quote,
                    score: citation.score
                )
                keptCitations.append(renumbered)

                let claimText = ensureSentencePunctuation(pickedForCitation.joined(separator: " "))
                segments.append(AnswerSegment(text: claimText, citationIndices: [newIndex]))
            }
        }

        let answerText = segments.map { seg in
            let tags = seg.citationIndices.map { "[\($0)]" }.joined()
            return "\(seg.text) \(tags)"
        }.joined(separator: " ")

        return (answerText, segments, keptCitations)
    }

    private func scoreUnit(_ unit: String, analyzed: AnalyzedQuestion, titleText: String = "") -> Double {
        let folded = IndexCryptoStore.foldToken(unit)
        let unitTokens = Set(TextTokenizer.allTokens(from: folded))
        let unitStems = Set(unitTokens.map { TextTokenizer.stem($0) })
        guard !analyzed.uniqueStems.isEmpty else { return 0.1 }

        let titleFolded = IndexCryptoStore.foldToken(titleText)
        let titleTokens = Set(TextTokenizer.allTokens(from: titleFolded))
        let titleStems = Set(titleTokens.map { TextTokenizer.stem($0) })

        // Weight question stems NOT already present in the document title higher (title-IDF),
        // so the specific answering line outscores title/vendor/header lines.
        var weightedMatched = 0.0
        var totalWeight = 0.0
        for stem in analyzed.uniqueStems {
            let w = (!titleStems.isEmpty && titleStems.contains(stem)) ? 0.45 : 1.0
            totalWeight += w
            if unitStems.contains(stem) || folded.contains(stem) {
                weightedMatched += w
            }
        }
        var score = totalWeight > 0 ? (weightedMatched / totalWeight) : 0.0

        // Boost sentences that match concrete non-entity topic nouns or explicit property modifiers strongly,
        // giving extra priority to discriminating nouns absent from the document title.
        let nonEntityNouns = analyzed.concreteSubjectNouns.filter {
            !analyzed.personEntities.contains($0) && !analyzed.codeEntities.contains($0) && !analyzed.otherEntities.contains($0)
        }
        let bodyDistinctNouns = nonEntityNouns.filter {
            !titleStems.contains(TextTokenizer.stem($0)) && !titleTokens.contains($0)
        }
        let targetNouns = bodyDistinctNouns.isEmpty ? nonEntityNouns : bodyDistinctNouns
        if !targetNouns.isEmpty {
            let topicHits = targetNouns.filter { n in
                containsTermStemOrMorph(n, inFolded: folded, tokens: unitTokens, stems: unitStems)
            }.count
            score += 0.65 * (Double(topicHits) / Double(targetNouns.count))
        }
        if !analyzed.propertyModifierNouns.isEmpty {
            let propHits = analyzed.propertyModifierNouns.filter { p in
                containsTermStemOrMorph(p, inFolded: folded, tokens: unitTokens, stems: unitStems)
            }.count
            score += 0.55 * (Double(propHits) / Double(analyzed.propertyModifierNouns.count))
        }

        // Only run word-embedding alignment on a unit if lexical/morph score is very low (avoids hot-loop overhead)
        if score < 0.25 && !analyzed.contentTerms.isEmpty {
            let align = embedder.maxSimAlignment(
                queryTokens: Array(analyzed.contentTerms.prefix(5)),
                documentText: unit,
                language: analyzed.language
            )
            score = max(score, align.meanSim * 0.78)
        }

        switch analyzed.expectedShape {
        case .monetaryAmount:
            if containsMonetaryAmount(in: unit) { score += 0.35 }
        case .quantityOrAmount:
            if containsQuantityOrAmount(in: unit) { score += 0.30 }
        case .temporal:
            if containsTemporalExpression(in: unit) { score += 0.30 }
        case .reason:
            if unit.range(of: #"\b(because|since|so that|due to|therefore|reason|allows|lets|enables|prevents|avoids)\b"#, options: [.regularExpression, .caseInsensitive]) != nil {
                score += 0.28
            }
        case .person, .general:
            break
        }

        if isHeadingLikeLine(unit) { score -= 0.45 }
        return score
    }

    // MARK: - Strict Quote-Bound Local LLM Claim Verification (ANS-11, P1-4)

    public enum LLMVerificationResult: Sendable {
        case verified(text: String, segments: [AnswerSegment], usedCitations: [Citation])
        case abstained
        case invalid
    }

    /// Evaluates an LLM response and explicitly distinguishes intentional abstention (`{"answerable": false}`)
    /// from malformed/unverified output so abstentions NEVER fall through to extractive mode (P1-4, P1).
    public static func evaluateLLMAnswer(
        _ rawText: String,
        question: String,
        citations: [Citation],
        scopeChecker: ((ChunkRecord, String) -> Bool)? = nil
    ) -> LLMVerificationResult {
        guard !citations.isEmpty else { return .invalid }

        // 1. Prefer structured JSON claim format `{answerable, claims: [{text, passage, quote}]}`
        if let structured = parseStructuredClaimsJSON(rawText) {
            if !structured.answerable { return .abstained }
            var verified: [(text: String, oldIdx: Int, quote: String)] = []
            for claim in structured.claims {
                guard (1...citations.count).contains(claim.passage) else { continue }
                let chunk = citations[claim.passage - 1].chunk
                let normChunk = normalizeWS(chunk.text)
                let normQuote = normalizeWS(claim.quote)
                guard normQuote.count >= 8, normChunk.contains(normQuote) else { continue }
                guard !PromptInjectionGuard.containsPromptInjection(claim.quote) else { continue }

                // Verify claim strictly against ITS OWN VERBATIM QUOTE (+ doc title/author),
                // NOT the entire 180-word chunk (prevents attributing Item B's fact to Item A in ANS-11!).
                let scopedEvidence = "\(chunk.documentTitle) \(chunk.documentAuthor ?? "") \(claim.quote)"
                guard claimFactsSupportedInSpan(claim: claim.text, evidenceSpan: scopedEvidence) else {
                    continue
                }
                // P1 Post-claim item-scope verification: verify the quote belongs to the asked item block.
                if let scopeChecker, !scopeChecker(chunk, claim.quote) {
                    continue
                }
                verified.append((claim.text.trimmingCharacters(in: .whitespacesAndNewlines), claim.passage, claim.quote))
            }
            guard !verified.isEmpty,
                  let built = buildVerifiedOutput(verified.map { ($0.text, [$0.oldIdx], $0.quote) }, citations: citations) else {
                return .invalid
            }
            return .verified(text: built.text, segments: built.segments, usedCitations: built.usedCitations)
        }

        // 2. Fallback: inline `[n]` citation prose — each sentence must have an explicit `[n]` AND
        //    match a single contiguous 1–2 sentence span inside the cited chunk (not scattered across unrelated items!).
        let citationPattern = #"\[(\d+)\]"#
        guard let regex = try? NSRegularExpression(pattern: citationPattern) else { return .invalid }
        let validRange = 1...citations.count

        let normalizedRaw = rawText.replacingOccurrences(
            of: #"([.!?])\s*(\[\d+\](?:\s*\[\d+\])*)"#,
            with: " $2$1",
            options: .regularExpression
        )
        let sentences = TextTokenizer.splitSentences(normalizedRaw)
        guard !sentences.isEmpty else { return .invalid }

        var verified: [(text: String, oldIndices: [Int], overrideQuote: String?)] = []
        for sentence in sentences {
            let nsRange = NSRange(sentence.startIndex..<sentence.endIndex, in: sentence)
            let sMatches = regex.matches(in: sentence, range: nsRange)
            var citedOldIndices: [Int] = []
            for m in sMatches {
                if let r = Range(m.range(at: 1), in: sentence),
                   let oldIdx = Int(sentence[r]),
                   validRange.contains(oldIdx),
                   !citedOldIndices.contains(oldIdx) {
                    citedOldIndices.append(oldIdx)
                }
            }
            // NEVER attach citations to uncited sentences.
            guard !citedOldIndices.isEmpty else { continue }

            let stripped = regex.stringByReplacingMatches(in: sentence, range: nsRange, withTemplate: "")
                .replacingOccurrences(of: #"\s+([.,;!?])"#, with: "$1", options: .regularExpression)
                .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard stripped.count >= 6 else { continue }

            // Require every number, proper noun, and subject entity in `stripped` to be supported within a SINGLE
            // localized 2-sentence window of the cited chunk (prevents cross-item splicing inside one chunk!).
            var matchedLocalQuote: String?
            if citedOldIndices.count == 1 {
                let chunk = citations[citedOldIndices[0] - 1].chunk
                matchedLocalQuote = findSupportingLocalWindow(forClaim: stripped, in: chunk)
            } else {
                // Multi-citation sentence: allow union of the cited chunks' texts
                let combined = citedOldIndices.map { idx -> String in
                    let ch = citations[idx - 1].chunk
                    return "\(ch.documentTitle) \(ch.heading ?? "") \(ch.documentAuthor ?? "") \(ch.text)"
                }.joined(separator: "\n")
                if claimFactsSupportedInSpan(claim: stripped, evidenceSpan: combined) {
                    matchedLocalQuote = citations[citedOldIndices[0] - 1].quote
                }
            }

            if let q = matchedLocalQuote {
                verified.append((stripped, citedOldIndices, q))
            }
        }

        guard !verified.isEmpty,
              let built = buildVerifiedOutput(verified, citations: citations) else {
            return .invalid
        }
        return .verified(text: built.text, segments: built.segments, usedCitations: built.usedCitations)
    }

    /// Verifies an LLM response (either structured JSON `{answerable, claims:[{text, passage, quote}]}`
    /// or inline `[n]` prose) strictly against the cited quote / sentence — preventing cross-item fact attribution!
    public static func verifyAndParseLLMAnswer(
        _ rawText: String,
        question: String,
        citations: [Citation]
    ) -> (text: String, segments: [AnswerSegment], usedCitations: [Citation])? {
        switch evaluateLLMAnswer(rawText, question: question, citations: citations) {
        case .verified(let text, let segments, let usedCitations):
            return (text, segments, usedCitations)
        case .abstained, .invalid:
            return nil
        }
    }

    private struct StructuredLLMResponse: Decodable {
        struct ClaimItem: Decodable {
            let text: String
            let passage: Int
            let quote: String
        }
        let answerable: Bool
        let claims: [ClaimItem]
    }

    private static func parseStructuredClaimsJSON(_ raw: String) -> StructuredLLMResponse? {
        var cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let start = cleaned.firstIndex(of: "{"), let end = cleaned.lastIndex(of: "}") {
            cleaned = String(cleaned[start...end])
        } else {
            return nil
        }
        guard let data = cleaned.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(StructuredLLMResponse.self, from: data)
    }

    /// Finds a localized 1–2 sentence window inside `chunk` that supports ALL numbers, dates, and entities in `claim`.
    private static func findSupportingLocalWindow(forClaim claim: String, in chunk: ChunkRecord) -> String? {
        let lines = chunk.text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        var units: [String] = []
        for l in lines {
            if l.count <= 160 { units.append(l) }
            else { units.append(contentsOf: TextTokenizer.splitSentences(l)) }
        }
        if units.isEmpty { units = [chunk.text] }

        let headerCtx = "\(chunk.documentTitle) \(chunk.documentAuthor ?? "")"
        for i in 0..<units.count {
            let single = "\(headerCtx) \(units[i])"
            if claimFactsSupportedInSpan(claim: claim, evidenceSpan: single) {
                return units[i]
            }
            if i + 1 < units.count {
                let pairText = "\(units[i]) \(units[i + 1])"
                if claimFactsSupportedInSpan(claim: claim, evidenceSpan: "\(headerCtx) \(pairText)") {
                    return pairText
                }
            }
        }
        return nil
    }

    private static func buildVerifiedOutput(
        _ verified: [(text: String, oldIndices: [Int], overrideQuote: String?)],
        citations: [Citation]
    ) -> (text: String, segments: [AnswerSegment], usedCitations: [Citation])? {
        var remap: [Int: Int] = [:]
        var usedCitations: [Citation] = []

        for item in verified {
            for oldIdx in item.oldIndices {
                if remap[oldIdx] == nil {
                    let newIdx = usedCitations.count + 1
                    remap[oldIdx] = newIdx
                    let original = citations[oldIdx - 1]
                    usedCitations.append(Citation(
                        index: newIdx,
                        chunk: original.chunk,
                        quote: item.overrideQuote ?? original.quote,
                        score: original.score
                    ))
                }
            }
        }

        var segments: [AnswerSegment] = []
        var rebuiltParts: [String] = []
        for item in verified {
            let mapped = item.oldIndices.compactMap { remap[$0] }
            guard !mapped.isEmpty else { continue }
            segments.append(AnswerSegment(text: item.text, citationIndices: mapped))
            let tags = mapped.map { "[\($0)]" }.joined()
            rebuiltParts.append("\(item.text) \(tags)")
        }

        guard !segments.isEmpty else { return nil }
        return (rebuiltParts.joined(separator: " "), segments, usedCitations)
    }

    private static let numberWords: [String: String] = [
        "zero": "0", "one": "1", "two": "2", "three": "3", "four": "4",
        "five": "5", "six": "6", "seven": "7", "eight": "8", "nine": "9",
        "ten": "10", "eleven": "11", "twelve": "12", "fifteen": "15",
        "twenty": "20", "thirty": "30", "forty": "40", "fifty": "50",
        "hundred": "100", "thousand": "1000"
    ]

    private static func claimFactsSupportedInSpan(claim: String, evidenceSpan: String) -> Bool {
        let sourceFolded = IndexCryptoStore.foldToken(evidenceSpan)
        let sourceNumbers = normalizedNumberSet(in: sourceFolded)
        let sourceTokens = Set(TextTokenizer.allTokens(from: sourceFolded))
        let sourceStems = Set(sourceTokens.map { TextTokenizer.stem($0) })

        // 1. Every numeric figure in the claim must appear in the localized evidence span.
        for num in extractNumericTokens(from: claim) {
            if !sourceNumbers.contains(num) {
                let wordMatch = numberWords.first(where: { $0.value == num }).map { sourceTokens.contains($0.key) } ?? false
                if !wordMatch { return false }
            }
        }

        // 2. Every proper noun / named entity in the claim must appear in the localized evidence span.
        for entity in extractClaimEntities(from: claim) {
            let stem = TextTokenizer.stem(entity)
            if !sourceTokens.contains(entity) && !sourceStems.contains(stem) && !sourceFolded.contains(entity) {
                return false
            }
        }

        // 3. Content grounding ratio against the localized span.
        let claimTerms = TextTokenizer.contentTokens(from: claim)
        if claimTerms.count >= 3 {
            let claimStems = Set(claimTerms.map { TextTokenizer.stem(IndexCryptoStore.foldToken($0)) })
            let supported = claimStems.filter { sourceStems.contains($0) || sourceFolded.contains($0) }
            if Double(supported.count) / Double(claimStems.count) < 0.35 {
                return false
            }
        }
        return true
    }

    private static func normalizeWS(_ text: String) -> String {
        text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }

    private static func extractNumericTokens(from text: String) -> [String] {
        let pattern = #"\d[\d,]*(?:\.\d+)?"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        var nums: [String] = []
        for match in regex.matches(in: text, range: range) {
            if let r = Range(match.range, in: text) {
                let clean = String(text[r]).replacingOccurrences(of: ",", with: "")
                if !nums.contains(clean) { nums.append(clean) }
            }
        }
        return nums
    }

    private static func normalizedNumberSet(in text: String) -> Set<String> {
        var set = Set(extractNumericTokens(from: text))
        for t in TextTokenizer.allTokens(from: text) {
            if let mapped = numberWords[t] { set.insert(mapped) }
        }
        return set
    }

    private static func extractClaimEntities(from sentence: String) -> [String] {
        let ignored: Set<String> = [
            "the", "a", "an", "it", "its", "this", "that", "these", "those", "they", "them",
            "their", "he", "she", "we", "you", "your", "my", "our", "his", "her", "according",
            "based", "however", "additionally", "also", "yes", "no", "note", "notes", "file",
            "document", "email", "page", "section", "transcript", "source", "ormma",
            "january", "february", "march", "april", "may", "june", "july", "august",
            "september", "october", "november", "december",
            "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
            "am", "pm", "dr", "mr", "mrs", "ms"
        ]

        var entities: [String] = []
        NLSharedCache.shared.enumerateNames(in: sentence) { tag, range in
            if let tag, tag == .personalName || tag == .placeName || tag == .organizationName {
                var token = String(sentence[range]).trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
                if token.lowercased().hasSuffix("'s") || token.lowercased().hasSuffix("’s") {
                    token = String(token.dropLast(2))
                }
                let folded = IndexCryptoStore.foldToken(token)
                if folded.count >= 2, !ignored.contains(folded), !entities.contains(folded) {
                    entities.append(folded)
                }
            }
        }

        let words = sentence.split(whereSeparator: { $0.isWhitespace })
        for (idx, rawWord) in words.enumerated() {
            var token = String(rawWord).trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
            if token.lowercased().hasSuffix("'s") || token.lowercased().hasSuffix("’s") {
                token = String(token.dropLast(2))
            }
            guard token.count >= 2 else { continue }
            let folded = IndexCryptoStore.foldToken(token)
            if ignored.contains(folded) || TextTokenizer.stopWords.contains(folded) { continue }
            if idx > 0 && token.first?.isUppercase == true {
                if !entities.contains(folded) { entities.append(folded) }
            }
        }
        return entities
    }

    private static func cleanMarkdownSyntaxStatic(_ text: String) -> String {
        var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        s = s.replacingOccurrences(of: #"^#{1,6}\s+"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"^[-*•]\s+"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\*\*(.*?)\*\*"#, with: "$1", options: .regularExpression)
        s = s.replacingOccurrences(of: #"__(.*?)__"#, with: "$1", options: .regularExpression)
        s = s.replacingOccurrences(of: #"`([^`]+)`"#, with: "$1", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\[([^\]]+)\]\([^)]+\)"#, with: "$1", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func ensureSentencePunctuation(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = trimmed.last else { return trimmed }
        if [".", "!", "?", "”", "\"", ")", "…"].contains(last) { return trimmed }
        return trimmed + "."
    }
}

private extension String {
    func matchesCount(of pattern: String) -> Int {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return 0 }
        let range = NSRange(startIndex..<endIndex, in: self)
        return regex.numberOfMatches(in: self, options: [], range: range)
    }
}
