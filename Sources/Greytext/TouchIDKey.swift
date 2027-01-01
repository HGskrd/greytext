import CryptoKit
import Foundation
import LocalAuthentication
import Security

/// The store's encryption key, kept in a file that only this Mac's Secure
/// Enclave can open, and only after a fingerprint (or the Mac's password).
///
/// A random 256-bit store key is sealed to an Enclave key pair. The private half
/// never leaves the chip, so the file is useless elsewhere. Unlike a login
/// Keychain item it is not tied to one build of the app, so rebuilding does not
/// lock it.
struct TouchIDKey: Codable {
    let enclaveKey: Data      // opaque handle; only this Mac's Enclave can use it
    let ephemeral: Data       // public half of the one-time key used for sealing
    let sealed: Data          // the store key, AES-GCM

    static let fileName = "key.gtkey"

    /// The private half: made once, then used to agree on a secret.
    struct Vault {
        var create: () throws -> (handle: Data, publicKey: P256.KeyAgreement.PublicKey)
        var agree: (_ handle: Data, _ with: P256.KeyAgreement.PublicKey) throws -> SharedSecret
    }

    static let enclave = Vault(create: {
        var error: Unmanaged<CFError>?
        guard SecureEnclave.isAvailable else { throw StoreError.noEnclave }
        guard let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                                                           [.privateKeyUsage, .userPresence], &error) else {
            throw error?.takeRetainedValue() ?? StoreError.noEnclave
        }
        let key = try SecureEnclave.P256.KeyAgreement.PrivateKey(accessControl: access)
        return (key.dataRepresentation, key.publicKey)
    }, agree: { handle, other in
        let context = LAContext()
        context.localizedReason = "unlock what it has learned from your typing"
        // Shows the Touch ID sheet and waits for it.
        return try SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: handle, authenticationContext: context)
            .sharedSecretFromKeyAgreement(with: other)
    })

    /// Opens the key in `dir`, making one if the store is new. Making one needs
    /// no fingerprint. A key that exists but does not open is never replaced.
    static func loadOrCreate(in dir: URL, vault: Vault = enclave) throws -> SymmetricKey {
        let url = dir.appendingPathComponent(fileName)
        let files = FileManager.default
        if files.fileExists(atPath: url.path) {
            let saved = try JSONDecoder().decode(TouchIDKey.self, from: Data(contentsOf: url))
            let ephemeral = try P256.KeyAgreement.PublicKey(x963Representation: saved.ephemeral)
            let secret = try vault.agree(saved.enclaveKey, ephemeral)
            let plain = try AES.GCM.open(AES.GCM.SealedBox(combined: saved.sealed), using: wrapping(secret))
            guard plain.count == 32 else { throw StoreError.unreadableKey }
            return SymmetricKey(data: plain)
        }
        let existing = (try? files.contentsOfDirectory(atPath: dir.path)) ?? []
        guard !existing.contains(where: { $0.hasSuffix(".gtlog") || $0.hasSuffix(".gtrules") || $0.hasSuffix(".gtgrams") }) else {
            throw StoreError.unreadableKey   // store without its key: a new key could not read it
        }
        let key = SymmetricKey(size: .bits256)
        let (handle, publicKey) = try vault.create()
        let ephemeral = P256.KeyAgreement.PrivateKey()
        let secret = try ephemeral.sharedSecretFromKeyAgreement(with: publicKey)
        guard let sealed = try AES.GCM.seal(key.withUnsafeBytes { Data($0) }, using: wrapping(secret)).combined else {
            throw StoreError.unreadableKey
        }
        let saved = TouchIDKey(enclaveKey: handle, ephemeral: ephemeral.publicKey.x963Representation, sealed: sealed)
        try files.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(saved).write(to: url, options: .withoutOverwriting)
        try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return key
    }

    private static func wrapping(_ secret: SharedSecret) -> SymmetricKey {
        secret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data(), sharedInfo: Data("app.greytext.store-key".utf8), outputByteCount: 32)
    }
}
