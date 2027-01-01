import Foundation

/// A fixed budget of next-byte counts. A row is tagged by a fingerprint of a
/// suffix, never an offset into a copy of the user's writing. Four neighbors
/// compete for space, with repeated contexts surviving one-off ones.
public final class NGramIndex {
    private struct Row {
        var tag: UInt64 = 0
        var total: UInt16 = 0
        var first: UInt8 = 0, second: UInt8 = 0, third: UInt8 = 0
        var a: UInt8 = 0, b: UInt8 = 0, c: UInt8 = 0

        mutating func add(_ byte: UInt8) {
            // Periodic halving weights newer usage and avoids counter overflow.
            if total == 255 {
                total /= 2
                a /= 2; b /= 2; c /= 2
            }
            total += 1
            if first == byte { a += 1 }
            else if second == byte { b += 1 }
            else if third == byte { c += 1 }
            else if c == 0 { third = byte; c = 1 }
            else {
                // Three-counter Misra–Gries. High-entropy contexts get a
                // conservative purity instead of a spuriously confident hint.
                a -= 1; b -= 1; c -= 1
            }
            if c > b { swap(&b, &c); swap(&second, &third) }
            if b > a { swap(&a, &b); swap(&first, &second) }
        }
    }

    private var rows: [Row]
    private let mask: Int
    public var storageBytes: Int { rows.count * MemoryLayout<Row>.stride }

    public init(bits: Int = 17) {
        let n = 1 << min(20, max(4, bits))
        rows = [Row](repeating: Row(), count: n)
        mask = n - 4
    }

    @inline(__always) private func bucket(_ tag: UInt64) -> Int {
        Int(truncatingIfNeeded: ((tag ^ (tag >> 32)) &* 0x9E3779B97F4A7C15) >> 24) & mask
    }

    /// Hash backwards once, emitting all five context orders in a single pass.
    @inline(__always) private static func visit(_ bytes: [UInt8], end: Int, _ body: (Int, UInt64) -> Void) {
        guard end >= HintSpec.minMatch else { return }
        var tag: UInt64 = 14695981039346656037
        var level = 0
        for offset in 1...min(end, HintSpec.maxMatch) {
            tag = (tag ^ UInt64(bytes[end-offset])) &* 1099511628211
            if offset == HintSpec.levels[level] { body(level, tag); level += 1 }
            if bytes[end-offset] == HintSpec.sep || bytes[end-offset] == 10 { break }
        }
    }

    public func learn(_ bytes: [UInt8], startingAt start: Int = 0) {
        guard start >= 0, start < bytes.count else { return }
        for i in start..<bytes.count {
            Self.visit(bytes, end: i) { _, tag in
                let base = bucket(tag)
                var victim = base
                for j in base..<(base+4) {
                    if rows[j].total == 0 || rows[j].tag == tag { victim = j; break }
                    if rows[j].total < rows[victim].total { victim = j }
                }
                if rows[victim].tag != tag {
                    rows[victim] = Row(tag: tag)
                }
                rows[victim].add(bytes[i])
            }
        }
    }

    struct Match {
        let byte: UInt8, count: Int, top: Int, order: Int
        var purity: Double { Double(top) / Double(count) }
    }

    /// Data for the trained model and the direct count-based completion.
    @discardableResult
    func query(_ ctx: [UInt8], source: Int, slots: inout HintSlots) -> Match? {
        var best: Match?
        let levels = HintSpec.levels.count
        Self.visit(ctx, end: ctx.count) { level, tag in
            let base = bucket(tag)
            for i in base..<(base+4) {
                let row = rows[i]
                if row.total == 0 { break }
                guard row.tag == tag, row.a > 0 else { continue }
                let count = Int(row.total), top = Int(row.a)
                let slot = source * levels + level
                let f = slot * HintSpec.nCnt * HintSpec.nPur + HintSpec.countBucket(count) * HintSpec.nPur
                slots.fid[slot] = UInt16(1 + f + HintSpec.purityBucket(top: top, n: count))
                slots.hb[slot] = row.first
                if count >= 2 { best = Match(byte: row.first, count: count, top: top, order: HintSpec.levels[level]) }
                break
            }
        }
        return best
    }
}

/// A bounded per-app table shares the global fallback with every other app.
public final class PersonalModel {
    private let global = NGramIndex()
    private var local: [String: NGramIndex] = [:]
    private var recent: [String] = []
    private var suffix: [UInt8] = []
    private var lastBundle: String?
    public init() {}

    public var storageBytes: Int { local.values.reduce(global.storageBytes) { $0 + $1.storageBytes } }
    public func learn(text: String, newSession: Bool, bundle: String) {
        let prefix: [UInt8] = newSession || bundle != lastBundle ? [HintSpec.sep] : suffix
        let bytes = prefix + text.utf8 + [HintSpec.sep]
        let index = table(for: bundle)
        global.learn(bytes, startingAt: prefix.count)
        index.learn(bytes, startingAt: prefix.count)
        lastBundle = bundle
        suffix = Array(bytes.dropLast().suffix(HintSpec.maxMatch))
    }

    /// Replay counts directly, without inventing adjacency between unrelated
    /// words. The previous token is context only and contributes no extra votes.
    public func learn(counts: WordCounts, bundle: String) {
        let index = table(for: bundle)
        suffix = []
        lastBundle = nil
        counts.forEach { previous, word, count in
            let prefix: [UInt8] = previous.isEmpty ? [HintSpec.sep] : [previous.contains(" ") ? 32 : HintSpec.sep] + (previous + " ").utf8
            let bytes = prefix + word.utf8
            for _ in 0..<min(255, max(0, count)) {
                global.learn(bytes, startingAt: prefix.count)
                index.learn(bytes, startingAt: prefix.count)
            }
        }
    }

    private func table(for bundle: String) -> NGramIndex {
        if recent.last != bundle {
            recent.removeAll { $0 == bundle }
            recent.append(bundle)
            if recent.count > 8 { local.removeValue(forKey: recent.removeFirst()) }
        }
        if let index = local[bundle] { return index }
        let index = NGramIndex(bits: 15)
        local[bundle] = index
        return index
    }

    public func hints(for bundle: String) -> Predictor.HintFn {
        let app = local[bundle], global = self.global
        return { ctx in
            var slots = HintSlots()
            app?.query(ctx, source: 0, slots: &slots)
            global.query(ctx, source: 1, slots: &slots)
            return slots
        }
    }

    /// Count-only rollout for well-supported completions. Never join arbitrary
    /// short suffixes to manufacture a phrase.
    public func direct(_ ctx: [UInt8], for bundle: String, threshold: Double) -> Suggestion? {
        let app = local[bundle]
        var bytes = Array(ctx.suffix(HintSpec.maxMatch)), probs: [Double] = []
        let start = bytes.count
        var end = 0, confidence = 1.0, slots = HintSlots()
        while bytes.count < start + 48 {
            let all = global.query(bytes, source: 1, slots: &slots)
            let here = app?.query(bytes, source: 0, slots: &slots)
            guard var m = all ?? here else { break }
            if let here, (here.order, here.count) > (m.order, m.count) { m = here }
            let boundary = m.byte == 32 || m.byte == 10 || m.byte == HintSpec.sep
            guard m.order >= 5, m.purity >= 0.8 else { break }
            confidence *= m.purity
            if bytes.count == start { confidence *= Double(m.count) / (Double(m.count) + 1) }
            if confidence < threshold { break }
            if boundary && bytes.count > start && bytes.last != 32 { end = bytes.count - start }
            if m.byte < 32 || (boundary && m.count < 3) { break }
            if m.byte == 32 && bytes.last == 32 { break }
            bytes.append(m.byte)
            probs.append(confidence)
        }
        guard end > 0, let text = String(bytes: bytes[start..<(start + end)], encoding: .utf8),
              !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
        var position = 0
        let scores = text.map { ch -> Double in position += ch.utf8.count; return probs[position - 1] }
        return Suggestion(text: text, confidence: scores.last!, probs: scores, head: scores.count)
    }

    public func suggest(ctx: [UInt8], for bundle: String, tau: Double, predictor: Predictor?) -> Suggestion? {
        if let fast = direct(ctx, for: bundle, threshold: max(0.75, tau)) { return fast }
        let ctx = Array(ctx.suffix(48))
        let tail = min(tau, max(0.12, tau * 0.4))
        return predictor?.suggest(ctx: ctx, tau: tau, tail: tail, hints: hints(for: bundle))?.guessing(noFurtherThan: 0.12)
    }
}
