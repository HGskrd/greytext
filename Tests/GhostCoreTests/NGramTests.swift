import XCTest
@testable import GhostCore

final class NGramTests: XCTestCase {
    func testOverlappingRowsCountEachOccurrenceOnce() throws {
        let c = Corpus()
        for i in 0..<9 {
            c.append(text: "winter\nwinter garden\nwinter garden " + String(i) + "\n",
                     newSession: true, bundle: "a", ts: Double(i), counted: true)
        }
        let miner = PhraseMiner(bytes: c.global.bytes, spans: c.spans)
        let pair = try XCTUnwrap(miner.phrases().first { $0.text == "winter garden" })
        XCTAssertEqual(pair.count, 9)
        XCTAssertEqual(c.provenance(before: "winter gar", text: "den", bundle: "a").count, 9)
        XCTAssertEqual(c.provenance(before: "win", text: "ter", bundle: "a").count, 9)
    }

    func testCountsStayLocalToCleanLines() throws {
        let input = "alpha beta gamma delta alpha beta gamma delta\nnew line\u{1E}secret boundary"
        let counts = WordCounts(scrubbed: input)
        XCTAssertEqual(counts.wordCount, 12)
        XCTAssertTrue(counts.contains("Alpha beta gamma"))
        XCTAssertFalse(counts.contains("line secret"))
        XCTAssertFalse(counts.contains("delta new"))
        XCTAssertFalse(counts.contains("alpha beta gamma delta"))
        let data = try JSONEncoder().encode(counts)
        XCTAssertNil(data.range(of: Data(input.utf8)))
        XCTAssertEqual(try JSONDecoder().decode(WordCounts.self, from: data), counts)
        XCTAssertEqual(counts.transitions["alpha beta"]?["gamma "], 2)
    }

    func testRepeatedCompletionWithoutWeightsAndCrossAppFallback() throws {
        let model = PersonalModel()
        let ctx = [HintSpec.sep] + Array("commit pu".utf8)
        XCTAssertNil(model.suggest(ctx: ctx, for: "other", tau: 0.05, predictor: nil))
        for _ in 0..<4 { model.learn(counts: WordCounts(scrubbed: "commit push merge redeploy"), bundle: "a") }
        let result = try XCTUnwrap(model.suggest(ctx: ctx, for: "other", tau: 0.05, predictor: nil))
        XCTAssertTrue(result.text.hasPrefix("sh merge"), result.text)
        XCTAssertEqual(result.probs.count, result.text.count)
        XCTAssertFalse(result.text.contains("\u{1E}"))
    }

    func testCountsRespectBudgetAndRemainValidAfterManyRepeats() {
        let model = PersonalModel()
        for i in 0..<60 {
            model.learn(text: "start café 🙂", newSession: true, bundle: "app.\(i)")
        }
        for _ in 0..<600 { model.learn(text: "start café 🙂", newSession: true, bundle: "app.59") }
        let q = model.hints(for: "app.59")(Array("start ca".utf8))
        XCTAssertGreaterThan(q.fid[1], 0)
        XCTAssertEqual(q.hb[1], 102)
        XCTAssertTrue(q.fid.allSatisfy { Int($0) < HintSpec.nFid })
        XCTAssertLessThanOrEqual(model.storageBytes, 6 * 1024 * 1024)
    }

    func testNoByteContextCrossesASecretBoundary() {
        let index = NGramIndex(bits: 10)
        index.learn(Array("abc\u{1E}xyok".utf8))
        var slots = HintSlots()
        index.query(Array("bc\u{1E}xy".utf8), source: 0, slots: &slots)
        XCTAssertEqual(slots.fid[1], 0)
        XCTAssertEqual(slots.hb[0], 111)
    }

    func testCachedRolloutsMatchRecomputationAfterTypingAndBackspace() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "tiny", withExtension: "gtw", subdirectory: "Fixtures"))
        let model = try TinyGRU(contentsOf: url)
        let personal = PersonalModel()
        let p = Predictor(model: model)
        let base = Array("short test".utf8)
        let hints = personal.hints(for: "a")
        let initial = p.suggest(ctx: base, tau: 0, hints: hints)
        let typed = Array((initial?.text ?? "x").utf8.prefix(1))
        let after = p.suggest(ctx: base + typed, tau: 0, hints: hints)
        let slow = Predictor(model: model)
        slow.advance(ctx: base, hints: hints)
        XCTAssertEqual(after, slow.suggest(ctx: base + typed, tau: 0, hints: hints))
        XCTAssertEqual(p.suggest(ctx: base, tau: 0, hints: hints), initial)
    }

    func testArbitraryLengthRecallDisambiguatesSharedLongPrefix() throws {
        let c = Corpus()
        let shared = "Please review the attached quarterly summary "
        let alpha = "for the European engineering team: " + shared + "before Friday afternoon.\n"
        let beta = "for the Pacific operations group: " + shared + "before Monday morning.\n"
        for i in 0..<2 {
            c.append(text: alpha, newSession: true, bundle: "mail", ts: Double(i * 2))
            c.append(text: beta, newSession: true, bundle: "mail", ts: Double(i * 2 + 1))
        }
        // Full 70+ byte context reaches past the shared 45-byte suffix and disambiguates.
        let ctxA = Array(("for the European engineering team: " + shared + "bef").utf8)
        let ctxB = Array(("for the Pacific operations group: " + shared + "bef").utf8)
        let sugA = try XCTUnwrap(c.suggest(ctx: ctxA, for: "mail", tau: 0.5, predictor: nil))
        let sugB = try XCTUnwrap(c.suggest(ctx: ctxB, for: "mail", tau: 0.5, predictor: nil))
        XCTAssertEqual(sugA.text, "ore Friday afternoon.")
        XCTAssertEqual(sugB.text, "ore Monday morning.")
    }

    func testSuffixMatchesNeverCrossSecretBoundary() {
        let idx = HintIndex()
        idx.append(contentsOf: "secret token\u{1E}hello world\n".utf8)
        idx.append(contentsOf: "secret token\u{1E}hello world\n".utf8)
        let ctx = Array("secret token\u{1E}hel".utf8)
        let matches = idx.suffixMatches(ctx: ctx, minLen: 5)
        XCTAssertTrue(matches.isEmpty, "matches must stop at 0x1E redaction boundary")
    }

    func testNGramTableExtractsArbitraryLengthsAndOrders() throws {
        let c = Corpus()
        let longLine = "please let me know if you have any questions about the schedule"
        for i in 0..<4 {
            c.append(text: longLine + "\nBest, Sam\n", newSession: true, bundle: "mail", ts: Double(100 + i))
        }
        for i in 0..<3 {
            c.append(text: "sounds good ship it\n", newSession: true, bundle: "slack", ts: Double(200 + i))
        }
        let rows = NGramTable(bytes: c.global.bytes, spans: c.spans, now: 300).extract()
        let longest = try XCTUnwrap(rows.first { $0.words >= 10 })
        XCTAssertEqual(longest.context, "please let")
        XCTAssertEqual(longest.continuation, "me know if you have any questions about the schedule")
        XCTAssertEqual(longest.words, 12)
        XCTAssertEqual(longest.count, 4)
        XCTAssertEqual(longest.purity, 1.0, accuracy: 1e-9)
        XCTAssertEqual(longest.apps, ["mail"])

        let bi = try XCTUnwrap(rows.first { $0.words == 2 && $0.context == "Best," && $0.continuation == "Sam" })
        XCTAssertEqual(bi.count, 4)
        XCTAssertEqual(bi.purity, 1.0, accuracy: 1e-9)

        let tri = try XCTUnwrap(rows.first { $0.words == 3 && $0.context == "sounds good" && $0.continuation == "ship" })
        XCTAssertEqual(tri.count, 3)

        let uni = try XCTUnwrap(rows.first { $0.words == 1 && $0.continuation == "Sam" })
        XCTAssertEqual(uni.count, 4)
    }

    func testNGramTableDoesNotDoubleCountLegacyWordCountRows() throws {
        let c = Corpus()
        for i in 0..<5 {
            c.append(text: "winter\nwinter garden\nwinter garden path\n",
                     newSession: true, bundle: "a", ts: Double(i), counted: true)
        }
        let rows = NGramTable(bytes: c.global.bytes, spans: c.spans).extract()
        let tri = try XCTUnwrap(rows.first { $0.words == 3 && $0.context == "winter garden" && $0.continuation == "path" })
        XCTAssertEqual(tri.count, 5)
        let bi = try XCTUnwrap(rows.first { $0.words == 2 && $0.context == "winter" && $0.continuation == "garden" })
        XCTAssertEqual(bi.count, 5)
    }

    func testNGramMemoryDropsOneOffProseAndPromotesArbitraryLengthRepeats() throws {
        var mem = NGramMemory()
        mem.ingest(scrubbed: "completely unique one-off private message never repeated", bundle: "mail", ts: 100)
        XCTAssertTrue(mem.entries.isEmpty, "one-off messages must never enter readable entries")
        XCTAssertFalse(mem.seenOrder.isEmpty, "one-way hashes should record first observation")
        let encodedFirst = try JSONEncoder().encode(mem)
        XCTAssertNil(encodedFirst.range(of: Data("private".utf8)), "serialized store must not contain one-off words")

        // Round-trip across restart, then repeat a 10-word clause.
        var restored = try JSONDecoder().decode(NGramMemory.self, from: encodedFirst)
        let clause = "please let me know if you have any questions tomorrow"
        restored.ingest(scrubbed: clause, bundle: "mail", ts: 200)
        XCTAssertFalse(restored.contains("questions tomorrow"), "first sighting stays hash-only")
        restored.ingest(scrubbed: clause, bundle: "mail", ts: 300)
        let promoted = try XCTUnwrap(restored.entries.values.first { $0.words == 10 })
        XCTAssertEqual(promoted.text, clause)
        XCTAssertEqual(promoted.count, 2)

        // Populating Corpus from recurring memory recalls the full clause cleanly.
        let corpus = Corpus()
        restored.populate(corpus)
        let sug = try XCTUnwrap(corpus.suggest(ctx: Array("please let me know if you ".utf8), for: "mail", tau: 0.5, predictor: nil))
        XCTAssertEqual(sug.text, "have any questions tomorrow")

        // Forgetting removes matching entries cleanly.
        restored.forget(phrase: "questions tomorrow")
        XCTAssertFalse(restored.contains("questions tomorrow"))
    }

    func testNGramMemoryCompactCodecRoundTripAndLegacyJSONMigration() throws {
        var mem = NGramMemory()
        mem.ingest(scrubbed: "explicit taught signoff phrase", bundle: "com.apple.mail", ts: 1_700_000_000, taught: true)
        for i in 0..<250 {
            let phrase = "project milestone update number \(i % 40) ready for review tomorrow morning"
            let bundle = i % 3 == 0 ? "com.apple.mail" : "com.tinyspeck.slackmacgap"
            mem.ingest(scrubbed: phrase, bundle: bundle, ts: 1_700_000_100 + Double(i * 37))
        }
        for i in 0..<500 {
            mem.ingest(scrubbed: "unique ephemeral sentence \(i) with alpha\(i) beta\(i)", bundle: "com.apple.Notes", ts: 1_700_100_000 + Double(i))
        }

        let compact = try mem.encodeCompact()
        let json = try JSONEncoder().encode(mem)
        XCTAssertLessThan(compact.count * 5, json.count, "GTGM v2 + LZFSE should be >5x smaller than JSON")

        // Round-trip on both root Data and a non-zero startIndex Data slice.
        let (decoded, wasLegacy) = try NGramMemory.decodeCompact(compact)
        XCTAssertFalse(wasLegacy)
        XCTAssertEqual(decoded, mem)

        let padded = Data([0xAA, 0xBB, 0xCC]) + compact
        let (sliced, wasLegacySlice) = try NGramMemory.decodeCompact(padded.dropFirst(3))
        XCTAssertFalse(wasLegacySlice)
        XCTAssertEqual(sliced, mem)

        // Legacy uncompressed JSON still decodes and flags auto-upgrade.
        let (fromJSON, flaggedLegacy) = try NGramMemory.decodeCompact(json)
        XCTAssertTrue(flaggedLegacy)
        XCTAssertEqual(fromJSON.entries, mem.entries)
        XCTAssertEqual(Set(fromJSON.seenOrder), Set(mem.seenOrder))
    }

    func testNGramMemoryFullScaleSizeAndSpeed() throws {
        var mem = NGramMemory()
        let bundles = ["com.apple.mail", "com.tinyspeck.slackmacgap", "com.t3tools.t3code", "com.apple.Notes", "com.apple.MobileSMS"]
        let verbs = ["please", "could", "would", "let", "check", "review", "deploy", "update", "merge", "verify"]
        let nouns = ["schedule", "branch", "release", "benchmark", "pipeline", "summary", "document", "endpoint", "database", "latency"]
        for i in 0..<2500 {
            let v1 = verbs[i % verbs.count]
            let v2 = verbs[(i / 7) % verbs.count]
            let n1 = nouns[(i / 3) % nouns.count]
            let n2 = nouns[(i / 11) % nouns.count]
            let topic = "item\(i % 500)"
            let line = "\(v1) \(v2) the \(n1) for \(topic) before \(n2) signoff"
            mem.ingest(scrubbed: line, bundle: bundles[i % bundles.count], ts: 1_700_000_000 + Double(i * 120))
        }
        // Add unique one-offs to fill the seen-once sketch near capacity.
        for i in 0..<9000 {
            mem.ingest(scrubbed: "oneoff\(i) transient\(i) context\(i) note\(i)", bundle: bundles[i % bundles.count], ts: 1_700_500_000 + Double(i))
        }

        let t0 = CFAbsoluteTimeGetCurrent()
        let compact = try mem.encodeCompact()
        let t1 = CFAbsoluteTimeGetCurrent()
        let (decoded, _) = try NGramMemory.decodeCompact(compact)
        let t2 = CFAbsoluteTimeGetCurrent()
        let json = try JSONEncoder().encode(mem)
        let t3 = CFAbsoluteTimeGetCurrent()
        let corpus = Corpus(maxAppIndexes: 12)
        decoded.populate(corpus)
        let t4 = CFAbsoluteTimeGetCurrent()

        print(String(format: "NGramMemory benchmark: entries=%d hashes=%d | JSON=%d B -> GTGMv2=%d B (%.1fx smaller) | encode=%.1fms decode=%.1fms jsonEnc=%.1fms populate=%.1fms",
                     mem.entries.count, mem.seenOrder.count, json.count, compact.count,
                     Double(json.count) / Double(max(1, compact.count)),
                     (t1 - t0) * 1000, (t2 - t1) * 1000, (t3 - t2) * 1000, (t4 - t3) * 1000))
        XCTAssertEqual(decoded.entries, mem.entries)
        XCTAssertEqual(Set(decoded.seenOrder), Set(mem.seenOrder.suffix(NGramMemory.maxSeenHashes)))
        XCTAssertLessThan(compact.count * 10, json.count, "Full-scale store should compress >10x vs JSON")
    }
}
