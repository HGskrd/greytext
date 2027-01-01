import Foundation

/// Everything learned, held in memory: one hint index per app, one over all
/// apps, and where and when each stretch of the shared index was written.
public final class Corpus {
    public struct Span {
        public let start: Int
        public let ts: Double
        public let bundle: String
        public let source: String?
        /// In an expanded count row, only the last token is an observation.
        public let counted: Bool
        public init(start: Int, ts: Double, bundle: String, source: String?, counted: Bool = false) {
            self.counted = counted
            self.start = start; self.ts = ts; self.bundle = bundle; self.source = source
        }
    }

    public private(set) var global = HintIndex()
    public private(set) var apps: [String: HintIndex] = [:]
    public private(set) var spans: [Span] = []
    private let maxAppIndexes: Int?
    private var recentApps: [String] = []
    private var hasCounted = false

    public init(maxAppIndexes: Int? = nil) {
        self.maxAppIndexes = maxAppIndexes
    }

    public func append(text: String, newSession: Bool, bundle: String, ts: Double, source: String? = nil, counted: Bool = false) {
        let idx = appIndex(for: bundle)
        if newSession { idx.append(HintSpec.sep); global.append(HintSpec.sep) }
        if counted { hasCounted = true }
        spans.append(Span(start: global.count, ts: ts, bundle: bundle, source: source, counted: counted))
        idx.append(contentsOf: text.utf8)
        global.append(contentsOf: text.utf8)
    }

    private func appIndex(for bundle: String) -> HintIndex {
        if let maxAppIndexes {
            if recentApps.last != bundle {
                recentApps.removeAll { $0 == bundle }
                recentApps.append(bundle)
                if recentApps.count > maxAppIndexes {
                    apps.removeValue(forKey: recentApps.removeFirst())
                }
            }
        }
        if let idx = apps[bundle] { return idx }
        let idx = HintIndex()
        apps[bundle] = idx
        return idx
    }

    public func span(at offset: Int) -> Span? {
        var lo = 0, hi = spans.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if spans[mid].start <= offset { lo = mid + 1 } else { hi = mid }
        }
        return lo > 0 ? spans[lo - 1] : nil
    }

    public func hints(for bundle: String) -> Predictor.HintFn {
        let app = apps[bundle], global = self.global
        return { ctx in
            var slots = HintSlots()
            app?.query(ctx: ctx, source: 0, into: &slots)
            global.query(ctx: ctx, source: 1, into: &slots)
            return slots
        }
    }

    private struct RecallCandidate {
        let index: HintIndex
        let length: Int
        let live: [Int]
        let alpha: Double
    }

    /// Pick the longest supported suffix tier (arbitrary-length ∞-gram) from an index.
    /// Avoids intermediate Set allocations by sorting candidate matches in place.
    private func bestRecall(in index: HintIndex, ctx: [UInt8], stopAtNewline: Bool) -> RecallCandidate? {
        var matches = index.suffixMatches(ctx: ctx, minLen: 5, maxSteps: 512, stopAtNewline: stopAtNewline)
        guard matches.count >= 2 else { return nil }
        matches.sort { $0.len > $1.len }
        let bytes = index.bytes
        var counts = [Int](repeating: 0, count: 256)
        var i = 0
        while i < matches.count {
            let length = matches[i].len
            while i < matches.count && matches[i].len == length { i += 1 }
            let count = min(i, 64)
            let needed = length >= 12 ? 2 : 3
            guard count >= needed else { continue }
            let alpha: Double = length >= 20 ? 0.25 : length >= 12 ? 0.5 : length >= 8 ? 0.75 : 1.0
            if length < 12 {
                var top = 0
                for k in 0..<count {
                    let p = matches[k].pos
                    let b = p < bytes.count ? Int(bytes[p]) : Int(HintSpec.sep)
                    counts[b] += 1
                    if counts[b] > top { top = counts[b] }
                }
                for k in 0..<count {
                    let p = matches[k].pos
                    let b = p < bytes.count ? Int(bytes[p]) : Int(HintSpec.sep)
                    counts[b] = 0
                }
                if Double(top) / Double(count) < 0.8 { continue }
            }
            var live = [Int]()
            live.reserveCapacity(count)
            for k in 0..<count { live.append(matches[k].pos) }
            return RecallCandidate(index: index, length: length, live: live, alpha: alpha)
        }
        return nil
    }

    /// Arbitrary-length (∞-gram) rollout from the longest supported suffix match.
    /// Walks the LZ77 hash chain in microseconds rather than scanning the corpus.
    func recall(ctx: [UInt8], for bundle: String? = nil, floor: Double, maxBytes: Int = 96) -> (out: [UInt8], cums: [Double], goods: [(Int, Double)]) {
        let stopNL = hasCounted
        let appCand = bundle.flatMap { apps[$0] }.flatMap { bestRecall(in: $0, ctx: ctx, stopAtNewline: stopNL) }
        let globCand = bestRecall(in: global, ctx: ctx, stopAtNewline: stopNL)
        let chosen: RecallCandidate?
        switch (appCand, globCand) {
        case let (a?, g?):
            chosen = a.length >= g.length ? a : g
        case let (a?, nil): chosen = a
        case let (nil, g?): chosen = g
        case (nil, nil): chosen = nil
        }
        guard let cand = chosen else { return ([], [], []) }
        let bytes = cand.index.bytes
        var live = cand.live
        var counts = [Int](repeating: 0, count: 256)
        var out: [UInt8] = [], cums: [Double] = [], goods: [(Int, Double)] = [], cum = 1.0
        while live.count >= 2, out.count < maxBytes {
            var best = Int(HintSpec.sep), bestCount = -1
            // Walk newest-first so ties prefer the most recent continuation.
            for p in live {
                let b = p < bytes.count ? Int(bytes[p]) : Int(HintSpec.sep)
                counts[b] += 1
                if counts[b] > bestCount { bestCount = counts[b]; best = b }
            }
            for p in live {
                let b = p < bytes.count ? Int(bytes[p]) : Int(HintSpec.sep)
                counts[b] = 0
            }
            let total = live.count
            let next = cum * (Double(bestCount) / (Double(total) + cand.alpha))
            let before = cum
            let ends = best == 10 || best == Int(HintSpec.sep)
            if (best == 32 || ends), !out.isEmpty, out.last != 32 {
                goods.append((out.count, ends ? before : next))
            }
            if ends || best < 32 || next < floor { break }
            if best == 32 && total < 2 { break }
            // Apply the smoothing discount on the opening step and at real branches,
            // not repeatedly along an unambiguous continuation.
            cum = bestCount == total && !out.isEmpty ? cum : next
            out.append(UInt8(best))
            cums.append(cum)
            var nextLive: [Int] = []
            nextLive.reserveCapacity(bestCount)
            for p in live where p < bytes.count && bytes[p] == UInt8(best) {
                nextLive.append(p + 1)
            }
            live = nextLive
        }
        return (out, cums, goods)
    }

    /// Direct arbitrary-length ∞-gram suggestion without invoking the neural model.
    public func direct(_ ctx: [UInt8], for bundle: String, threshold: Double, tail: Double? = nil, maxBytes: Int = 96) -> Suggestion? {
        let floor = min(threshold, tail ?? threshold)
        let r = recall(ctx: ctx, for: bundle, floor: floor, maxBytes: maxBytes)
        guard let headPos = r.goods.last(where: { $0.1 >= threshold }),
              let endPos = r.goods.last,
              let text = String(bytes: r.out[..<endPos.0], encoding: .utf8),
              !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
              !text.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        var probs: [Double] = [], at = 0, head = 0
        for ch in text {
            at += ch.utf8.count
            probs.append(r.cums[at - 1])
            if at <= headPos.0 { head += 1 }
        }
        guard head > 0 else { return nil }
        return Suggestion(text: text, confidence: headPos.1, probs: probs, head: head)
    }

    /// The model's suggestion, carried on (or, if it has none, replaced) by ∞-gram recall.
    public func complete(_ s: Suggestion?, ctx: [UInt8], for bundle: String? = nil, tau: Double, tail: Double) -> Suggestion? {
        let base = s?.confidence ?? 1, lead = s.map { String($0.text.prefix($0.head)) } ?? ""
        let r = recall(ctx: ctx + Array(lead.utf8), for: bundle, floor: tail / base)
        guard let end = r.goods.last?.0, let more = String(bytes: r.out[..<end], encoding: .utf8),
              !more.unicodeScalars.contains(where: { $0.value < 32 }) else { return s }
        var probs = s.map { Array($0.probs.prefix($0.head)) } ?? [], head = s?.head ?? 0, conf = s?.confidence ?? 0, at = 0
        let sure = r.goods.last(where: { $0.1 * base >= tau })
        for ch in more {
            at += String(ch).utf8.count
            probs.append(r.cums[at - 1] * base)
            if let sure, at <= sure.0 { head += 1 }
        }
        if let sure { conf = sure.1 * base }
        let text = lead + more
        guard head > 0, !text.trimmingCharacters(in: .whitespaces).isEmpty else { return s }
        return Suggestion(text: text, confidence: conf, probs: probs, head: head)
    }

    /// Hybrid suggestion: fast arbitrary-length ∞-gram recall first, falling back
    /// to the hinted GRU (with ∞-gram tail completion) for unseen contexts.
    public func suggest(ctx: [UInt8], for bundle: String, tau: Double, predictor: Predictor?) -> Suggestion? {
        let tail = min(tau, max(0.12, tau * 0.4))
        let directThreshold = predictor == nil ? max(0.55, tau) : max(0.75, tau)
        if let fast = direct(ctx, for: bundle, threshold: directThreshold, tail: tail) {
            return fast.guessing(noFurtherThan: 0.12)
        }
        guard let predictor else { return nil }
        let gruCtx = Array(ctx.suffix(48))
        let base = predictor.suggest(ctx: gruCtx, tau: tau, tail: tail, hints: hints(for: bundle))
        if let base, let extended = complete(base, ctx: ctx, for: bundle, tau: tau, tail: tail) {
            return extended.guessing(noFurtherThan: 0.12)
        }
        return base?.guessing(noFurtherThan: 0.12)
    }

    /// Why a suggestion is there: how often this wording was written, where,
    /// when last, and the matches the model was shown.
    public struct Provenance: Equatable {
        public enum Source: Equatable { case app, allApps, model }
        public let phrase: String
        public let count: Int
        public let topApp: String?
        public let last: Double?
        public let source: Source
        public let ladder: [HintIndex.Rung]
    }

    public func provenance(before: String, text: String, bundle: String) -> Provenance {
        let shown = text.trimmingCharacters(in: .whitespaces)
        let ctx = Array(before.utf8.suffix(64))
        let appLadder = apps[bundle]?.ladder(ctx: ctx) ?? []
        let allLadder = global.ladder(ctx: ctx)
        func reach(_ l: [HintIndex.Rung]) -> Int { l.last(where: { $0.count > 0 })?.length ?? 0 }
        // Three matching bytes is chance; from five on it is the user's own wording.
        let source: Provenance.Source = max(reach(appLadder), reach(allLadder)) < 5 ? .model
            : reach(appLadder) >= reach(allLadder) ? .app : .allApps

        // Look for the longest lead-in (up to three words) seen with this text.
        var leads: [String] = []
        let line = before.split(separator: "\n", omittingEmptySubsequences: false).last.map(String.init) ?? ""
        let starts = line.indices.filter { !line[$0].isWhitespace && ($0 == line.startIndex || line[line.index(before: $0)].isWhitespace) }
        for s in starts.suffix(3) { leads.append(String(line[s...])) }
        for lead in leads {
            let phrase = lead + text
            let needle = Array(phrase.utf8)
            let hits = global.occurrences(of: needle).filter { offset in
                guard span(at: offset)?.counted == true else { return true }
                // A match ending in the context of another token was counted
                // already in the row where it was the observed continuation.
                for byte in global.bytes[(offset + needle.count)...] {
                    if byte == 10 || byte == HintSpec.sep { break }
                    if byte == 32 { return false }
                }
                return true
            }
            guard !hits.isEmpty else { continue }
            var byApp: [String: Int] = [:], last = 0.0
            for h in hits { if let s = span(at: h) { byApp[s.bundle, default: 0] += 1; last = max(last, s.ts) } }
            let top = byApp.max { ($0.value, $1.key) < ($1.value, $0.key) }?.key
            return Provenance(phrase: phrase, count: hits.count, topApp: top, last: last, source: source,
                              ladder: source == .app ? appLadder : allLadder)
        }
        return Provenance(phrase: (leads.count > 1 ? leads[leads.count - 2] : leads.first ?? "") + (leads.isEmpty ? shown : text),
                          count: 0, topApp: nil, last: nil, source: source, ladder: source == .app ? appLadder : allLadder)
    }
}
