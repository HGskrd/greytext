import XCTest
import CryptoKit
@testable import Greytext

final class SecureStoreTests: XCTestCase {
    private func store() throws -> (SecureStore, URL) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = try SecureStore(directory: dir, key: SymmetricKey(size: .bits256))
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return (store, dir)
    }

    func testEncryptedRoundTripRewriteAndWipe() throws {
        let (store, dir) = try store()
        let first = TypedRecord(ts: 1, bundle: "test.one", newSession: true, text: "private phrase")
        let second = TypedRecord(ts: 2, bundle: "test.two", newSession: true, text: "another phrase")
        try store.append(first)
        try store.append(second)
        XCTAssertEqual(store.loadAll().map(\.text), [first.text, second.text])
        for url in try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            XCTAssertFalse(url.lastPathComponent.contains("test."))
            XCTAssertNil(try Data(contentsOf: url).range(of: Data("phrase".utf8)))
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
        }
        try store.rewrite([second])
        XCTAssertEqual(store.loadAll().map(\.bundle), ["test.two"])
        try store.wipe()
        XCTAssertTrue(store.loadAll().isEmpty)
    }

    func testInspectReturnsExactTextAndMetadata() throws {
        let (store, _) = try store()
        let record = TypedRecord(ts: 123.25, bundle: "test.editor", newSession: true,
                                 text: "  hello 🙂\nnext\t\u{1E}")
        try store.append(record)
        XCTAssertEqual(try store.inspect(), [record])
    }

    func testRemoveOnlySelectedRecordAndSeparateRemainingSession() throws {
        let (store, _) = try store()
        let before = TypedRecord(ts: 1, bundle: "test.one", newSession: true, text: "before")
        let removed = TypedRecord(ts: 2, bundle: "test.one", newSession: false, text: "delete me")
        let other = TypedRecord(ts: 3, bundle: "test.two", newSession: true, text: "delete me")
        let after = TypedRecord(ts: 4, bundle: "test.one", newSession: false, text: "after")
        for record in [before, removed, other, after] { try store.append(record) }
        try store.remove(removed)
        XCTAssertEqual(try store.inspect(), [before, other,
            TypedRecord(ts: after.ts, bundle: after.bundle, newSession: true, text: after.text)])
    }

    func testMissingRecordDoesNotChangeHistory() throws {
        let (store, _) = try store()
        let record = TypedRecord(ts: 1, bundle: "test.one", newSession: true, text: "keep")
        try store.append(record)
        XCTAssertThrowsError(try store.remove(TypedRecord(ts: 2, bundle: record.bundle, newSession: true, text: record.text)))
        XCTAssertEqual(try store.inspect(), [record])
    }

    func testUnreadableRecordPreventsSelectiveRewrite() throws {
        let (store, dir) = try store()
        let first = TypedRecord(ts: 1, bundle: "test.one", newSession: true, text: "first")
        try store.append(first)
        try store.append(TypedRecord(ts: 2, bundle: "test.one", newSession: false, text: "second"))
        let url = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).first)
        var damaged = try Data(contentsOf: url)
        damaged[damaged.count - 1] ^= 1
        try damaged.write(to: url)
        XCTAssertThrowsError(try store.inspect())
        XCTAssertThrowsError(try store.remove(first))
        XCTAssertEqual(try Data(contentsOf: url), damaged)
    }

    func testDuplicateRecordRemovalDeletesOnlyOneCopy() throws {
        let (store, _) = try store()
        let record = TypedRecord(ts: 1, bundle: "test.one", newSession: true, text: "same")
        try store.append(record)
        try store.append(record)
        try store.remove(record)
        XCTAssertEqual(try store.inspect(), [record])
    }

    func testFailedRewritePreservesExistingRecords() throws {
        let (store, dir) = try store()
        let record = TypedRecord(ts: 1, bundle: "test.one", newSession: true, text: "keep me")
        try store.append(record)
        // A read-only directory forbids atomic replacement, but permits reads.
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path) }
        XCTAssertThrowsError(try store.rewrite([record]))
        XCTAssertEqual(store.loadAll().map(\.text), ["keep me"])
    }

    func testAppendingAfterTornRecordRecoversTheLog() throws {
        let (store, dir) = try store()
        try store.append(TypedRecord(ts: 1, bundle: "test.one", newSession: true, text: "first"))
        let url = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).first)
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data([100, 0, 0, 0, 1, 2]))
        try handle.close()
        try store.append(TypedRecord(ts: 2, bundle: "test.one", newSession: false, text: "second"))
        XCTAssertEqual(store.loadAll().map(\.text), ["first", "second"])
    }

    func testTornLastRecordDoesNotLoseEarlierRecords() throws {
        let (store, dir) = try store()
        try store.append(TypedRecord(ts: 1, bundle: "test.one", newSession: true, text: "keep me"))
        let url = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil).first)
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data([100, 0, 0, 0, 1, 2]))
        try handle.close()
        XCTAssertEqual(store.loadAll().map(\.text), ["keep me"])
    }
}
