import XCTest
import CryptoKit
import GhostCore
@testable import Greytext

final class AccuracyTests: XCTestCase {
    func testCheckConfirmsOneCharacterWithStableContext() {
        let a = PredictionCheck(key: "a", loc: 3, before: "hey", guess: "🙂")
        XCTAssertEqual(a.compare(key: "a", loc: 3, before: "hey"), .waiting)
        XCTAssertEqual(a.compare(key: "a", loc: 5, before: "hey🙂"), .hit)
        XCTAssertEqual(a.compare(key: "a", loc: 4, before: "hey "), .miss)
        XCTAssertEqual(a.compare(key: "a", loc: 6, before: "heyabc"), .ignore)
        XCTAssertEqual(a.compare(key: "a", loc: 4, before: "HEY!"), .ignore)
        XCTAssertEqual(a.compare(key: "a", loc: 2, before: "he"), .ignore)
        XCTAssertEqual(a.compare(key: "b", loc: 4, before: "hey!"), .ignore)
        let rolling = PredictionCheck(key: "b", loc: 260, before: "hello", guess: nil)
        XCTAssertEqual(rolling.compare(key: "b", loc: 261, before: "ello!"), .silent)
    }

    func testHourlyCountersSurviveRestartAndDoNotCountIgnoredEvents() throws {
        let suite = "GreytextTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = Date()
        let stats = AccuracyLedger(defaults: defaults)
        for outcome in [PredictionCheck.Outcome.ignore, .waiting, .silent, .miss, .hit, .hit] {
            stats.record(outcome, now: now)
        }
        stats.flush()
        let restored = AccuracyLedger(defaults: defaults)
        let report = restored.report(now: now)
        XCTAssertTrue(report.hourly)
        XCTAssertEqual(report.total.eligible, 4)
        XCTAssertEqual(report.total.shown, 3)
        XCTAssertEqual(report.total.misses, 1)
        XCTAssertEqual(report.total.coverage, 0.75)
        XCTAssertEqual(report.total.error, 1.0/3)
        XCTAssertNil(report.bins.first?.error)
        restored.clear()
        XCTAssertNil(AccuracyLedger(defaults: defaults).report(now: now).total.error)
    }

    func testDailyAggregationWeightsTrialsAndPreservesEmptyDays() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 10, day: 26, hour: 18)))
        func date(_ n: Int) -> Date { calendar.date(byAdding: .day, value: -n, to: now)! }
        let bins = [AccuracyBin(start: date(17), eligible: 500, shown: 500, misses: 500),
                    AccuracyBin(start: date(2), eligible: 2, shown: 1, misses: 1),
                    AccuracyBin(start: now, eligible: 10, shown: 9, misses: 0)]
        let report = AccuracyReport(hours: bins, now: now, calendar: calendar)
        XCTAssertFalse(report.hourly)
        XCTAssertEqual(report.bins.count, 14)
        XCTAssertEqual(report.total.error, 0.1)
        XCTAssertEqual(report.bins.last?.error, 0)
        XCTAssertNil(report.bins[12].error)
        XCTAssertEqual(report.bins[11].error, 1)
    }

    func testPassiveTypingAndDictationPersistRecurringNGramsAndMigrateLegacyLogs() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "GreytextTests.\(UUID())"
        let d = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { try? FileManager.default.removeItem(at: dir); d.removePersistentDomain(forName: suite) }
        let key = SymmetricKey(size: .bits256)
        let store = try SecureStore(directory: dir, key: key)
        // Seed a legacy WordCounts record with repeated wording to verify migration.
        try store.append(TypedRecord(ts: 1, bundle: "legacy", newSession: true, text: "",
                                     counts: WordCounts(scrubbed: "alpha beta gamma\nalpha beta gamma")))
        let s = Greytext.Settings(defaults: d)
        let engine = Engine(settings: s, store: store)
        XCTAssertTrue(try store.inspect().isEmpty, "legacy .gtlog should be cleaned after migration")
        XCTAssertTrue(engine.memory.contains("alpha beta gamma"))

        // One-off message must not persist as readable text; repeated phrase does.
        engine.ingest([Commit(text: "transient unique message never repeated\n", newSession: true)], bundle: "a")
        let line = "commit push merge redeploy before noon"
        for i in 0..<3 {
            engine.ingest([Commit(text: line + "\n", newSession: true)], bundle: "a", source: i == 2 ? TypedRecord.Source.dictation : nil)
        }
        engine.teach("separate learned phrase")

        let reopened = try SecureStore(directory: dir, key: key)
        let mem = try reopened.loadMemory()
        XCTAssertFalse(mem.contains("transient unique"), "one-off prose must not be persisted")
        XCTAssertTrue(mem.contains(line))
        XCTAssertTrue(mem.contains("separate learned phrase"))

        let live = Engine(settings: s, store: reopened)
        XCTAssertEqual(live.practise("commit push merge re")?.text, "deploy before noon")
        live.forget(bundle: "a")
        XCTAssertNil(live.practise("commit push merge re"))
        XCTAssertTrue(live.memory.contains("separate learned phrase"))
        s.accuracy.record(.miss)
        live.forget(since: nil)
        XCTAssertTrue(live.memory.isEmpty)
        XCTAssertNil(s.accuracy.report().total.error)
    }

    func testSignoffsComeFromActualEndingsAndNotSortedContexts() {
        let counts = WordCounts(scrubbed: "Best wishes\nBest wishes\nthank you again tomorrow\nthank you again tomorrow")
        let record = TypedRecord(ts: 1, bundle: "a", newSession: true, text: "", counts: counts)
        let archive = Engine.archive([record])
        let miner = PhraseMiner(bytes: archive.global.bytes, spans: archive.spans)
        XCTAssertEqual(miner.signoffs().map(\.text), ["Best wishes"])
        XCTAssertEqual(miner.signoffs().first?.count, 2)
    }

    func testModelWatcherSeesAtomicReplacement() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        let url = dir.appendingPathComponent("model.gtw")
        let watcher = ModelWatcher()
        defer { watcher.stop(); try? FileManager.default.removeItem(at: dir) }
        try Data([1]).write(to: url)
        let ready = expectation(description: "Coalesced model notification")
        watcher.watch(url) { ready.fulfill() }
        try Data([2]).write(to: url, options: .atomic)
        wait(for: [ready], timeout: 3)
    }

    func testAudioMonitorStartsAndStopsWithoutCapturingAudio() throws {
        guard #available(macOS 14.4, *) else { throw XCTSkip() }
        let monitor = MicrophoneMonitor()
        var called = false
        monitor.start { called = true }
        XCTAssertTrue(called)
        print("Core Audio requires polling:", monitor.needsPolling)
        monitor.stop()
        monitor.stop()
    }
}
