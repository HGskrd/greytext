import CryptoKit
import LocalAuthentication
import XCTest
@testable import Greytext

final class TouchIDKeyTests: XCTestCase {
    private var dir: URL!
    private var file: URL { dir.appendingPathComponent(TouchIDKey.fileName) }

    override func setUp() { dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString) }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    /// Stands in for the Enclave: the handle is the private key itself.
    private let software = TouchIDKey.Vault(
        create: { let k = P256.KeyAgreement.PrivateKey(); return (k.rawRepresentation, k.publicKey) },
        agree: { try P256.KeyAgreement.PrivateKey(rawRepresentation: $0).sharedSecretFromKeyAgreement(with: $1) })

    private func refusing(_ error: Error) -> TouchIDKey.Vault {
        TouchIDKey.Vault(create: { XCTFail("An existing key must never be replaced"); throw error }, agree: { _, _ in throw error })
    }

    func testSameKeyComesBackAndIsNotStoredInTheClear() throws {
        let made = try TouchIDKey.loadOrCreate(in: dir, vault: software)
        XCTAssertEqual(made, try TouchIDKey.loadOrCreate(in: dir, vault: software))
        let raw = made.withUnsafeBytes { Data($0) }
        XCTAssertFalse(try String(contentsOf: file, encoding: .utf8).contains(raw.base64EncodedString()))
        let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
    }

    func testCancelledFingerprintLeavesTheKeyAlone() throws {
        _ = try TouchIDKey.loadOrCreate(in: dir, vault: software)
        let before = try Data(contentsOf: file)
        XCTAssertThrowsError(try TouchIDKey.loadOrCreate(in: dir, vault: refusing(LAError(.userCancel))))
        XCTAssertEqual(try Data(contentsOf: file), before)
    }

    func testDamagedKeyFileIsNotReplaced() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("junk".utf8).write(to: file)
        XCTAssertThrowsError(try TouchIDKey.loadOrCreate(in: dir, vault: refusing(LAError(.userCancel))))
        XCTAssertEqual(try Data(contentsOf: file), Data("junk".utf8))
    }

    func testTextWithoutItsKeyDoesNotGetANewOne() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data([1]).write(to: dir.appendingPathComponent("a.gtlog"))
        XCTAssertThrowsError(try TouchIDKey.loadOrCreate(in: dir, vault: software))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testNGramMemoryWithoutItsKeyDoesNotGetANewOne() throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data([1]).write(to: dir.appendingPathComponent("ngrams.gtgrams"))
        XCTAssertThrowsError(try TouchIDKey.loadOrCreate(in: dir, vault: software))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    /// The real chip: making a key asks for nothing, using it needs the user.
    func testEnclaveKeyIsRefusedWithoutTheUser() throws {
        try XCTSkipUnless(SecureEnclave.isAvailable)
        let (handle, publicKey) = try TouchIDKey.enclave.create()
        let context = LAContext()
        context.interactionNotAllowed = true
        let key = try SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: handle, authenticationContext: context)
        XCTAssertEqual(key.publicKey.rawRepresentation, publicKey.rawRepresentation)
        XCTAssertThrowsError(try key.sharedSecretFromKeyAgreement(with: P256.KeyAgreement.PrivateKey().publicKey))
    }
}
