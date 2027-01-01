import Foundation
import CryptoKit
import GhostCore

struct TypedRecord: Codable, Equatable {
    let ts: Double
    let bundle: String
    let newSession: Bool
    let text: String
    /// How the text arrived, when it was not typed: see `Source`.
    var source: String? = nil
    // Older entries and explicit Teach lines have exact text. New passive
    // observations hold only an unordered histogram, including for dictation.
    var counts: WordCounts? = nil
    var byteCount: Int { counts?.byteCount ?? text.utf8.count }

    func contains(_ phrase: String) -> Bool {
        counts?.contains(phrase) ?? (text.range(of: phrase, options: .caseInsensitive) != nil)
    }

    /// The inspector never joins unrelated n-grams. Each distinct transition
    /// is a separate line, repeated by its observed frequency for the miner.
    var inspectionText: String {
        guard let counts else { return text }
        var result = ""
        counts.forEach { previous, word, n in
            let ending = word.last == "\u{1E}" ? "\u{1E}\n" : "\n"
            let gram = (previous.isEmpty ? "" : previous + " ") + word.dropLast() + ending
            result += String(repeating: gram, count: n)
        }
        return result
    }

    enum Source { static let dictation = "dictation", teach = "teach" }
}

enum StoreError: LocalizedError {
    case noEnclave, unreadableKey, locked, recordMissing, unreadableRecords

    var errorDescription: String? {
        switch self {
        case .noEnclave: return "This Mac has no Secure Enclave to keep the encryption key in."
        case .unreadableKey: return "The encryption key is missing or damaged. Nothing was changed."
        case .locked: return "Unlock Storage to inspect or delete saved text."
        case .recordMissing: return "That record is no longer in the store. Refresh the history."
        case .unreadableRecords: return "Some saved records could not be read. Nothing was deleted."
        }
    }
}

/// Append-only, encrypted log of committed typing, one file per app.
///
/// Every record is sealed with AES-256-GCM. The key is
/// sealed by the Secure Enclave and opened with Touch ID: see `TouchIDKey`. File names are an HMAC of the bundle id, so the folder does
/// not reveal which apps you type in.
final class SecureStore {
    private let key: SymmetricKey
    private let dir: URL
    private var validatedEnds: [URL: UInt64] = [:]
    /// The older "store" and "store-2" folders belong to keys in the login
    /// Keychain that later builds cannot open. They are left untouched.
    private static let folder = "store-3"

    /// Opens the user's store. Waits for Touch ID, so keep it off the main thread.
    static func unlock() throws -> SecureStore {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Greytext/\(folder)", isDirectory: true)
        return try SecureStore(directory: dir, key: TouchIDKey.loadOrCreate(in: dir))
    }

    init(directory: URL, key: SymmetricKey) throws {
        self.key = key
        dir = directory
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    private func file(for bundle: String) -> URL {
        let mac = HMAC<SHA256>.authenticationCode(for: Data(bundle.utf8), using: key)
        let name = mac.prefix(12).map { String(format: "%02x", $0) }.joined()
        return dir.appendingPathComponent(name + ".gtlog")
    }

    private func seal(_ r: TypedRecord) throws -> Data {
        let box = try AES.GCM.seal(try JSONEncoder().encode(r), using: key)
        guard let combined = box.combined else { throw CocoaError(.coderInvalidValue) }
        var framed = Data()
        withUnsafeBytes(of: UInt32(combined.count).littleEndian) { framed.append(contentsOf: $0) }
        framed.append(combined)
        return framed
    }

    func append(_ r: TypedRecord) throws { try append([r], to: r.bundle) }

    /// Many records in one write per app.
    func append(contentsOf records: [TypedRecord]) throws {
        for (bundle, group) in Dictionary(grouping: records, by: \.bundle) { try append(group, to: bundle) }
    }

    private func append(_ records: [TypedRecord], to bundle: String) throws {
        let url = file(for: bundle)
        let data = try records.reduce(into: Data()) { $0.append(try seal($1)) }
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        let fh = try FileHandle(forWritingTo: url)
        defer { try? fh.close() }
        // Remove an incomplete final frame before appending, otherwise all
        // later records would be hidden behind that torn write on reload.
        let current = try fh.seekToEnd()
        if validatedEnds[url] != current {
            let existing = try Data(contentsOf: url, options: .mappedIfSafe)
            var validEnd = 0
            existing.withUnsafeBytes { bytes in
                while bytes.count - validEnd >= 4 {
                    let n = Int(UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: validEnd, as: UInt32.self)))
                    guard n > 0, n <= bytes.count - validEnd - 4 else { break }
                    validEnd += 4 + n
                }
            }
            if validEnd < existing.count { try fh.truncate(atOffset: UInt64(validEnd)) }
            try fh.seekToEnd()
        }
        try fh.write(contentsOf: data)
        validatedEnds[url] = try fh.offset()
    }

    /// Every record, oldest first. A torn final record (crash mid-write) is skipped.
    func loadAll() -> [TypedRecord] {
        (try? readAll(strict: false)) ?? []
    }

    /// Inspection and selective deletion must not silently omit unreadable history.
    func inspect() throws -> [TypedRecord] { try readAll(strict: true) }

    private func readAll(strict: Bool) throws -> [TypedRecord] {
        var all: [TypedRecord] = []
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        for url in files where url.pathExtension == "gtlog" {
            let data: Data
            do { data = try Data(contentsOf: url) }
            catch { if strict { throw error }; continue }
            var i = 0
            while i + 4 <= data.count {
                let n = data.subdata(in: i..<(i + 4)).withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self))) }
                i += 4
                guard n > 0, i + n <= data.count else {
                    if strict { throw StoreError.unreadableRecords }
                    break
                }
                if let box = try? AES.GCM.SealedBox(combined: data.subdata(in: i..<(i + n))),
                   let plain = try? AES.GCM.open(box, using: key),
                   let rec = try? JSONDecoder().decode(TypedRecord.self, from: plain) {
                    all.append(rec)
                } else if strict {
                    throw StoreError.unreadableRecords
                }
                i += n
            }
            if strict, i != data.count { throw StoreError.unreadableRecords }
        }
        return all.sorted { $0.ts < $1.ts }
    }

    func remove(_ record: TypedRecord) throws {
        var records = try inspect()
        guard let index = records.firstIndex(of: record) else { throw StoreError.recordMissing }
        records.remove(at: index)
        // Do not learn a fabricated continuation across the deleted text.
        if let next = records.indices.dropFirst(index).first(where: { records[$0].bundle == record.bundle }) {
            let r = records[next]
            records[next] = TypedRecord(ts: r.ts, bundle: r.bundle, newSession: true, text: r.text, source: r.source, counts: r.counts)
        }
        try rewrite(records)
    }

    /// Replace the whole store with `records` (used by "forget" and by size trimming).
    func rewrite(_ records: [TypedRecord]) throws {
        validatedEnds.removeAll()
        // Prepare every encrypted replacement before touching existing files.
        // Each app log is atomically replaced; a failure never wipes the store.
        var byFile: [URL: Data] = [:]
        for r in records {
            let d = try seal(r)
            byFile[file(for: r.bundle), default: Data()].append(d)
        }
        for (url, data) in byFile {
            try data.write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        // Enumerated URLs and appended URLs can have different base URLs even
        // for the same path. Compare names inside this one store directory.
        let retainedNames = Set(byFile.keys.map(\.lastPathComponent))
        for url in files where url.pathExtension == "gtlog" && !retainedNames.contains(url.lastPathComponent) {
            try FileManager.default.removeItem(at: url)
        }
    }

    func wipe() throws {
        validatedEnds.removeAll()
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        for url in files where ["gtlog", "gtrules", "gtgrams"].contains(url.pathExtension) { try FileManager.default.removeItem(at: url) }
    }

    func removeLegacyLogs() throws {
        validatedEnds.removeAll()
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        for url in files where url.pathExtension == "gtlog" { try FileManager.default.removeItem(at: url) }
    }

    private var memoryURL: URL { dir.appendingPathComponent("ngrams.gtgrams") }

    func loadMemory() throws -> NGramMemory {
        guard FileManager.default.fileExists(atPath: memoryURL.path) else { return NGramMemory() }
        let plain = try AES.GCM.open(try AES.GCM.SealedBox(combined: Data(contentsOf: memoryURL)), using: key)
        let (memory, wasLegacyJSON) = try NGramMemory.decodeCompact(plain)
        // Automatically re-save older uncompressed JSON memory in compact binary+LZFSE format.
        if wasLegacyJSON { try? save(memory) }
        return memory
    }

    func save(_ memory: NGramMemory) throws {
        let payload = try memory.encodeCompact()
        guard let sealed = try AES.GCM.seal(payload, using: key).combined else { throw CocoaError(.coderInvalidValue) }
        try sealed.write(to: memoryURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: memoryURL.path)
    }

    // Pinned and muted phrases quote the user, so they are sealed like typing is.
    private var rulesURL: URL { dir.appendingPathComponent("phrases.gtrules") }

    func loadRules() throws -> PhraseRules {
        guard FileManager.default.fileExists(atPath: rulesURL.path) else { return PhraseRules() }
        let plain = try AES.GCM.open(try AES.GCM.SealedBox(combined: Data(contentsOf: rulesURL)), using: key)
        return try JSONDecoder().decode(PhraseRules.self, from: plain)
    }

    func save(_ rules: PhraseRules) throws {
        guard let sealed = try AES.GCM.seal(JSONEncoder().encode(rules), using: key).combined else { throw CocoaError(.coderInvalidValue) }
        try sealed.write(to: rulesURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: rulesURL.path)
    }
}
