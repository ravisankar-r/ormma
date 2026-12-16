import XCTest
@testable import OrmmaEvalKit

final class DevsetScoringTests: XCTestCase {
    func testNormalizerFoldsCaseQuotesDashesWhitespace() {
        XCTAssertEqual(FactNormalizer.normalize("  It\u{2019}s  A\u{00A0}Test \u{2014} ok\n"), "it's a test - ok")
        XCTAssertEqual(FactNormalizer.normalize("\u{201C}Hi\u{201D}"), "\"hi\"")
        XCTAssertEqual(FactNormalizer.normalize("a\u{2013}b"), "a-b")
    }

    func testNormalizerRemovesThousandsSeparators() {
        XCTAssertEqual(FactNormalizer.normalize("1,234,567"), "1234567")
        XCTAssertEqual(FactNormalizer.normalize("1.234.567"), "1234567")
        XCTAssertEqual(FactNormalizer.normalize("1\u{2009}234"), "1234")
        XCTAssertEqual(FactNormalizer.normalize("12 345"), "12345")
        XCTAssertTrue(FactNormalizer.contains("revenue was 1,500 units", "1500"))
    }

    func testNormalizerKeepsNonThousandsNumbers() {
        XCTAssertEqual(FactNormalizer.normalize("3.14"), "3.14")
        XCTAssertEqual(FactNormalizer.normalize("March 5, 2024"), "march 5, 2024")
        XCTAssertEqual(FactNormalizer.normalize("May 26 2024"), "may 26 2024")
        XCTAssertEqual(FactNormalizer.normalize("1,2345"), "1,2345")
    }

    private func q(expectsAnswer: Bool = true, required: [[String]] = [["alpha"]], forbidden: [String] = [], gold: [String] = ["a.txt"]) -> DevQuestion {
        DevQuestion(id: "t", category: "direct", expectsAnswer: expectsAnswer, question: "?", requiredFacts: required, forbiddenFacts: forbidden, goldFiles: gold)
    }

    func testCorrectAnswer() {
        let s = DevsetScorer.score(q(), AskedOutcome(status: "answered", answerText: "The ALPHA is here", citations: [("a.txt", "x")]))
        XCTAssertTrue(s.correct)
        XCTAssertFalse(s.falseAnswer)
    }

    func testFactFoundInCitationQuoteOnly() {
        let s = DevsetScorer.score(q(), AskedOutcome(status: "answered", answerText: "see below", citations: [("a.txt", "the alpha value")]))
        XCTAssertTrue(s.correct)
    }

    func testAlternativesAndAllFactsRequired() {
        let two = q(required: [["alpha", "first"], ["beta"]])
        XCTAssertTrue(DevsetScorer.score(two, AskedOutcome(status: "answered", answerText: "first and beta", citations: [("a.txt", "")])).correct)
        XCTAssertFalse(DevsetScorer.score(two, AskedOutcome(status: "answered", answerText: "only alpha", citations: [("a.txt", "")])).correct)
    }

    func testForbiddenFactInAnswerTextMakesItWrong() {
        let s = DevsetScorer.score(q(forbidden: ["bad"]), AskedOutcome(status: "answered", answerText: "alpha but BAD", citations: [("a.txt", "")]))
        XCTAssertFalse(s.correct)
        XCTAssertTrue(s.wrongAnswer)
        // A forbidden string only in a quote does not count.
        let t = DevsetScorer.score(q(forbidden: ["bad"]), AskedOutcome(status: "answered", answerText: "alpha", citations: [("a.txt", "bad")]))
        XCTAssertTrue(t.correct)
    }

    func testGoldCitationRequired() {
        let s = DevsetScorer.score(q(), AskedOutcome(status: "answered", answerText: "alpha", citations: [("b.txt", "")]))
        XCTAssertFalse(s.correct)
        let none = q(gold: [])
        XCTAssertTrue(DevsetScorer.score(none, AskedOutcome(status: "answered", answerText: "alpha", citations: [])).correct)
    }

    func testNotAnsweredIsFalseRefusal() {
        for status in ["notFound", "passages"] {
            let s = DevsetScorer.score(q(), AskedOutcome(status: status, answerText: "", citations: []))
            XCTAssertFalse(s.correct)
            XCTAssertTrue(s.falseRefusal)
        }
    }

    func testAbstainQuestions() {
        let ab = q(expectsAnswer: false, required: [], gold: [])
        XCTAssertTrue(DevsetScorer.score(ab, AskedOutcome(status: "passages", answerText: "", citations: [])).correct)
        let bad = DevsetScorer.score(ab, AskedOutcome(status: "answered", answerText: "x", citations: []))
        XCTAssertFalse(bad.correct)
        XCTAssertTrue(bad.falseAnswer)
    }

    func testCoverageRankUsesOnlyGoldPassagesInTopK() {
        let question = q(required: [["alpha"], ["beta"]])
        let ranked: [(isGold: Bool, text: String)] = [(false, "alpha beta"), (true, "alpha"), (true, "nothing"), (true, "beta")]
        XCTAssertEqual(DevsetScorer.coverageRank(question, ranked: ranked), 4)
        XCTAssertNil(DevsetScorer.coverageRank(question, ranked: Array(ranked.prefix(3))))
        XCTAssertNil(DevsetScorer.coverageRank(question, ranked: []))
    }

    func testStageIsFirstFailingStage() {
        typealias S = DevsetScorer.Stage
        XCTAssertEqual(DevsetScorer.stage(factsShownInAnswer: false, factsInIndex: false, factsInHandedPassages: false, factsInReaderSpans: false), S.notInIndex)
        XCTAssertEqual(DevsetScorer.stage(factsShownInAnswer: false, factsInIndex: true, factsInHandedPassages: false, factsInReaderSpans: true), S.notHandedToAnswerStep)
        XCTAssertEqual(DevsetScorer.stage(factsShownInAnswer: false, factsInIndex: true, factsInHandedPassages: true, factsInReaderSpans: false), S.readerSpansMiss)
        XCTAssertEqual(DevsetScorer.stage(factsShownInAnswer: false, factsInIndex: true, factsInHandedPassages: true, factsInReaderSpans: true), S.lostByGatesOrSelection)
        XCTAssertEqual(DevsetScorer.stage(factsShownInAnswer: true, factsInIndex: true, factsInHandedPassages: true, factsInReaderSpans: true), S.factsShownButRejected)
    }

    func testParseQuestionLine() throws {
        let line = #"{"id":"x1","category":"direct","expect":"answer","question":"Q?","required_facts":["a",["b","c"]],"forbidden_facts":["z"],"gold_sources":[{"file":"f.txt","locator":"p. 1"}]}"#
        let p = try DevQuestion.parse(line: line)
        XCTAssertEqual(p.requiredFacts, [["a"], ["b", "c"]])
        XCTAssertEqual(p.goldFiles, ["f.txt"])
        XCTAssertTrue(p.expectsAnswer)
    }

    func testPercentile() {
        XCTAssertEqual(DevsetScorer.percentile([1, 2, 3, 4, 5], 0.5), 3)
        XCTAssertEqual(DevsetScorer.percentile([], 0.95), 0)
    }
}
