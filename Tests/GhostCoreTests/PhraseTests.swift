import XCTest
@testable import GhostCore

final class PhraseTests: XCTestCase {
    private func corpus(_ lines: [(String, String, Double)]) -> Corpus {
        let c = Corpus()
        for (bundle, text, ts) in lines { c.append(text: text, newSession: true, bundle: bundle, ts: ts) }
        return c
    }

    func testWordStepTakesOneWordWithItsPunctuation() {
        XCTAssertEqual(WordStep.next(" for the quick"), " for")
        XCTAssertEqual(WordStep.next("nks, Sam"), "nks,")
        XCTAssertEqual(WordStep.next("done"), "done")
        var left = " so much, really", words: [String] = []
        while !left.isEmpty { let w = WordStep.next(left); words.append(w); left.removeFirst(w.count) }
        XCTAssertEqual(words, [" so", " much,", " really"])
    }

    func testWordStepToleratesALaggingFieldOnlyWhileInserting() {
        func reached(_ before: String, _ loc: Int, _ flight: Bool) -> Bool {
            WordStep.reached(before: before, loc: loc, expectedBefore: "Thanks so much", expectedLoc: 14, inFlight: flight)
        }
        XCTAssertTrue(reached("Thanks so much", 14, false))
        XCTAssertTrue(reached("Thanks so", 9, true))
        XCTAssertFalse(reached("Thanks so", 9, false))
        XCTAssertFalse(reached("Thanks to", 9, true))
        XCTAssertFalse(reached("Thanks so much!", 15, true))
    }

    func testTailExtendsTheSuggestionWithoutChangingItsHead() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "tiny", withExtension: "gtw", subdirectory: "Fixtures"))
        let c = corpus([("a", "please ship it today ", 1), ("a", "please ship it today ", 2), ("a", "please ship it today ", 3)])
        let ctx = Array("please sh".utf8)
        let all = Predictor(model: try TinyGRU(contentsOf: url)).suggest(ctx: ctx, tau: 0, hints: c.hints(for: "a"))
        if let all {
            XCTAssertEqual(all.probs.count, all.text.count)
            XCTAssertEqual(all.probs, all.probs.sorted(by: >), "confidence can only fall along the text")
        }
        let s = Suggestion(text: " one two three", confidence: 0.6, probs: (0..<14).map { 1 - Double($0) / 20 }, head: 4)
        XCTAssertEqual(s.prefix(9)?.text, " one two")
        XCTAssertEqual(s.prefix(9)?.head, 4)
        XCTAssertNil(s.prefix(1))
    }

    func testPhraseTurnedDownThreeTimesIsWithheldUntilWrittenAgain() {
        var r = PhraseRules()
        for _ in 0..<2 { r.refuse("sounds good, ship it") }
        XCTAssertEqual(r.allowed(before: "sounds g", text: "ood, ship it"), 12, "twice is not a habit")
        r.refuse("Sounds good, ship it")
        XCTAssertEqual(r.allowed(before: "sounds g", text: "ood, ship it"), 0)
        r.wrote("Yes. Sounds good, ship it now")
        XCTAssertFalse(r.isWithheld("sounds good, ship it"))
        r.clear("sounds good, ship it")
        XCTAssertTrue(r.refusals.isEmpty)
        for _ in 0..<5 { r.refuse("the"); r.refuse("something") }
        XCTAssertTrue(r.refusals.isEmpty, "a single common word is never withheld")
    }

    func testMutedPhraseIsNeverOffered() {
        var r = PhraseRules()
        r.mute("sounds good, ship it")
        XCTAssertEqual(r.allowed(before: "sounds g", text: "ood, ship it"), 0)
        XCTAssertEqual(r.allowed(before: "ok ", text: "yes sounds good, ship it now"), 4)
        XCTAssertEqual(r.allowed(before: "sounds g", text: "ood, thanks"), 11, "a different ending is allowed")
        XCTAssertEqual(r.allowed(before: "sounds good, ship it", text: " today"), 6, "already written by hand")
        r.clear("Sounds good, ship it")
        XCTAssertTrue(r.withheld.isEmpty)
    }

    func testProvenanceCountsRealUses() {
        let c = corpus([("mail", "let me know if that works", 100), ("chat", "please let me know if so", 200), ("mail", "let me know if not", 300)])
        let p = c.provenance(before: "ok, let me", text: " know if", bundle: "mail")
        XCTAssertEqual(p.phrase, "let me know if")
        XCTAssertEqual(p.count, 3)
        XCTAssertEqual(p.topApp, "mail")
        XCTAssertEqual(p.last, 300)
        XCTAssertNotEqual(p.source, .model)
        let unseen = c.provenance(before: "zzz qqq", text: " vvv", bundle: "mail")
        XCTAssertEqual(unseen.count, 0)
        XCTAssertEqual(unseen.source, .model)
        XCTAssertEqual(c.span(at: 0)?.ts ?? c.span(at: 1)?.ts, 100)
    }

    func testMinerPrefersWholePhrasesOverTheirFragments() {
        var lines: [(String, String, Double)] = []
        for i in 0..<6 { lines.append(("mail", "note \(i)x\nplease let me know if you have any questions\nBest, Sam", Double(i))) }
        for i in 0..<4 { lines.append(("chat", "commit push merge redeploy", Double(10 + i))) }
        let c = corpus(lines)
        let m = PhraseMiner(bytes: c.global.bytes, spans: c.spans, now: 20)
        let found = m.phrases()
        XCTAssertEqual(found.map(\.text).sorted(), ["commit push merge redeploy", "please let me know if you have any questions"])
        XCTAssertEqual(found.first { $0.text.hasPrefix("please") }?.count, 6)
        XCTAssertEqual(found.first { $0.text.hasPrefix("commit") }?.apps, ["chat"])
        XCTAssertEqual(m.signoffs().map(\.text), ["Best, Sam"])
        XCTAssertEqual(m.signoffs().first?.weeks.last, 6)
    }

    func testDictatedParagraphIsLearnedWholeAndCorrectionsReplaceIt() {
        let t = SegmentTracker()
        func u(_ s: String) -> [UInt16] { Array(s.utf16) }
        _ = t.update(key: "a", loc: 3, ctx: u("Hi "), total: 3)
        let first = "Hi so I was thinking we could meat"
        _ = t.update(key: "a", loc: first.utf16.count, ctx: u(first), total: nil, expectedInsert: true, confirmedTyping: true)
        let fixed = "Hi so I was thinking we could meet on Friday " + String(repeating: "and talk it over ", count: 30)
        var out = t.update(key: "a", loc: fixed.utf16.count, ctx: u(fixed), total: nil, expectedInsert: true, confirmedTyping: true)
        out += t.flush()
        XCTAssertEqual(out.map(\.text).joined(), String(fixed.dropFirst(3)))
    }

    func testEmptiedFieldStartsANewSession() {
        let t = SegmentTracker()
        func u(_ s: String) -> [UInt16] { Array(s.utf16) }
        _ = t.update(key: "a", loc: 0, ctx: [], total: 0)
        _ = t.update(key: "a", loc: 2, ctx: u("ok"), total: 2)
        XCTAssertEqual(t.flush(), [Commit(text: "ok", newSession: true)])
        XCTAssertEqual(t.update(key: "a", loc: 0, ctx: [], total: 0), [])
        _ = t.update(key: "a", loc: 3, ctx: u("yes"), total: 3)
        XCTAssertEqual(t.flush(), [Commit(text: "yes", newSession: true)])
    }

    func testTypingASuggestionOutLeavesTheRest() throws {
        let s = Suggestion(text: "sh merge", confidence: 0.6, probs: [0.9, 0.9, 0.8, 0.7, 0.7, 0.6, 0.6, 0.6], head: 8)
        let rest = try XCTUnwrap(s.dropping(1))
        XCTAssertEqual(rest.text, "h merge")
        XCTAssertEqual(rest.head, 7)
        XCTAssertEqual(rest.probs.count, 7)
        XCTAssertNil(s.dropping(8))
        XCTAssertEqual(s.dropping(9), nil)
    }

    func testAWeakGuessGoesOneWordAhead() {
        let weak = Suggestion(text: "is a", confidence: 0.06, probs: [0.09, 0.08, 0.07, 0.06], head: 4)
        XCTAssertEqual(weak.guessing(noFurtherThan: 0.12).text, "is")
        let mixed = Suggestion(text: " is a b", confidence: 0.06, probs: [0.9, 0.9, 0.8, 0.5, 0.4, 0.1, 0.06], head: 7)
        XCTAssertEqual(mixed.guessing(noFurtherThan: 0.12).text, " is a")
        XCTAssertEqual(mixed.guessing(noFurtherThan: 0.12).probs.count, 5)
    }
}
