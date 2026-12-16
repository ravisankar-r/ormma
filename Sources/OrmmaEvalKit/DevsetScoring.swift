import Foundation

/// Pure scoring logic for `ormma-eval devset`. No I/O, no dependency on the engine.

// MARK: - Fact normalisation

public enum FactNormalizer {
    /// Lowercases; folds Unicode quotes and dashes; collapses whitespace; removes thousands separators
    /// (`,`, `.`, thin space, narrow no-break space, no-break space, space) between a digit and a group of exactly three digits.
    public static func normalize(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count)
        for scalar in s.precomposedStringWithCanonicalMapping.unicodeScalars {
            switch scalar {
            case "\u{2018}", "\u{2019}", "\u{201A}", "\u{201B}", "\u{2032}", "\u{00B4}", "\u{0060}":
                out.unicodeScalars.append("'")
            case "\u{201C}", "\u{201D}", "\u{201E}", "\u{201F}", "\u{2033}":
                out.unicodeScalars.append("\"")
            case "\u{2010}", "\u{2011}", "\u{2012}", "\u{2013}", "\u{2014}", "\u{2015}", "\u{2212}":
                out.unicodeScalars.append("-")
            default:
                if CharacterSet.whitespacesAndNewlines.contains(scalar) || scalar == "\u{2009}" || scalar == "\u{202F}" || scalar == "\u{00A0}" {
                    out.unicodeScalars.append(" ")
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        out = out.lowercased()
        // Collapse runs of spaces.
        var collapsed = ""
        collapsed.reserveCapacity(out.count)
        var lastSpace = true
        for ch in out {
            if ch == " " {
                if !lastSpace { collapsed.append(" ") }
                lastSpace = true
            } else {
                collapsed.append(ch)
                lastSpace = false
            }
        }
        if collapsed.hasSuffix(" ") { collapsed.removeLast() }
        return stripThousandsSeparators(collapsed)
    }

    private static func stripThousandsSeparators(_ s: String) -> String {
        let chars = Array(s)
        guard chars.count >= 5 else { return s }
        func isDigit(_ i: Int) -> Bool { i >= 0 && i < chars.count && chars[i].isASCII && chars[i].isNumber }
        var out: [Character] = []
        out.reserveCapacity(chars.count)
        for i in chars.indices {
            if chars[i] == "," || chars[i] == "." || chars[i] == " ",
               isDigit(i - 1), isDigit(i + 1), isDigit(i + 2), isDigit(i + 3), !isDigit(i + 4) {
                continue
            }
            out.append(chars[i])
        }
        return String(out)
    }

    /// True when `fact` (after normalisation) occurs in `haystack` (after normalisation).
    public static func contains(_ haystack: String, _ fact: String) -> Bool {
        let f = normalize(fact)
        guard !f.isEmpty else { return false }
        return normalize(haystack).contains(f)
    }

    /// Same as `contains` but with an already-normalised haystack.
    public static func containsNormalized(_ normalizedHaystack: String, _ fact: String) -> Bool {
        let f = normalize(fact)
        guard !f.isEmpty else { return false }
        return normalizedHaystack.contains(f)
    }
}

// MARK: - Questions

public struct DevQuestion: Sendable {
    public let id: String
    public let category: String
    public let expectsAnswer: Bool
    public let question: String
    /// Each entry is a list of acceptable alternatives; the fact is present when any alternative is.
    public let requiredFacts: [[String]]
    public let forbiddenFacts: [String]
    public let goldFiles: [String]

    public init(id: String, category: String, expectsAnswer: Bool, question: String,
                requiredFacts: [[String]], forbiddenFacts: [String], goldFiles: [String]) {
        self.id = id; self.category = category; self.expectsAnswer = expectsAnswer; self.question = question
        self.requiredFacts = requiredFacts; self.forbiddenFacts = forbiddenFacts; self.goldFiles = goldFiles
    }

    public static func parse(line: String) throws -> DevQuestion {
        guard let obj = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
              let id = obj["id"] as? String, let category = obj["category"] as? String,
              let expect = obj["expect"] as? String, let q = obj["question"] as? String else {
            throw NSError(domain: "devset", code: 1, userInfo: [NSLocalizedDescriptionKey: "bad question line"])
        }
        var required: [[String]] = []
        for item in (obj["required_facts"] as? [Any]) ?? [] {
            if let s = item as? String { required.append([s]) }
            else if let a = item as? [String] { required.append(a) }
        }
        let forbidden = (obj["forbidden_facts"] as? [String]) ?? []
        let gold = ((obj["gold_sources"] as? [[String: Any]]) ?? []).compactMap { $0["file"] as? String }
        return DevQuestion(id: id, category: category, expectsAnswer: expect == "answer", question: q,
                           requiredFacts: required, forbiddenFacts: forbidden, goldFiles: gold)
    }
}

// MARK: - Scoring

public struct AskedOutcome: Sendable {
    /// Payload status: "answered", "passages", "notFound", ...
    public let status: String
    public let answerText: String
    public let citations: [(relPath: String, quote: String)]

    public init(status: String, answerText: String, citations: [(relPath: String, quote: String)]) {
        self.status = status; self.answerText = answerText; self.citations = citations
    }
    public var answered: Bool { status == "answered" }
}

public struct QuestionScore: Sendable {
    public let answered: Bool
    public let factsPresent: Bool
    public let forbiddenHit: Bool
    public let goldCited: Bool
    /// Answer questions: answered, all facts, no forbidden fact, a gold citation. Abstain: not answered.
    public let correct: Bool
    /// Abstain question that was answered (the brief's definition).
    public let falseAnswer: Bool
    /// Answer question that was answered but not correct.
    public let wrongAnswer: Bool
    /// Answer question that was not answered.
    public let falseRefusal: Bool
}

public enum DevsetScorer {
    public static func score(_ q: DevQuestion, _ o: AskedOutcome) -> QuestionScore {
        let answered = o.answered
        if !q.expectsAnswer {
            return QuestionScore(answered: answered, factsPresent: false, forbiddenHit: false, goldCited: false,
                                 correct: !answered, falseAnswer: answered, wrongAnswer: false, falseRefusal: false)
        }
        let answerNorm = FactNormalizer.normalize(o.answerText)
        let shown = FactNormalizer.normalize(([o.answerText] + o.citations.map(\.quote)).joined(separator: " \n "))
        let facts = q.requiredFacts.allSatisfy { alts in alts.contains { FactNormalizer.containsNormalized(shown, $0) } }
        let forbidden = q.forbiddenFacts.contains { FactNormalizer.containsNormalized(answerNorm, $0) }
        let gold = q.goldFiles.isEmpty || o.citations.contains { c in q.goldFiles.contains(c.relPath) }
        let correct = answered && facts && !forbidden && gold
        return QuestionScore(answered: answered, factsPresent: facts, forbiddenHit: forbidden, goldCited: gold,
                             correct: correct, falseAnswer: false, wrongAnswer: answered && !correct, falseRefusal: !answered)
    }

    /// All required facts appear (any alternative) in the union of these texts.
    public static func covers(_ q: DevQuestion, texts: [String]) -> Bool {
        guard !q.requiredFacts.isEmpty else { return false }
        let hay = texts.map(FactNormalizer.normalize).joined(separator: " \n ")
        return q.requiredFacts.allSatisfy { alts in alts.contains { FactNormalizer.containsNormalized(hay, $0) } }
    }

    /// Smallest k in `ks` such that the first k ranked passages from gold files cover all facts; nil if none.
    /// `ranked` is in rank order: (from a gold file?, text).
    public static func coverageRank(_ q: DevQuestion, ranked: [(isGold: Bool, text: String)]) -> Int? {
        guard !q.requiredFacts.isEmpty else { return nil }
        for k in 1...max(1, ranked.count) where k <= ranked.count {
            let texts = ranked.prefix(k).filter { $0.isGold }.map(\.text)
            if !texts.isEmpty && covers(q, texts: texts) { return k }
        }
        return nil
    }

    public enum Stage: String, Sendable, CaseIterable {
        case notInIndex = "1_facts_not_in_index"
        case notHandedToAnswerStep = "2_not_in_passages_handed_to_answer_step"
        case readerSpansMiss = "3_reader_spans_miss_facts"
        case lostByGatesOrSelection = "4_lost_by_gates_or_selection"
        /// Facts were in the shown answer, but a forbidden fact or missing gold citation made it wrong.
        case factsShownButRejected = "5_facts_shown_but_forbidden_or_no_gold_citation"
    }

    /// First failing stage for a wrong answer question.
    public static func stage(
        factsShownInAnswer: Bool,
        factsInIndex: Bool,
        factsInHandedPassages: Bool,
        factsInReaderSpans: Bool
    ) -> Stage {
        if factsShownInAnswer { return .factsShownButRejected }
        if !factsInIndex { return .notInIndex }
        if !factsInHandedPassages { return .notHandedToAnswerStep }
        if !factsInReaderSpans { return .readerSpansMiss }
        return .lostByGatesOrSelection
    }

    public static func percentile(_ sorted: [Double], _ p: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let idx = Int((Double(sorted.count - 1) * p).rounded(.up))
        return sorted[min(max(idx, 0), sorted.count - 1)]
    }
}
