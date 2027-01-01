import XCTest
import CryptoKit
import GhostCore
@testable import Greytext

final class FeatureTests: XCTestCase {
    private func fresh() throws -> (Engine, SecureStore, Greytext.Settings, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let name = "GreytextTests.\(UUID().uuidString)"
        let settings = Greytext.Settings(defaults: try XCTUnwrap(UserDefaults(suiteName: name)))
        addTeardownBlock {
            try? FileManager.default.removeItem(at: dir)
            UserDefaults().removePersistentDomain(forName: name)
        }
        let store = try SecureStore(directory: dir, key: SymmetricKey(size: .bits256))
        return (Engine(settings: settings, store: store), store, settings, dir)
    }

    func testEagernessIsLearnedFastAtFirstAndSharedWithNewApps() throws {
        let (_, _, s, _) = try fresh()
        s.learn(in: "a", accepted: false)
        XCTAssertEqual(s.threshold(for: "a"), 0.05 * pow(1.1, 4), accuracy: 1e-9, "first answers count most")
        XCTAssertEqual(s.threshold(for: "new"), 0.055, accuracy: 1e-9, "an unseen app starts from what others taught")
        for _ in 0..<40 { s.learn(in: "a", accepted: false) }
        XCTAssertEqual(s.threshold(for: "a"), 0.5, accuracy: 1e-9)
        for _ in 0..<20 { s.recordAccept(in: "a", characters: 4) }
        s.learn(in: "a", accepted: true)
        XCTAssertEqual(s.threshold(for: "a"), 0.485, accuracy: 1e-9)
        XCTAssertEqual(s.refusals(in: "a"), 41)
    }

    func testForgettingTextForgetsTheRefusalsThatQuoteIt() throws {
        let (engine, store, _, _) = try fresh()
        engine.teach("please ring the bank")
        engine.updateRules { $0.refuse("ring the bank"); $0.refuse("made up words") }
        engine.forget(from: 0, to: 1)
        XCTAssertEqual(try store.loadRules().refusals.map(\.phrase), ["ring the bank"])
        engine.forget(phrase: "please ring")
        XCTAssertTrue(try store.loadRules().refusals.isEmpty)
    }

    func testSavedKeystrokesCountTheLastSevenDays() throws {
        let (_, _, s, _) = try fresh()
        let now = Date()
        s.recordAccept(in: "a", characters: 8, now: now)
        s.recordAccept(in: "a", characters: 5, now: now.addingTimeInterval(-3 * 86_400))
        s.recordAccept(in: "a", characters: 50, now: now.addingTimeInterval(-9 * 86_400))
        XCTAssertEqual(s.week(now: now).saved, 11)
        XCTAssertEqual(s.week(now: now).accepts, 2)
        XCTAssertEqual(s.accepts(in: "a"), 3)
    }

    func testForgettingASpanAndAPhrase() throws {
        let (_, store, settings, _) = try fresh()
        // Seed legacy raw logs; Engine migrates them into encrypted recurring n-grams and removes raw logs.
        let lines: [(Double, String)] = [
            (100, "keep this habit"), (110, "keep this habit"),
            (200, "drop this stretch"), (210, "drop this stretch"),
            (300, "drop phrase later"), (310, "Drop PHRASE later"),
            (400, "completely unique one-off secret note"),
        ]
        for (ts, t) in lines {
            try store.append(TypedRecord(ts: ts, bundle: "a", newSession: true, text: t))
        }
        let engine = Engine(settings: settings, store: store)
        XCTAssertTrue(try store.inspect().isEmpty, "legacy raw logs should be removed after migration")
        XCTAssertFalse(engine.memory.contains("unique one-off"), "one-off text must not survive migration")
        XCTAssertTrue(engine.memory.contains("keep this habit"))
        XCTAssertTrue(engine.memory.contains("drop this stretch"))

        engine.forget(from: 190, to: 220)
        XCTAssertFalse(engine.memory.contains("drop this stretch"))
        XCTAssertTrue(engine.corpus.global.occurrences(of: Array("drop this stretch".utf8)).isEmpty)
        XCTAssertTrue(engine.memory.contains("keep this habit"))

        engine.forget(phrase: "drop phrase")
        XCTAssertFalse(engine.memory.contains("drop phrase"))
        XCTAssertTrue(try store.loadMemory().contains("keep this habit"))
    }

    func testRulesAreSealedAndSurviveReopening() throws {
        let (engine, store, settings, dir) = try fresh()
        engine.updateRules { $0.mute("private sign-off") }
        let raw = try Data(contentsOf: dir.appendingPathComponent("phrases.gtrules"))
        XCTAssertNil(raw.range(of: Data("private".utf8)))
        XCTAssertEqual(Engine(settings: settings, store: store).rules.muted, ["private sign-off"])
        engine.forget(since: nil)
        XCTAssertTrue(try store.loadRules().muted.isEmpty)
    }

    func testOldRecordsWithoutASourceStillDecode() throws {
        let r = try JSONDecoder().decode(TypedRecord.self, from: Data(#"{"ts":1,"bundle":"a","newSession":true,"text":"x"}"#.utf8))
        XCTAssertNil(r.source)
    }

    func testDictationGateOpensForDictationNotForCalls() {
        var g = DictationGate()
        g.update(owners: ["com.goodsnooze.MacWhisper"], now: 0)
        XCTAssertTrue(g.isListening)
        g.update(owners: [], now: 5)
        XCTAssertTrue(g.isOpen(now: 15), "transcripts arrive after the mic closes")
        XCTAssertFalse(g.isOpen(now: 26))
        g.update(owners: ["us.zoom.xos"], now: 100)
        XCTAssertFalse(g.isOpen(now: 100))
        g.update(owners: ["us.zoom.xos", "com.example.dictation"], now: 101)
        XCTAssertFalse(g.isOpen(now: 101))
        g.update(owners: ["com.google.Chrome.helper"], now: 200)
        g.update(owners: ["com.google.Chrome.helper"], now: 900)
        XCTAssertFalse(g.isOpen(now: 900), "a mic held for ten minutes is a call")
    }

    func testNGramFilterBarAddsPlusOnlyWhenLengthsExceedAvailableWidth() throws {
        let (engine, _, _, _) = try fresh()
        let model = StatusModel(engine: engine)
        // With short 3-word rule, no "+" overflow chip appears.
        engine.updateRules { $0.mute("one two three") }
        model.refresh()
        XCTAssertEqual(model.ngramFilters(forWidth: 330), [.all, .exact(1), .exact(2), .exact(3)])
        // With a 20-word rule, chips fill across the bar and only the final chip gets "+".
        engine.updateRules { $0.mute((1...20).map { "w\($0)" }.joined(separator: " ")) }
        model.refresh()
        let wide = model.ngramFilters(forWidth: 330)
        XCTAssertEqual(wide.first, .all)
        XCTAssertTrue(wide.dropFirst().dropLast().allSatisfy { if case .exact = $0 { return true }; return false })
        if case .atLeast(let cutoff) = wide.last {
            XCTAssertGreaterThan(cutoff, 4)
            XCTAssertLessThan(cutoff, 20)
        } else {
            XCTFail("Expected trailing .atLeast overflow chip, got \(wide)")
        }
    }

    func testSecureStoreAutoCompactsLegacyJSONMemoryOnLoad() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let key = SymmetricKey(size: .bits256)
        let store = try SecureStore(directory: dir, key: key)

        var mem = NGramMemory()
        for i in 0..<200 {
            mem.ingest(scrubbed: "please check quarterly report \(i % 25) before Friday", bundle: "com.apple.mail", ts: 1_700_000_000 + Double(i))
        }
        // Write a legacy uncompressed JSON ngrams.gtgrams sealed with AES-GCM.
        let legacyJSON = try JSONEncoder().encode(mem)
        let sealedLegacy = try XCTUnwrap(AES.GCM.seal(legacyJSON, using: key).combined)
        let url = dir.appendingPathComponent("ngrams.gtgrams")
        try sealedLegacy.write(to: url, options: .atomic)
        let sizeBefore = try Data(contentsOf: url).count

        // Opening via loadMemory() should seamlessly decode and re-save in compact GTGM v2 format.
        let loaded = try store.loadMemory()
        XCTAssertEqual(loaded, mem)
        let sizeAfter = try Data(contentsOf: url).count
        XCTAssertLessThan(sizeAfter * 4, sizeBefore, "Auto-compacted store should be much smaller on disk")

        // Second load reads GTGM v2 directly with zero data loss.
        let reloaded = try store.loadMemory()
        XCTAssertEqual(reloaded, mem)
    }
}
