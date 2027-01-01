import XCTest
@testable import Greytext

final class CaptureRefreshSchedulerTests: XCTestCase {
    func testContinuousTypingDoesNotPostponeFirstRead() {
        var queued: [(Double, DispatchWorkItem)] = []
        let scheduler = CaptureRefreshScheduler { queued.append(($0, $1)) }
        var reads = 0
        for _ in 0..<20 { scheduler.request { _ in reads += 1 } }
        XCTAssertEqual(queued.filter { $0.0 == CaptureRefreshScheduler.first }.count, 1)
        let last = queued.last!.1
        var index = queued.count
        queued.first!.1.perform()
        XCTAssertEqual(reads, 1)
        while index < queued.count { queued[index].1.perform(); index += 1 }
        last.perform()
        XCTAssertEqual(reads, 2 + CaptureRefreshScheduler.ramp.count, "only the last key's later reads run")
    }

    func testDelayedRetrySurvivesUnsuccessfulFirstRead() {
        var queued: [DispatchWorkItem] = []
        let scheduler = CaptureRefreshScheduler { _, work in queued.append(work) }
        var attempts: [Bool] = []
        scheduler.request { attempts.append($0) }
        queued[0].perform()
        var index = 2
        while index < queued.count { queued[index].perform(); index += 1 }
        queued[1].perform()
        XCTAssertEqual(attempts, [Bool](repeating: false, count: 1 + CaptureRefreshScheduler.ramp.count) + [true])
    }

    func testConfirmedEditSkipsAllIntermediateRetries() {
        var queued: [DispatchWorkItem] = []
        let scheduler = CaptureRefreshScheduler { _, work in queued.append(work) }
        var attempts: [Bool] = []
        scheduler.request { attempts.append($0); scheduler.landed() }
        queued[0].perform()
        XCTAssertEqual(queued.count, 2)
        queued[1].perform()
        XCTAssertEqual(attempts, [false, true])
    }

    func testPrivacyStopCancelsEveryRead() {
        var queued: [DispatchWorkItem] = []
        let scheduler = CaptureRefreshScheduler { _, work in queued.append(work) }
        scheduler.request { _ in XCTFail("Must not read after a privacy stop") }
        scheduler.cancel()
        XCTAssertTrue(queued.allSatisfy(\.isCancelled))
    }
}
