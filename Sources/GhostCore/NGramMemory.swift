import Foundation

/// On-disk recurring n-gram memory.
///
/// One-off text is never kept as readable prose: its 1..4-gram and clause
/// fingerprints go into a bounded one-way 64-bit hash sketch (`seenOnce`).
/// Once a word sequence recurs (`count >= 2`), it is promoted into `entries`
/// at full arbitrary length (up to 40 words) with exact counts, per-app
/// breakdown, and occurrence timestamps. Explicit `Teach` lines are stored
/// directly even on their first entry.
public struct NGramMemory: Codable, Equatable {
    public struct Entry: Codable, Equatable {
        public var text: String
        public var words: Int
        public var count: Int
        public var apps: [String: Int]
        public var last: Double
        public var taught: Bool
        /// Bounded sample of recent occurrence timestamps (newest last) for
        /// 8-week sparklines and time-range / 5-minute forgetting.
        public var times: [Double]

        public init(text: String, words: Int, count: Int, apps: [String: Int],
                    last: Double, taught: Bool = false, times: [Double] = []) {
            self.text = text
            self.words = words
            self.count = count
            self.apps = apps
            self.last = last
            self.taught = taught
            self.times = times
        }

        mutating func record(bundle: String, ts: Double, surface: String, taught: Bool = false, delta: Int = 1) {
            text = surface
            count += delta
            apps[bundle, default: 0] += delta
            last = max(last, ts)
            if taught { self.taught = true }
            let sec = ts.rounded()
            for _ in 0..<min(delta, 4) { times.append(sec) }
            if times.count > 16 { times.removeFirst(times.count - 16) }
        }
    }

    public static let maxSeenHashes = 32_768
    private static let seenCompactThreshold = 36_864
    public static let maxEntries = 16_000
    public static let maxWords = 40
    /// 36-bit FNV-1a hash: < 5e-7 per-lookup collision rate at 32k hashes,
    /// ~2.7 bytes/hash sorted+delta on disk.
    private static let hashMask: UInt64 = 0x0000_000F_FFFF_FFFF
    private static let binaryMagic: [UInt8] = [0x47, 0x54, 0x47, 0x4D] // "GTGM"
    private static let binaryVersionV1: UInt8 = 1
    private static let binaryVersion: UInt8 = 2

    /// Keyed by normalized lowercase key (`"\(words):\(normalized)"`).
    public private(set) var entries: [String: Entry] = [:]
    /// Bounded FIFO ring of one-way 36-bit FNV-1a hashes of 1..4-grams seen once.
    public private(set) var seenOrder: [UInt64] = []
    /// Non-persisted fast lookup mirror of `seenOrder`.
    private var seenSet: Set<UInt64> = []
    /// Non-persisted fast lookup of hashes for `entries.keys` to avoid String
    /// allocations on the 90%+ one-off path inside `ingest`.
    private var entryHashes: Set<UInt64> = []

    enum CodingKeys: String, CodingKey { case entries, seenOrder }

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        entries = try c.decodeIfPresent([String: Entry].self, forKey: .entries) ?? [:]
        seenOrder = (try c.decodeIfPresent([UInt64].self, forKey: .seenOrder) ?? []).map { $0 & Self.hashMask }
        seenSet = Set(seenOrder)
        rebuildEntryHashes()
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(entries, forKey: .entries)
        try c.encode(seenOrder, forKey: .seenOrder)
    }

    public static func == (lhs: NGramMemory, rhs: NGramMemory) -> Bool {
        lhs.entries == rhs.entries && lhs.seenSet == rhs.seenSet
    }

    public var storedBytes: Int {
        entries.values.reduce(0) { $0 + $1.text.utf8.count } + seenOrder.count * 3
    }

    private mutating func rebuildEntryHashes() {
        entryHashes.removeAll(keepingCapacity: true)
        entryHashes.reserveCapacity(entries.count)
        for k in entries.keys { entryHashes.insert(Self.hashKey(k)) }
    }

    public var learnedBundles: Set<String> {
        var out = Set<String>()
        for e in entries.values { out.formUnion(e.apps.keys) }
        return out
    }

    public var isEmpty: Bool { entries.isEmpty && seenOrder.isEmpty }

    private static let filler: Set<String> = Set("""
        a an the this that these those it its is are was were be been being am i i'm i'd i'll i've you your you're we we're our they their he she his her me my us them \
        to of in on at by for from with as into about than then so and or but if not no do does did don't doesn't can could would should will may might must have has had having \
        there here what which who when where how why all any some every each other one two able order sort kind way lot lots couple bit more most less much many very just also \
        get got go going make made like want need see look now right through instead rather out up down over again still even only really actually yeah okay ok um uh know think sure \
        le la les un une des du de d'un d'une et ou mais donc que qui quoi ce c'est cette ces ça cela il elle on nous vous ils elles je j'ai tu est sont était être avoir a ont \
        ne pas plus dans sur pour par avec sans en au aux se sa son ses mon ma mes ton ta tout tous toute toutes bien très fait faire peut comme si y qu'il qu'on qu'elle parce
        """.split(whereSeparator: \.isWhitespace).map(String.init))

    private static let asciiPunct: [Bool] = (0..<128).map {
        CharacterSet.punctuationCharacters.contains(UnicodeScalar($0)!)
    }

    private static func norm(_ w: Substring) -> String {
        var bytes = [UInt8]()
        var ascii = true
        for b in w.utf8 {
            if b >= 128 { ascii = false; break }
            bytes.append(b >= 65 && b <= 90 ? b | 32 : b)
        }
        if ascii {
            var lo = 0, hi = bytes.count
            while lo < hi && asciiPunct[Int(bytes[lo])] { lo += 1 }
            while hi > lo && asciiPunct[Int(bytes[hi - 1])] { hi -= 1 }
            if lo == hi { return "" }
            return String(decoding: bytes[lo..<hi], as: UTF8.self)
        }
        return w.lowercased().replacingOccurrences(of: "’", with: "'").trimmingCharacters(in: .punctuationCharacters)
    }

    private static func clean(_ s: String) -> String {
        var t = s
        while let e = t.last, ",;:".contains(e) { t.removeLast() }
        return t
    }

    private static func hashKey(_ key: String) -> UInt64 {
        var h: UInt64 = 14695981039346656037
        for b in key.utf8 { h = (h ^ UInt64(b)) &* 1099511628211 }
        return h & hashMask
    }

    /// Zero-allocation FNV-1a hash matching `hashKey("\(len):" + norms.joined(separator: " "))`.
    @inline(__always)
    private static func hashNorms(_ norms: ArraySlice<String>, len: Int) -> UInt64 {
        var h: UInt64 = 14695981039346656037
        if len >= 10 { h = (h ^ UInt64(48 + len / 10)) &* 1099511628211 }
        h = (h ^ UInt64(48 + len % 10)) &* 1099511628211
        h = (h ^ 58) &* 1099511628211 // ':'
        var first = true
        for w in norms {
            if !first { h = (h ^ 32) &* 1099511628211 } // ' '
            first = false
            for b in w.utf8 { h = (h ^ UInt64(b)) &* 1099511628211 }
        }
        return h & hashMask
    }

    private static func entryKey(for text: String, words: Int) -> String {
        let norms = text.split(whereSeparator: \.isWhitespace).map(Self.norm)
        return "\(words):" + norms.joined(separator: " ")
    }

    // MARK: Compact binary + LZFSE codec (GTGM v2 columnar + front-coded + sorted-delta)

    public func encodeCompact() throws -> Data {
        var raw = [UInt8]()
        raw.reserveCapacity(entries.count * 24 + seenOrder.count * 3 + 1024)

        @inline(__always)
        func writeVarint(_ value: UInt64) {
            var v = value
            while v >= 0x80 {
                raw.append(UInt8((v & 0x7F) | 0x80))
                v >>= 7
            }
            raw.append(UInt8(v))
        }

        // 1. Intern app bundle IDs once so entries reference them by index.
        var bundleToID: [String: UInt16] = [:]
        var bundles: [String] = []
        for e in entries.values {
            for b in e.apps.keys where bundleToID[b] == nil {
                bundleToID[b] = UInt16(bundles.count)
                bundles.append(b)
            }
        }
        writeVarint(UInt64(bundles.count))
        for b in bundles {
            let utf8 = b.utf8
            writeVarint(UInt64(utf8.count))
            raw.append(contentsOf: utf8)
        }

        // 2. Sort entries lexicographically by UTF-8 text for front-coding + LZFSE locality.
        let sortedEntries = entries.values.sorted { $0.text < $1.text }
        var maxLastSec: UInt64 = 0
        for e in sortedEntries {
            let s = UInt64(max(0, e.last.rounded()))
            if s > maxLastSec { maxLastSec = s }
        }
        writeVarint(UInt64(sortedEntries.count))
        writeVarint(maxLastSec)

        // Column 2a: Front-coded UTF-8 text strings.
        var prevUTF8: [UInt8] = []
        for e in sortedEntries {
            let cur = Array(e.text.utf8)
            var prefix = 0
            let lim = min(prevUTF8.count, cur.count)
            while prefix < lim && prevUTF8[prefix] == cur[prefix] { prefix += 1 }
            writeVarint(UInt64(prefix))
            writeVarint(UInt64(cur.count - prefix))
            if prefix < cur.count { raw.append(contentsOf: cur[prefix...]) }
            prevUTF8 = cur
        }

        // Column 2b: Packed flags byte (bits 0..5: words, bit 6: singleApp==count, bit 7: taught).
        for e in sortedEntries {
            let w = UInt8(min(63, max(1, e.words)))
            let singleExact = e.apps.count == 1 && e.apps.first!.value == e.count
            raw.append(w | (singleExact ? 0x40 : 0) | (e.taught ? 0x80 : 0))
        }

        // Column 2c: Occurrence counts (count - 1).
        for e in sortedEntries {
            writeVarint(UInt64(max(0, e.count - 1)))
        }

        // Column 2d: Last-seen timestamp deltas from `maxLastSec`.
        for e in sortedEntries {
            let sec = UInt64(max(0, e.last.rounded()))
            writeVarint(maxLastSec >= sec ? (maxLastSec - sec) : 0)
        }

        // Column 2e: Per-app breakdown (1 byte when singleApp==count).
        for e in sortedEntries {
            if e.apps.count == 1, let only = e.apps.first, only.value == e.count {
                writeVarint(UInt64(bundleToID[only.key] ?? 0))
            } else {
                writeVarint(UInt64(e.apps.count))
                for (b, c) in e.apps {
                    writeVarint(UInt64(bundleToID[b] ?? 0))
                    writeVarint(UInt64(max(0, c)))
                }
            }
        }

        // Column 2f: Recent timestamps (up to 16), consecutive descending deltas from `lastSec`.
        for e in sortedEntries {
            let lastSec = UInt64(max(0, e.last.rounded()))
            let recent = e.times.suffix(16).map { UInt64(max(0, $0.rounded())) }.sorted(by: >)
            writeVarint(UInt64(recent.count))
            var prev = lastSec
            for sec in recent {
                let d = prev >= sec ? (prev - sec) : 0
                writeVarint(d)
                prev = min(prev, sec)
            }
        }

        // 3. Seen-once 36-bit hash sketch split into 2 recency halves, each sorted + delta-coded
        //    as (varint(delta >> 16) stream + raw UInt16(delta & 0xFFFF) stream).
        let trimmed = seenOrder.suffix(Self.maxSeenHashes)
        let mid = trimmed.count / 2
        let halves = [Array(trimmed.prefix(mid)), Array(trimmed.dropFirst(mid))]
        for half in halves {
            var sorted = half.map { $0 & Self.hashMask }
            sorted.sort()
            // Deduplicate in-place
            var unique: [UInt64] = []
            unique.reserveCapacity(sorted.count)
            for h in sorted where unique.last != h { unique.append(h) }
            writeVarint(UInt64(unique.count))
            var deltas: [UInt64] = []
            deltas.reserveCapacity(unique.count)
            var prev: UInt64 = 0
            for h in unique {
                deltas.append(h - prev)
                prev = h
            }
            for d in deltas { writeVarint(d >> 16) }
            for d in deltas {
                raw.append(UInt8(d & 0xFF))
                raw.append(UInt8((d >> 8) & 0xFF))
            }
        }

        let compressed = try (Data(raw) as NSData).compressed(using: .lzfse) as Data
        var out = Data(Self.binaryMagic)
        out.append(Self.binaryVersion)
        out.append(compressed)
        return out
    }

    public static func decodeCompact(_ data: Data) throws -> (memory: NGramMemory, wasLegacyJSON: Bool) {
        if data.count >= 5, Array(data.prefix(4)) == binaryMagic {
            let ver = data[data.startIndex + 4]
            let body = Data(data.dropFirst(5))
            if ver == binaryVersion {
                let payload = try (body as NSData).decompressed(using: .lzfse) as Data
                return (try decodeBinaryV2(payload), false)
            }
            if ver == binaryVersionV1 {
                let payload = try (body as NSData).decompressed(using: .lzfse) as Data
                return (try decodeBinaryV1(payload), true)
            }
        }
        // Backwards-compatible fallback for earlier uncompressed JSON ngrams.gtgrams files.
        var legacy = try JSONDecoder().decode(NGramMemory.self, from: data)
        if legacy.seenOrder.count > maxSeenHashes {
            legacy.seenOrder.removeFirst(legacy.seenOrder.count - maxSeenHashes)
        }
        legacy.seenOrder = legacy.seenOrder.map { $0 & hashMask }
        legacy.seenSet = Set(legacy.seenOrder)
        for k in legacy.entries.keys {
            if let t = legacy.entries[k]?.times, t.count > 16 {
                legacy.entries[k]?.times = Array(t.suffix(16))
            }
        }
        legacy.pruneIfNeeded()
        legacy.rebuildEntryHashes()
        return (legacy, true)
    }

    private static func decodeBinaryV2(_ data: Data) throws -> NGramMemory {
        var offset = 0
        let bytes = [UInt8](data)
        @inline(__always)
        func readVarint() throws -> UInt64 {
            var result: UInt64 = 0, shift: UInt64 = 0
            while offset < bytes.count {
                let b = bytes[offset]; offset += 1
                result |= UInt64(b & 0x7F) << shift
                if b & 0x80 == 0 { return result }
                shift += 7
                if shift >= 64 { throw CocoaError(.coderReadCorrupt) }
            }
            throw CocoaError(.coderReadCorrupt)
        }
        func readString() throws -> String {
            let len = Int(try readVarint())
            guard len >= 0, offset + len <= bytes.count else { throw CocoaError(.coderReadCorrupt) }
            let s = String(decoding: bytes[offset..<(offset + len)], as: UTF8.self)
            offset += len
            return s
        }

        let bundleCount = Int(try readVarint())
        var bundles: [String] = []
        bundles.reserveCapacity(bundleCount)
        for _ in 0..<bundleCount { bundles.append(try readString()) }

        let entryCount = Int(try readVarint())
        let maxLastSec = try readVarint()

        // Column 2a: Front-coded UTF-8 text strings.
        var texts: [String] = []
        texts.reserveCapacity(entryCount)
        var prevUTF8: [UInt8] = []
        for _ in 0..<entryCount {
            let prefix = Int(try readVarint())
            let suffix = Int(try readVarint())
            guard prefix >= 0, prefix <= prevUTF8.count, suffix >= 0, offset + suffix <= bytes.count else {
                throw CocoaError(.coderReadCorrupt)
            }
            var cur: [UInt8] = []
            cur.reserveCapacity(prefix + suffix)
            if prefix > 0 { cur.append(contentsOf: prevUTF8[0..<prefix]) }
            if suffix > 0 { cur.append(contentsOf: bytes[offset..<(offset + suffix)]) }
            offset += suffix
            texts.append(String(decoding: cur, as: UTF8.self))
            prevUTF8 = cur
        }

        // Column 2b: Packed flags.
        guard offset + entryCount <= bytes.count else { throw CocoaError(.coderReadCorrupt) }
        let flagsStart = offset
        offset += entryCount

        // Column 2c: Counts.
        var counts: [Int] = []
        counts.reserveCapacity(entryCount)
        for _ in 0..<entryCount { counts.append(Int(try readVarint()) + 1) }

        // Column 2d: Last-seen timestamps.
        var lasts: [UInt64] = []
        lasts.reserveCapacity(entryCount)
        for _ in 0..<entryCount {
            let d = try readVarint()
            lasts.append(maxLastSec >= d ? (maxLastSec - d) : 0)
        }

        // Column 2e: Apps.
        var appsList: [[String: Int]] = []
        appsList.reserveCapacity(entryCount)
        for i in 0..<entryCount {
            let f = bytes[flagsStart + i]
            if (f & 0x40) != 0 {
                let idx = Int(try readVarint())
                var map: [String: Int] = [:]
                if idx < bundles.count { map[bundles[idx]] = counts[i] }
                appsList.append(map)
            } else {
                let appCount = Int(try readVarint())
                var map: [String: Int] = [:]
                map.reserveCapacity(appCount)
                for _ in 0..<appCount {
                    let idx = Int(try readVarint())
                    let c = Int(try readVarint())
                    if idx < bundles.count { map[bundles[idx]] = c }
                }
                appsList.append(map)
            }
        }

        // Column 2f: Recent timestamps.
        var mem = NGramMemory()
        mem.entries.reserveCapacity(entryCount)
        mem.entryHashes.reserveCapacity(entryCount)
        for i in 0..<entryCount {
            let timeCount = Int(try readVarint())
            var times: [Double] = []
            times.reserveCapacity(timeCount)
            var prev = lasts[i]
            for _ in 0..<timeCount {
                let d = try readVarint()
                let sec = prev >= d ? (prev - d) : 0
                times.append(Double(sec))
                prev = sec
            }
            times.reverse()
            let f = bytes[flagsStart + i]
            let words = Int(f & 0x3F)
            let taught = (f & 0x80) != 0
            let text = texts[i]
            let key = entryKey(for: text, words: words)
            mem.entries[key] = Entry(text: text, words: words, count: counts[i], apps: appsList[i],
                                     last: Double(lasts[i]), taught: taught, times: times)
            mem.entryHashes.insert(hashKey(key))
        }

        // 3. Seen-once 36-bit hash sketch (2 sorted-delta halves).
        for _ in 0..<2 {
            let n = Int(try readVarint())
            var highs: [UInt64] = []
            highs.reserveCapacity(n)
            for _ in 0..<n { highs.append(try readVarint()) }
            guard offset + n * 2 <= bytes.count else { throw CocoaError(.coderReadCorrupt) }
            mem.seenOrder.reserveCapacity(mem.seenOrder.count + n)
            mem.seenSet.reserveCapacity(mem.seenSet.count + n)
            var prev: UInt64 = 0
            for i in 0..<n {
                let lo = UInt64(bytes[offset]) | (UInt64(bytes[offset + 1]) << 8)
                offset += 2
                let h = (prev + ((highs[i] << 16) | lo)) & hashMask
                prev = h
                if mem.seenSet.insert(h).inserted { mem.seenOrder.append(h) }
            }
        }
        return mem
    }

    private static func decodeBinaryV1(_ data: Data) throws -> NGramMemory {
        guard data.count >= 5, Array(data.prefix(4)) == binaryMagic, data[data.startIndex + 4] == binaryVersionV1 else {
            throw CocoaError(.coderReadCorrupt)
        }
        var offset = 5
        let bytes = [UInt8](data)
        func readVarint() throws -> UInt64 {
            var result: UInt64 = 0, shift: UInt64 = 0
            while offset < bytes.count {
                let b = bytes[offset]; offset += 1
                result |= UInt64(b & 0x7F) << shift
                if b & 0x80 == 0 { return result }
                shift += 7
                if shift >= 64 { throw CocoaError(.coderReadCorrupt) }
            }
            throw CocoaError(.coderReadCorrupt)
        }
        func readString() throws -> String {
            let len = Int(try readVarint())
            guard len >= 0, offset + len <= bytes.count else { throw CocoaError(.coderReadCorrupt) }
            let s = String(decoding: bytes[offset..<(offset + len)], as: UTF8.self)
            offset += len
            return s
        }

        let bundleCount = Int(try readVarint())
        var bundles: [String] = []
        bundles.reserveCapacity(bundleCount)
        for _ in 0..<bundleCount { bundles.append(try readString()) }

        var mem = NGramMemory()
        let entryCount = Int(try readVarint())
        mem.entries.reserveCapacity(entryCount)
        for _ in 0..<entryCount {
            let text = try readString()
            guard offset < bytes.count else { throw CocoaError(.coderReadCorrupt) }
            let flags = bytes[offset]; offset += 1
            let taught = (flags & 0x80) != 0
            let words = Int(flags & 0x7F)
            let count = Int(try readVarint())
            let lastSec = try readVarint()

            let appCount = Int(try readVarint())
            var apps: [String: Int] = [:]
            apps.reserveCapacity(appCount)
            for _ in 0..<appCount {
                let idx = Int(try readVarint())
                let c = Int(try readVarint())
                if idx < bundles.count { apps[bundles[idx]] = c }
            }

            let timeCount = Int(try readVarint())
            var times: [Double] = []
            times.reserveCapacity(timeCount)
            for _ in 0..<timeCount {
                let delta = try readVarint()
                let sec = lastSec >= delta ? (lastSec - delta) : lastSec
                times.append(Double(sec))
            }

            let key = entryKey(for: text, words: words)
            mem.entries[key] = Entry(text: text, words: words, count: count, apps: apps,
                                     last: Double(lastSec), taught: taught, times: times)
        }

        let hashCount = Int(try readVarint())
        guard offset + hashCount * 6 <= bytes.count else { throw CocoaError(.coderReadCorrupt) }
        mem.seenOrder.reserveCapacity(min(hashCount, maxSeenHashes))
        mem.seenSet.reserveCapacity(min(hashCount, maxSeenHashes))
        let skip = max(0, hashCount - maxSeenHashes)
        offset += skip * 6
        for _ in skip..<hashCount {
            let h = (UInt64(bytes[offset])
                | (UInt64(bytes[offset + 1]) << 8)
                | (UInt64(bytes[offset + 2]) << 16)
                | (UInt64(bytes[offset + 3]) << 24)
                | (UInt64(bytes[offset + 4]) << 32)
                | (UInt64(bytes[offset + 5]) << 40)) & hashMask
            offset += 6
            if mem.seenSet.insert(h).inserted { mem.seenOrder.append(h) }
        }
        mem.rebuildEntryHashes()
        return mem
    }

    private mutating func markSeen(_ h: UInt64) {
        guard seenSet.insert(h).inserted else { return }
        seenOrder.append(h)
        // Batch eviction with hysteresis so steady-state insertion is amortized O(1).
        if seenOrder.count >= Self.seenCompactThreshold {
            let drop = seenOrder.count - Self.maxSeenHashes
            for old in seenOrder.prefix(drop) { seenSet.remove(old) }
            seenOrder.removeFirst(drop)
        }
    }

    /// Observe scrubbed text: promotes any 1..3-gram and any arbitrary-length
    /// (4..40 word) sequence that has been seen before (`count >= 2`).
    /// One-off sequences only leave one-way 36-bit hashes in `seenOrder`.
    public mutating func ingest(scrubbed text: String, bundle: String, ts: Double, taught: Bool = false) {
        let sec = ts.rounded()
        let clauses = splitClauses(text)
        for clause in clauses {
            let words = clause.words, norms = clause.norms
            let m = words.count
            guard m > 0 else { continue }

            // Explicit Teach lines are promoted immediately at full length.
            if taught {
                let len = min(m, Self.maxWords)
                let key = "\(len):" + norms.prefix(len).joined(separator: " ")
                let surface = Self.clean(words.prefix(len).joined(separator: " "))
                if !surface.isEmpty {
                    if entries[key] != nil {
                        entries[key]!.record(bundle: bundle, ts: ts, surface: surface, taught: true)
                    } else {
                        entries[key] = Entry(text: surface, words: len, count: 1, apps: [bundle: 1],
                                             last: sec, taught: true, times: [sec])
                        entryHashes.insert(Self.hashKey(key))
                    }
                }
            }

            // 1. Track 1-, 2-, and 3-grams via seenOnce -> recurring promotion.
            // Zero heap allocations on the 90%+ one-off path.
            for len in 1...min(3, m) {
                for start in 0...(m - len) {
                    let h = Self.hashNorms(norms[start..<(start + len)], len: len)
                    if !entryHashes.contains(h) && !seenSet.contains(h) {
                        markSeen(h)
                        continue
                    }
                    let key = "\(len):" + norms[start..<(start + len)].joined(separator: " ")
                    let surface = Self.clean(words[start..<(start + len)].joined(separator: " "))
                    guard !surface.isEmpty else { continue }
                    if entries[key] != nil {
                        entries[key]!.record(bundle: bundle, ts: ts, surface: surface, taught: taught)
                    } else if seenSet.contains(h) {
                        entries[key] = Entry(text: surface, words: len, count: 2, apps: [bundle: 2],
                                             last: sec, taught: taught, times: [sec, sec])
                        entryHashes.insert(h)
                    } else {
                        markSeen(h)
                    }
                }
            }

            // 2. Arbitrary-length (4..maxWords) recurring spans:
            // Any contiguous run of 4-grams that have all been seen before (or
            // are already recurring) merges into the maximal recurring sequence
            // of length 4..maxWords — using only 1 hash per 4-gram and zero
            // String allocations when nothing matches.
            guard m >= 4 else { continue }
            let n4 = m - 3
            var matched4 = [Bool](repeating: false, count: n4)
            var fourHashes = [UInt64]()
            fourHashes.reserveCapacity(n4)
            var anyMatch = false
            for start in 0..<n4 {
                let h = Self.hashNorms(norms[start..<(start + 4)], len: 4)
                fourHashes.append(h)
                if seenSet.contains(h) {
                    matched4[start] = true
                    anyMatch = true
                } else if entryHashes.contains(h) {
                    let k = "4:" + norms[start..<(start + 4)].joined(separator: " ")
                    if entries[k] != nil {
                        matched4[start] = true
                        anyMatch = true
                    }
                }
            }
            // Record all unseen 4-gram hashes into seenOnce now (after checking
            // so a phrase repeated inside the SAME message still promotes on its 2nd occurrence).
            var seenInClause = Set<UInt64>()
            for start in 0..<n4 {
                let h = fourHashes[start]
                if !matched4[start] && seenInClause.contains(h) {
                    matched4[start] = true
                    anyMatch = true
                }
                seenInClause.insert(h)
                markSeen(h)
            }
            guard anyMatch else { continue }

            // Merge contiguous runs of matched 4-grams into maximal arbitrary-length spans.
            var i = 0
            while i < n4 {
                guard matched4[i] else { i += 1; continue }
                var j = i
                while j + 1 < n4 && matched4[j + 1] && (j + 1 - i + 4) <= Self.maxWords {
                    j += 1
                }
                let spanStart = i
                let spanLen = j - i + 4
                let spanKey = "\(spanLen):" + norms[spanStart..<(spanStart + spanLen)].joined(separator: " ")
                let surface = Self.clean(words[spanStart..<(spanStart + spanLen)].joined(separator: " "))
                if !surface.isEmpty {
                    if entries[spanKey] != nil {
                        entries[spanKey]!.record(bundle: bundle, ts: ts, surface: surface, taught: taught)
                    } else {
                        entries[spanKey] = Entry(text: surface, words: spanLen, count: 2, apps: [bundle: 2],
                                                 last: sec, taught: taught, times: [sec, sec])
                        entryHashes.insert(Self.hashKey(spanKey))
                    }
                }
                // Also update individual 4-gram counts inside the run so exact "4" tab stays populated.
                if spanLen > 4 {
                    for s in i...j {
                        let k4 = "4:" + norms[s..<(s + 4)].joined(separator: " ")
                        let surf4 = Self.clean(words[s..<(s + 4)].joined(separator: " "))
                        if entries[k4] != nil {
                            entries[k4]!.record(bundle: bundle, ts: ts, surface: surf4, taught: taught)
                        } else {
                            entries[k4] = Entry(text: surf4, words: 4, count: 2, apps: [bundle: 2],
                                                last: sec, taught: taught, times: [sec, sec])
                            entryHashes.insert(fourHashes[s])
                        }
                    }
                }
                i = j + 1
            }
        }
        pruneIfNeeded()
    }

    /// Ingest a legacy `WordCounts` record without inventing cross-row adjacency.
    public mutating func ingest(counts: WordCounts, bundle: String, ts: Double) {
        let sec = ts.rounded()
        counts.forEach { previous, word, n in
            let cleanWord = word.last == "\u{1E}" || word.last == " " ? String(word.dropLast()) : word
            let full = previous.isEmpty ? cleanWord : previous + " " + cleanWord
            let tokens = full.split(whereSeparator: \.isWhitespace)
            let norms = tokens.map(Self.norm)
            guard !tokens.isEmpty, norms.allSatisfy({ !$0.isEmpty }) else { return }
            let len = tokens.count
            let key = "\(len):" + norms.joined(separator: " ")
            let surface = Self.clean(tokens.joined(separator: " "))
            guard !surface.isEmpty else { return }
            if entries[key] != nil {
                entries[key]!.record(bundle: bundle, ts: ts, surface: surface, delta: n)
            } else {
                let h = Self.hashKey(key)
                if n >= 2 || seenSet.contains(h) {
                    let total = seenSet.contains(h) ? n + 1 : n
                    entries[key] = Entry(text: surface, words: len, count: total, apps: [bundle: total],
                                         last: sec, taught: false, times: Array(repeating: sec, count: min(total, 8)))
                    entryHashes.insert(h)
                } else {
                    markSeen(h)
                }
            }
        }
        pruneIfNeeded()
    }

    /// Keep bounded memory by evicting the lowest-value, stalest non-taught entries.
    private mutating func pruneIfNeeded() {
        guard entries.count > Self.maxEntries else { return }
        let target = Self.maxEntries * 4 / 5
        let ranked = entries.sorted { a, b in
            if a.value.taught != b.value.taught { return a.value.taught }
            let sa = Double(a.value.count) * (a.value.words >= 4 ? 2.0 : 1.0)
            let sb = Double(b.value.count) * (b.value.words >= 4 ? 2.0 : 1.0)
            if sa != sb { return sa > sb }
            return a.value.last > b.value.last
        }
        var next: [String: Entry] = [:]
        next.reserveCapacity(target)
        for (k, v) in ranked.prefix(target) { next[k] = v }
        entries = next
        rebuildEntryHashes()
    }

    // MARK: Forgetting

    @discardableResult
    public mutating func forget(phrase: String) -> Int {
        let q = phrase.lowercased().trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return 0 }
        let before = entries.count
        entries = entries.filter { !$0.value.text.lowercased().contains(q) }
        if entries.count != before { rebuildEntryHashes() }
        return before - entries.count
    }

    public mutating func forget(bundle: String) {
        var next: [String: Entry] = [:]
        for (k, var e) in entries {
            guard let removed = e.apps.removeValue(forKey: bundle) else { next[k] = e; continue }
            e.count = max(0, e.count - removed)
            if e.count >= (e.taught ? 1 : 2) && !e.apps.isEmpty { next[k] = e }
        }
        entries = next
        rebuildEntryHashes()
    }

    public mutating func forget(from: Double, to: Double) {
        var next: [String: Entry] = [:]
        for (k, var e) in entries {
            let dropped = e.times.filter { $0 >= from && $0 < to }.count
            if dropped == 0 {
                if e.last >= from && e.last < to && e.times.isEmpty { continue }
                next[k] = e
                continue
            }
            e.times.removeAll { $0 >= from && $0 < to }
            e.count = max(0, e.count - dropped)
            if let newest = e.times.max() { e.last = newest }
            if e.count >= (e.taught ? 1 : 2) { next[k] = e }
        }
        entries = next
        rebuildEntryHashes()
        // Clear one-way sketch on recent forget so forgotten one-offs cannot promote.
        if to >= Date().timeIntervalSince1970 - 60 {
            seenOrder.removeAll()
            seenSet.removeAll()
        }
    }

    public mutating func wipe() {
        entries.removeAll()
        entryHashes.removeAll()
        seenOrder.removeAll()
        seenSet.removeAll()
    }

    public func countContaining(_ phrase: String) -> Int {
        let q = phrase.lowercased().trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return 0 }
        return entries.values.reduce(0) { $0 + ($1.text.lowercased().contains(q) ? 1 : 0) }
    }

    public func contains(_ phrase: String) -> Bool {
        let q = phrase.lowercased().trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return false }
        return entries.values.contains { $0.text.lowercased().contains(q) }
    }

    // MARK: Corpus & UI projections

    /// Populate a live `Corpus` for arbitrary-length ∞-gram recall and GRU hints.
    /// Feeds longest recurring entries first and tracks residual coverage by
    /// 36-bit hash in-place (zero dictionary copies, zero substring String allocs).
    public func populate(_ corpus: Corpus) {
        let ordered = entries.values
            .filter { $0.words >= 2 || $0.taught }
            .sorted { ($0.words, $0.count, $0.last) > ($1.words, $1.count, $1.last) }
        var covered: [String: [UInt64: Int]] = [:]
        for e in ordered {
            let tokens = e.text.split(whereSeparator: \.isWhitespace)
            let norms = tokens.map(Self.norm)
            let selfHash = e.words <= 4 ? Self.hashNorms(norms[0..<norms.count], len: e.words) : 0
            let line = e.text + "\n"
            for (bundle, appCount) in e.apps.sorted(by: { $0.key < $1.key }) {
                let already = e.words <= 4 ? (covered[bundle]?[selfHash] ?? 0) : 0
                let residual = e.taught ? max(1, appCount - already) : (appCount - already)
                guard residual >= (e.taught ? 1 : 2) else { continue }
                let reps = min(residual, 8)
                for _ in 0..<reps {
                    corpus.append(text: line, newSession: true, bundle: bundle, ts: e.last,
                                  source: e.taught ? "teach" : nil, counted: false)
                }
                if tokens.count >= 2 {
                    for len in 2...min(4, tokens.count) {
                        for s in 0...(tokens.count - len) {
                            let h = Self.hashNorms(norms[s..<(s + len)], len: len)
                            covered[bundle, default: [:]][h, default: 0] += residual
                        }
                    }
                }
            }
        }
    }

    /// Build `[NGramRow]` directly from the recurring memory — no re-mining needed.
    public func rows(now: Double = Date().timeIntervalSince1970, perBucket: Int = 120) -> [NGramRow] {
        var out: [NGramRow] = []
        // Pre-index prefix counts for exact P(continuation | context).
        func prefixCount(words: [Substring], split: Int) -> Int {
            let key = "\(split):" + words.prefix(split).map(Self.norm).joined(separator: " ")
            return entries[key]?.count ?? 0
        }
        func contentCount(_ tokens: [Substring]) -> Int {
            tokens.reduce(0) { $0 + (Self.filler.contains(Self.norm($1)) ? 0 : 1) }
        }
        func makeRow(_ e: Entry) -> NGramRow? {
            let tokens = e.text.split(whereSeparator: \.isWhitespace)
            guard !tokens.isEmpty else { return nil }
            let w = tokens.count
            let split = w <= 1 ? 0 : (w == 2 ? 1 : 2)
            let ctx = split == 0 ? "" : tokens.prefix(split).joined(separator: " ")
            let cont = tokens.dropFirst(split).joined(separator: " ")
            guard !cont.isEmpty else { return nil }
            let purity: Double
            if w <= 1 {
                purity = 1
            } else {
                let denom = max(e.count, prefixCount(words: tokens, split: split))
                purity = Double(e.count) / Double(max(1, denom))
            }
            var weeks = [Int](repeating: 0, count: 8)
            for t in e.times {
                let wk = Int((now - t) / 604_800)
                if (0..<8).contains(wk) { weeks[7 - wk] += 1 }
            }
            let apps = e.apps.sorted { ($1.value, $0.key) < ($0.value, $1.key) }.map(\.key)
            return NGramRow(context: ctx, continuation: cont, words: w, count: e.count,
                            purity: min(1, max(0, purity)), apps: apps, weeks: weeks,
                            last: e.last, taught: e.taught)
        }

        // Group entries by length bucket so we keep top rows per length cleanly.
        var byLen: [Int: [NGramRow]] = [:]
        for e in entries.values {
            let tokens = e.text.split(whereSeparator: \.isWhitespace)
            guard !tokens.isEmpty else { continue }
            if e.words == 1 {
                let k = Self.norm(tokens[0])
                guard e.taught || (k.count >= 3 && !Self.filler.contains(k)) else { continue }
            } else if !e.taught {
                let c = contentCount(tokens)
                if e.words == 2 && c == 0 && e.count < 4 { continue }
                if e.words >= 4 && c < 2 && e.words < 5 { continue }
            }
            guard let row = makeRow(e) else { continue }
            if !e.taught && row.words >= 2 && row.purity < 0.08 { continue }
            byLen[row.words, default: []].append(row)
        }

        for (len, list) in byLen {
            let cap = len >= 4 && len <= 12 ? min(perBucket, 60) : perBucket
            let sorted = list.sorted { a, b in
                if a.taught != b.taught { return a.taught }
                if a.score != b.score { return a.score > b.score }
                return (a.count, a.last) > (b.count, b.last)
            }
            out.append(contentsOf: sorted.prefix(cap))
        }
        return out
    }

    private struct Clause { let words: [Substring]; let norms: [String] }

    private func splitClauses(_ text: String) -> [Clause] {
        var out: [Clause] = []
        for line in text.split(whereSeparator: { $0 == "\n" || $0 == "\u{1E}" }) {
            var curW: [Substring] = [], curN: [String] = []
            for token in line.split(whereSeparator: \.isWhitespace) {
                let k = Self.norm(token)
                if k.isEmpty {
                    if !curW.isEmpty { out.append(Clause(words: curW, norms: curN)); curW = []; curN = [] }
                    continue
                }
                curW.append(token); curN.append(k)
                if let e = token.last, ".?!".contains(e) {
                    out.append(Clause(words: curW, norms: curN)); curW = []; curN = []
                }
            }
            if !curW.isEmpty { out.append(Clause(words: curW, norms: curN)) }
        }
        return out
    }
}
