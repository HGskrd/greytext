import XCTest
@testable import GhostCore

/// Parity with the Python reference (training/make_vectors.py writes the fixtures).
/// If these fail, the app is feeding the model hints it was not trained on.
final class ParityTests: XCTestCase {
    struct Query: Decodable { let ctx: [UInt8]; let fid: [UInt16]; let hb: [UInt8] }
    struct Step: Decodable { let byte: UInt8; let argmax: Int; let logits: [Float] }
    struct Roll: Decodable { let out: [UInt8]; let goods: [Int]; let final_h: [Float] }
    struct Vectors: Decodable {
        let docs_app: [[UInt8]]; let docs_global_extra: [[UInt8]]
        let queries: [Query]; let ctx: [UInt8]; let steps: [Step]; let rollout: Roll
    }

    func fixture(_ name: String, _ ext: String) throws -> URL {
        try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: ext, subdirectory: "Fixtures"))
    }

    func load() throws -> (Vectors, HintIndex, HintIndex) {
        let v = try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: fixture("vectors", "json")))
        let app = HintIndex(), global = HintIndex()
        for d in v.docs_app { app.append(contentsOf: d); global.append(contentsOf: d) }
        for d in v.docs_global_extra { global.append(contentsOf: d) }
        return (v, app, global)
    }

    func hints(_ app: HintIndex, _ global: HintIndex) -> Predictor.HintFn {
        return { ctx in
            var s = HintSlots()
            app.query(ctx: ctx, source: 0, into: &s)
            global.query(ctx: ctx, source: 1, into: &s)
            return s
        }
    }

    func testNativeInlinePredictionDoesNotDiscardTypedLetters() {
        let t = SegmentTracker()
        _ = t.prepare(key: "field", loc: 0, ctx: [], total: 0)
        let word = "Typed before "
        for count in 1...word.utf16.count {
            let prefix = Array(word.utf16.prefix(count))
            // TextEdit exposes the predicted word in total before it is typed.
            let total = count >= 9 && count <= 12 ? 12 : count
            XCTAssertEqual(t.update(key: "field", loc: count, ctx: prefix, total: total,
                                    confirmedTyping: true), [])
        }
        XCTAssertEqual(t.flush().map(\.text), [word])
    }

    func testUnsolicitedShortInsertionIsContextOnly() {
        let t = SegmentTracker()
        _ = t.prepare(key: "field", loc: 0, ctx: [], total: 0)
        _ = t.update(key: "field", loc: 2, ctx: Array("Hi".utf16), total: 2)
        let commits = t.update(key: "field", loc: 5, ctx: Array("HiXYZ".utf16), total: 5, allowInsertion: false)
        XCTAssertEqual(commits.map(\.text), ["Hi"])
        _ = t.update(key: "field", loc: 6, ctx: Array("HiXYZ!".utf16), total: 6)
        XCTAssertEqual(t.flush().map(\.text), ["!"])
    }

    func testContextOnlyReadPreservesPendingTyping() {
        let t = SegmentTracker()
        _ = t.prepare(key: "field", loc: 0, ctx: [], total: 0)
        _ = t.update(key: "field", loc: 1, ctx: Array("H".utf16), total: 1)
        XCTAssertEqual(t.update(key: "field", loc: 1, ctx: Array("H".utf16), total: 1, allowInsertion: false), [])
        _ = t.update(key: "field", loc: 2, ctx: Array("Hi".utf16), total: 2)
        XCTAssertEqual(t.flush().map(\.text), ["Hi"])
    }

    func testHintIndexMatchesPython() throws {
        let (v, app, global) = try load()
        let fn = hints(app, global)
        for q in v.queries {
            let s = fn(q.ctx)
            XCTAssertEqual(s.fid, q.fid, "fid for \(String(decoding: q.ctx, as: UTF8.self))")
            XCTAssertEqual(s.hb, q.hb, "hint byte for \(String(decoding: q.ctx, as: UTF8.self))")
        }
    }

    func testModelAndRolloutMatchPython() throws {
        let (v, app, global) = try load()
        let model = try TinyGRU(contentsOf: fixture("tiny", "gtw"))
        let fn = hints(app, global)
        var h = model.zeroState()
        var logits: [Float] = []
        for (i, step) in v.steps.enumerated() {
            XCTAssertEqual(v.ctx[i], step.byte)
            logits = model.step(h: &h, byte: v.ctx[i], hints: fn(Array(v.ctx[0...i])))
            XCTAssertEqual(Int(model.top(logits).byte), step.argmax, "argmax at step \(i)")
            for (k, expected) in step.logits.enumerated() {
                XCTAssertEqual(logits[k * 32], expected, accuracy: 2e-3, "logit \(k * 32) at step \(i)")
            }
        }
        for (a, b) in zip(h, v.rollout.final_h) { XCTAssertEqual(a, b, accuracy: 1e-4) }
        let p = Predictor(model: model)
        let (out, goods) = p.rollout(h: h, logits: logits, ctx: v.ctx, floor: 0, maxBytes: 24, hints: fn)
        XCTAssertEqual(out, v.rollout.out)
        XCTAssertEqual(goods.map { $0.0 }, v.rollout.goods)
    }

    func testBackspaceRestoresState() throws {
        let (v, app, global) = try load()
        let p = Predictor(model: try TinyGRU(contentsOf: fixture("tiny", "gtw")))
        let fn = hints(app, global)
        let before = p.suggest(ctx: v.ctx, tau: 0, hints: fn)
        _ = p.suggest(ctx: v.ctx + [120, 121], tau: 0, hints: fn)     // type "xy"
        let after = p.suggest(ctx: v.ctx, tau: 0, hints: fn)          // delete it again
        XCTAssertEqual(before, after)
    }
}

final class TrackerTests: XCTestCase {
    func u(_ s: String) -> [UInt16] { Array(s.utf16) }

    func testPreKeyBaselineKeepsFirstLetterInEachNewField() {
        let t = SegmentTracker()
        for key in ["first-field", "second-field"] {
            XCTAssertEqual(t.prepare(key: key, loc: 0, ctx: [], total: 0), [])
            var text = ""
            for letter in "Hello" {
                // Repeated pre-key checks must not reset pending typing.
                XCTAssertEqual(t.prepare(key: key, loc: text.utf16.count,
                                         ctx: u(text), total: text.utf16.count), [])
                text.append(letter)
                _ = t.update(key: key, loc: text.utf16.count, ctx: u(text), total: text.utf16.count)
            }
            XCTAssertEqual(t.flush(), [Commit(text: "Hello", newSession: true)])
        }
    }

    func testPreKeyBaselineDoesNotLearnExistingText() {
        let t = SegmentTracker()
        let existing = "Already here: "
        _ = t.prepare(key: "field", loc: existing.utf16.count, ctx: u(existing), total: existing.utf16.count)
        let edited = existing + "é"
        _ = t.update(key: "field", loc: edited.utf16.count, ctx: u(edited), total: edited.utf16.count)
        XCTAssertEqual(t.flush(), [Commit(text: "é", newSession: true)])
    }

    func testPreparingNewFieldFlushesOldPendingTextWithoutCopyingNewContext() {
        let t = SegmentTracker()
        _ = t.prepare(key: "a", loc: 0, ctx: [], total: 0)
        _ = t.update(key: "a", loc: 2, ctx: u("Hi"), total: 2)
        XCTAssertEqual(t.prepare(key: "b", loc: 8, ctx: u("Existing"), total: 8),
                       [Commit(text: "Hi", newSession: true)])
        XCTAssertEqual(t.flush(), [])
        XCTAssertEqual(t.trackedKey, "b")
    }

    func testDeletingFirstCharacterDoesNotCommitIt() {
        let t = SegmentTracker()
        _ = t.update(key: "a", loc: 0, ctx: [], total: 0)
        _ = t.update(key: "a", loc: 1, ctx: u("x"), total: 1)
        XCTAssertEqual(t.update(key: "a", loc: 0, ctx: [], total: 0), [])
        XCTAssertEqual(t.flush(), [])
    }

    func testReplacingEntirePendingTextKeepsOnlyCorrection() {
        let t = SegmentTracker()
        _ = t.update(key: "a", loc: 0, ctx: [], total: 0)
        _ = t.update(key: "a", loc: 2, ctx: u("no"), total: 2)
        XCTAssertEqual(t.update(key: "a", loc: 3, ctx: u("yes"), total: 3), [])
        XCTAssertEqual(t.flush(), [Commit(text: "yes", newSession: true)])
    }

    func testSlidingWindowAndEmoji() {
        let t = SegmentTracker()
        let base = String(repeating: "a", count: 256)
        _ = t.update(key: "a", loc: 256, ctx: u(base), total: 256)
        let next = u(base + "🙂")
        _ = t.update(key: "a", loc: 258, ctx: Array(next.suffix(256)), total: 258)
        XCTAssertEqual(t.flush(), [Commit(text: "🙂", newSession: true)])
    }

    func testTypingBackspaceAndPause() {
        let t = SegmentTracker()
        XCTAssertEqual(t.update(key: "a", loc: 0, ctx: [], total: 0), [])
        XCTAssertEqual(t.update(key: "a", loc: 1, ctx: u("h"), total: 1), [])
        XCTAssertEqual(t.update(key: "a", loc: 2, ctx: u("hx"), total: 2), [])
        XCTAssertEqual(t.update(key: "a", loc: 1, ctx: u("h"), total: 1), [])       // backspace the typo
        XCTAssertEqual(t.update(key: "a", loc: 2, ctx: u("hi"), total: 2), [])
        XCTAssertEqual(t.flush(), [Commit(text: "hi", newSession: true)])           // pause
        XCTAssertEqual(t.update(key: "a", loc: 3, ctx: u("hi!"), total: 3), [])
        XCTAssertEqual(t.flush(), [Commit(text: "!", newSession: false)])
    }

    func testNewlineCommits() {
        let t = SegmentTracker()
        _ = t.update(key: "a", loc: 0, ctx: [], total: 0)
        _ = t.update(key: "a", loc: 1, ctx: u("k"), total: 1)
        XCTAssertEqual(t.update(key: "a", loc: 2, ctx: u("k\n"), total: 2), [Commit(text: "k\n", newSession: true)])
    }

    func testPasteIsNotTyping() {
        let t = SegmentTracker()
        _ = t.update(key: "a", loc: 0, ctx: [], total: 0)
        _ = t.update(key: "a", loc: 1, ctx: u("a"), total: 1)
        let pasted = "a" + String(repeating: "secret ", count: 5)
        XCTAssertEqual(t.update(key: "a", loc: pasted.utf16.count, ctx: u(pasted), total: pasted.utf16.count),
                       [Commit(text: "a", newSession: true)])
        XCTAssertFalse(t.hasPending)
    }

    func testCursorMoveStartsNewSession() {
        let t = SegmentTracker()
        _ = t.update(key: "a", loc: 5, ctx: u("hello"), total: 5)
        _ = t.update(key: "a", loc: 6, ctx: u("hello!"), total: 6)
        // Arrow left three times: text unchanged, so nothing was deleted.
        XCTAssertEqual(t.update(key: "a", loc: 3, ctx: u("hel"), total: 6), [Commit(text: "!", newSession: true)])
        _ = t.update(key: "a", loc: 4, ctx: u("helX"), total: 7)
        XCTAssertEqual(t.endSession(), [Commit(text: "X", newSession: true)])
    }

    func testFocusChangeCommitsPreviousField() {
        let t = SegmentTracker()
        _ = t.update(key: "a", loc: 0, ctx: [], total: 0)
        _ = t.update(key: "a", loc: 2, ctx: u("ok"), total: 2)
        XCTAssertEqual(t.update(key: "b", loc: 0, ctx: [], total: 0), [Commit(text: "ok", newSession: true)])
    }

    func testScrubber() {
        XCTAssertEqual(Scrubber.scrub("see you at noon"), "see you at noon")
        XCTAssertEqual(Scrubber.scrub("pw is hunter2Hunter! ok"), "pw is \u{1E} ok")
        XCTAssertEqual(Scrubber.scrub("card 4111 1111 1111 1111 thanks"), "card \u{1E} thanks")
        XCTAssertEqual(Scrubber.scrub("card 4111111111111111"), "card \u{1E}")
    }
}
