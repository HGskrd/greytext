import Foundation

/// Constants shared with training/hintspec.py. Change both or neither:
/// the model was trained on hints computed exactly this way.
public enum HintSpec {
    public static let sep: UInt8 = 0x1E
    public static let minMatch = 3
    public static let levels = [3, 5, 8, 12, 20]
    public static let maxMatch = 20
    public static let maxCand = 64
    public static let hashBits = 18
    public static let nCnt = 6
    public static let nPur = 5
    public static let nSrc = 2
    public static let nSlots = 10
    public static let nFid = 301

    static func countBucket(_ n: Int) -> Int {
        if n <= 1 { return 0 }
        if n == 2 { return 1 }
        if n <= 4 { return 2 }
        if n <= 8 { return 3 }
        if n <= 16 { return 4 }
        return 5
    }

    static func purityBucket(top: Int, n: Int) -> Int {
        if top == n { return 4 }
        if top * 10 >= 9 * n { return 3 }
        if top * 10 >= 7 * n { return 2 }
        if top * 10 >= 5 * n { return 1 }
        return 0
    }
}

/// Ten hint slots: five match-length levels for this app, then five for all apps.
/// fid 0 means the slot is empty.
public struct HintSlots: Equatable {
    public var fid = [UInt16](repeating: 0, count: HintSpec.nSlots)
    public var hb = [UInt8](repeating: 0, count: HintSpec.nSlots)
    public init() {}
}

/// LZ77-style hash chain over a byte stream. Appending is O(1), so newly
/// committed typing is searchable immediately. Port of hintspec.py.
public final class HintIndex {
    private var buf: [UInt8] = []
    private var prev: [Int32] = []
    private var head: [Int32]

    public init() {
        head = [Int32](repeating: -1, count: 1 << HintSpec.hashBits)
    }

    public var count: Int { buf.count }
    public var bytes: [UInt8] { buf }

    public struct Rung: Equatable {
        public let length: Int, count: Int, purity: Double
        /// The candidate walk stops at `maxCand`, so larger counts are floors.
        public var capped: Bool { count >= HintSpec.maxCand }
    }

    /// The evidence behind a hint, for display: matches and agreement at each
    /// match length, computed by the same walk as `query`.
    public func ladder(ctx: [UInt8]) -> [Rung] {
        let t = tally(ctx: ctx)
        return HintSpec.levels.indices.map { j in
            Rung(length: HintSpec.levels[j], count: t.tot[j],
                 purity: t.tot[j] == 0 ? 0 : Double(t.topc[j]) / Double(t.tot[j]))
        }
    }

    /// Start offsets of every exact occurrence of `needle`.
    public func occurrences(of needle: [UInt8]) -> [Int] {
        guard !needle.isEmpty, needle.count <= buf.count else { return [] }
        var out: [Int] = []
        buf.withUnsafeBytes { hay in
            needle.withUnsafeBytes { nd in
                var at = 0
                while at + nd.count <= hay.count,
                      let hit = memmem(hay.baseAddress! + at, hay.count - at, nd.baseAddress!, nd.count) {
                    let offset = hay.baseAddress!.distance(to: UnsafeRawPointer(hit))
                    out.append(offset)
                    at = offset + 1
                }
            }
        }
        return out
    }

    /// Walk the 3-byte hash chain for positions whose preceding bytes match `ctx`
    /// for at least `minLen` bytes, with no upper bound on match length.
    /// Never crosses `HintSpec.sep` (session / redaction boundary).
    public func suffixMatches(ctx: [UInt8], minLen: Int = 5, maxSteps: Int = 512,
                              stopAtNewline: Bool = false) -> [(pos: Int, len: Int)] {
        let end = ctx.count, n = buf.count
        guard end >= minLen, minLen >= HintSpec.minMatch, n > HintSpec.minMatch else { return [] }
        var p = Int(head[HintIndex.hash3(ctx[end - 3], ctx[end - 2], ctx[end - 1])])
        var steps = 0
        var out: [(pos: Int, len: Int)] = []
        while p >= 0 && steps < maxSteps {
            steps += 1
            let maxk = min(p, end)
            var k = 0
            while k < maxk {
                let b = buf[p - 1 - k]
                if b != ctx[end - 1 - k] { break }
                k += 1
                if b == HintSpec.sep || (stopAtNewline && b == 10) { break }
            }
            if k >= minLen { out.append((pos: p, len: k)) }
            p = Int(prev[p])
        }
        return out
    }

    @inline(__always)
    private static func hash3(_ b0: UInt8, _ b1: UInt8, _ b2: UInt8) -> Int {
        let key = UInt32(b0) | (UInt32(b1) << 8) | (UInt32(b2) << 16)
        return Int((key &* 2_654_435_761) >> UInt32(32 - HintSpec.hashBits))
    }

    public func append(_ b: UInt8) {
        let n = buf.count
        buf.append(b)
        if n >= HintSpec.minMatch {
            let h = HintIndex.hash3(buf[n - 3], buf[n - 2], buf[n - 1])
            prev.append(head[h])
            head[h] = Int32(n)
        } else {
            prev.append(-1)
        }
    }

    public func append<S: Sequence>(contentsOf bytes: S) where S.Element == UInt8 {
        let extra = bytes.underestimatedCount
        if extra > 0 {
            buf.reserveCapacity(buf.count + extra)
            prev.reserveCapacity(prev.count + extra)
        }
        for b in bytes { append(b) }
    }

    /// Hints for the byte that follows `ctx`. Fills the five slots of `source`
    /// (0 = this app, 1 = all apps). Only the last `maxMatch` bytes matter.
    /// Zero heap allocations on the hot path.
    public func query(ctx: [UInt8], source: Int, into slots: inout HintSlots) {
        let nl = HintSpec.levels.count
        let off = source * nl
        for j in 0..<nl { slots.fid[off + j] = 0; slots.hb[off + j] = 0 }
        let n = buf.count
        let end = ctx.count
        let L = min(end, HintSpec.maxMatch)
        guard L >= HintSpec.minMatch, n > HintSpec.minMatch else { return }
        var p = Int(head[HintIndex.hash3(ctx[end - 3], ctx[end - 2], ctx[end - 1])])
        guard p >= 0 else { return }

        withUnsafeTemporaryAllocation(of: Int32.self, capacity: nl * 256) { counts in
            counts.initialize(repeating: 0)
            var tot0 = 0, tot1 = 0, tot2 = 0, tot3 = 0, tot4 = 0
            var topc0 = 0, topc1 = 0, topc2 = 0, topc3 = 0, topc4 = 0
            var topb0: UInt8 = 0, topb1: UInt8 = 0, topb2: UInt8 = 0, topb3: UInt8 = 0, topb4: UInt8 = 0

            var steps = 0
            while p >= 0 && steps < HintSpec.maxCand {
                steps += 1
                let maxk = min(HintSpec.maxMatch, min(p, L))
                var k = 0
                while k < maxk && buf[p - 1 - k] == ctx[end - 1 - k] { k += 1 }
                if k >= 3 {
                    let nb = buf[p]
                    let nbi = Int(nb)
                    tot0 += 1
                    let c0 = Int(counts[nbi] + 1); counts[nbi] = Int32(c0)
                    if c0 > topc0 { topc0 = c0; topb0 = nb }
                    if k >= 5 {
                        tot1 += 1
                        let c1 = Int(counts[256 + nbi] + 1); counts[256 + nbi] = Int32(c1)
                        if c1 > topc1 { topc1 = c1; topb1 = nb }
                        if k >= 8 {
                            tot2 += 1
                            let c2 = Int(counts[512 + nbi] + 1); counts[512 + nbi] = Int32(c2)
                            if c2 > topc2 { topc2 = c2; topb2 = nb }
                            if k >= 12 {
                                tot3 += 1
                                let c3 = Int(counts[768 + nbi] + 1); counts[768 + nbi] = Int32(c3)
                                if c3 > topc3 { topc3 = c3; topb3 = nb }
                                if k >= 20 {
                                    tot4 += 1
                                    let c4 = Int(counts[1024 + nbi] + 1); counts[1024 + nbi] = Int32(c4)
                                    if c4 > topc4 { topc4 = c4; topb4 = nb }
                                }
                            }
                        }
                    }
                }
                p = Int(prev[p])
            }

            let perLevel = HintSpec.nCnt * HintSpec.nPur
            let srcBase = 1 + source * (nl * perLevel)
            @inline(__always)
            func emit(_ j: Int, _ tot: Int, _ topc: Int, _ topb: UInt8) {
                guard tot > 0 else { return }
                let f = srcBase + j * perLevel
                    + HintSpec.countBucket(tot) * HintSpec.nPur
                    + HintSpec.purityBucket(top: topc, n: tot)
                slots.fid[off + j] = UInt16(f)
                slots.hb[off + j] = topb
            }
            emit(0, tot0, topc0, topb0)
            emit(1, tot1, topc1, topb1)
            emit(2, tot2, topc2, topb2)
            emit(3, tot3, topc3, topb3)
            emit(4, tot4, topc4, topb4)
        }
    }

    private func tally(ctx: [UInt8]) -> (tot: [Int], topc: [Int], topb: [UInt8]) {
        let nl = HintSpec.levels.count
        let n = buf.count
        let end = ctx.count
        let L = min(end, HintSpec.maxMatch)
        if L < HintSpec.minMatch || n <= HintSpec.minMatch {
            return ([Int](repeating: 0, count: nl), [Int](repeating: 0, count: nl), [UInt8](repeating: 0, count: nl))
        }
        var p = Int(head[HintIndex.hash3(ctx[end - 3], ctx[end - 2], ctx[end - 1])])
        if p < 0 {
            return ([Int](repeating: 0, count: nl), [Int](repeating: 0, count: nl), [UInt8](repeating: 0, count: nl))
        }

        var tot = [Int](repeating: 0, count: nl)
        var topc = [Int](repeating: 0, count: nl)
        var topb = [UInt8](repeating: 0, count: nl)

        withUnsafeTemporaryAllocation(of: Int32.self, capacity: nl * 256) { counts in
            counts.initialize(repeating: 0)
            var steps = 0
            while p >= 0 && steps < HintSpec.maxCand {
                steps += 1
                let maxk = min(HintSpec.maxMatch, min(p, L))
                var k = 0
                while k < maxk && buf[p - 1 - k] == ctx[end - 1 - k] { k += 1 }
                if k >= HintSpec.minMatch {
                    let nb = buf[p]
                    for j in 0..<nl {
                        if k < HintSpec.levels[j] { break }
                        tot[j] += 1
                        let ci = j * 256 + Int(nb)
                        counts[ci] += 1
                        if Int(counts[ci]) > topc[j] {   // ties: the more recent byte keeps the top
                            topc[j] = Int(counts[ci])
                            topb[j] = nb
                        }
                    }
                }
                p = Int(prev[p])
            }
        }
        return (tot, topc, topb)
    }
}
