import Foundation

/// One row in the inspectable n-gram table: `context → continuation` (or a
/// standalone token when `words == 1`), with exact frequency and conditional
/// continuation probability `purity = P(continuation | context)`.
public struct NGramRow: Identifiable, Equatable {
    public enum Filter: Hashable {
        case all
        case exact(Int)
        case atLeast(Int)

        public var label: String {
            switch self {
            case .all: return "All"
            case .exact(let n): return "\(n)"
            case .atLeast(let n): return "\(n)+"
            }
        }
    }

    public enum Sort: String, CaseIterable {
        case score = "Top"
        case count = "Count"
        case length = "Length"
        case recent = "Recent"
    }

    public var id: String { "\(words):\(context.lowercased())\u{1F}\(continuation.lowercased())" }
    public let context: String
    public let continuation: String
    public let words: Int
    public let count: Int
    /// Conditional probability P(continuation | context) in (0, 1]; 1 for 1-grams.
    public let purity: Double
    public let apps: [String]      // most used first
    public let weeks: [Int]        // uses in each of the last eight weeks, oldest first
    public let last: Double
    public let taught: Bool

    public var text: String { context.isEmpty ? continuation : context + " " + continuation }

    public var score: Double {
        let lenWeight = words <= 1 ? 0.65 : log2(Double(words)) * 1.4
        return Double(count) * lenWeight * (0.35 + purity)
    }

    public init(context: String, continuation: String, words: Int, count: Int,
                purity: Double, apps: [String], weeks: [Int], last: Double, taught: Bool = false) {
        self.context = context
        self.continuation = continuation
        self.words = words
        self.count = count
        self.purity = purity
        self.apps = apps
        self.weeks = weeks
        self.last = last
        self.taught = taught
    }
}

/// Extracts recurring word n-grams of arbitrary length (1..maxWords) directly
/// from the corpus, preserving long recurring clauses alongside 1-, 2-, and 3-grams.
public struct NGramTable {
    public struct Line {
        public let text: String
        public let span: Corpus.Span
    }

    public let lines: [Line]
    let now: Double

    public init(bytes: [UInt8], spans: [Corpus.Span], now: Double = Date().timeIntervalSince1970) {
        self.now = now
        var lines: [Line] = []
        for (i, s) in spans.enumerated() {
            let end = i + 1 < spans.count ? spans[i + 1].start : bytes.count
            guard s.start < end else { continue }
            let text = String(decoding: bytes[s.start..<end], as: UTF8.self)
            if s.counted {
                for row in text.split(separator: "\n") {
                    let body = row.last == "\u{1E}" ? row.dropLast() : row
                    if !body.isEmpty { lines.append(Line(text: String(body), span: s)) }
                }
                continue
            }
            for part in text.split(whereSeparator: { $0 == "\n" || $0 == "\u{1E}" }) {
                let trimmed = part.trimmingCharacters(in: .whitespaces)
                if !trimmed.isEmpty { lines.append(Line(text: trimmed, span: s)) }
            }
        }
        self.lines = lines
    }

    private static let filler: Set<String> = Set("""
        a an the this that these those it its is are was were be been being am i i'm i'd i'll i've you your you're we we're our they their he she his her me my us them \
        to of in on at by for from with as into about than then so and or but if not no do does did don't doesn't can could would should will may might must have has had having \
        there here what which who when where how why all any some every each other one two able order sort kind way lot lots couple bit more most less much many very just also \
        get got go going make made like want need see look now right through instead rather out up down over again still even only really actually yeah okay ok um uh know think sure \
        le la les un une des du de d'un d'une et ou mais donc que qui quoi ce c'est cette ces ça cela il elle on nous vous ils elles je j'ai tu est sont était être avoir a ont \
        ne pas plus dans sur pour par avec sans en au aux se sa son ses mon ma mes ton ta tout tous toute toutes bien très fait faire peut comme si y qu'il qu'on qu'elle parce
        """.split(whereSeparator: \.isWhitespace).map(String.init))

    private static func norm(_ w: Substring) -> String {
        w.lowercased().replacingOccurrences(of: "’", with: "'").trimmingCharacters(in: .punctuationCharacters)
    }

    private func makeRow(context: String, continuation: String, words: Int, purity: Double, uses: [Corpus.Span]) -> NGramRow {
        var weeks = [Int](repeating: 0, count: 8), byApp: [String: Int] = [:], last = 0.0
        var taught = false
        for u in uses {
            let w = Int((now - u.ts) / 604_800)
            if (0..<8).contains(w) { weeks[7 - w] += 1 }
            byApp[u.bundle, default: 0] += 1
            last = max(last, u.ts)
            if u.source == "teach" { taught = true }
        }
        let apps = byApp.sorted { ($1.value, $0.key) < ($0.value, $1.key) }.map(\.key)
        return NGramRow(context: context, continuation: continuation, words: words,
                        count: uses.count, purity: min(1, max(0, purity)),
                        apps: apps, weeks: weeks, last: last, taught: taught)
    }

    /// Extract 1-grams, 2-grams, 3-grams, and arbitrarily long (4..maxWords) n-grams.
    public func extract(minCount: Int = 2, maxWords: Int = 40, perBucket: Int = 120) -> [NGramRow] {
        var ids: [String: Int32] = [:], word: [Int32] = [], surface: [Substring] = [], lineOf: [Int32] = []
        var observed: [Bool] = []
        for (li, l) in lines.enumerated() {
            for w in l.text.split(whereSeparator: \.isWhitespace) {
                observed.append(!l.span.counted || w.endIndex == l.text.endIndex)
                let key = Self.norm(w)
                if key.isEmpty { word.append(-1) } else {
                    let next = Int32(ids.count)
                    word.append(ids[key, default: next]); if ids[key] == nil { ids[key] = next }
                }
                surface.append(w); lineOf.append(Int32(li))
                if let e = w.last, ".?!".contains(e) {
                    word.append(-1); surface.append(""); lineOf.append(Int32(li)); observed.append(false)
                }
            }
            word.append(-1); surface.append(""); lineOf.append(Int32(li)); observed.append(false)
        }
        let n = word.count
        guard n > 1 else { return [] }

        func tally(_ g: [Int32], _ size: Int, length: Int) -> [Int32] {
            var c = [Int32](repeating: 0, count: size)
            for (p, x) in g.enumerated() where x >= 0 && p + length - 1 < n && observed[p + length - 1] {
                c[Int(x)] += 1
            }
            return c
        }

        var gram = word
        var count = tally(word, ids.count, length: 1)
        let unigramCount = count
        var unigramLast = [Int](repeating: -1, count: ids.count)
        for p in 0..<n where word[p] >= 0 && observed[p] { unigramLast[Int(word[p])] = p }

        struct Found { let start: Int; let words: Int; let count: Int; let purity: Double; let id: Int32 }
        var found: [Int: [Found]] = [:], grams: [Int: [Int32]] = [1: word]
        var pairs: [Int32] = [], pairCount: [Int32] = []

        for len in 2...maxWords {
            var table: [Int64: Int32] = [:], next = [Int32](repeating: -1, count: n), lastAt: [Int] = []
            for p in 0..<(n - 1) {
                let a = gram[p], b = p + len - 1 < n ? word[p + len - 1] : -1
                guard a >= 0, b >= 0, gram[p + 1] >= 0,
                      count[Int(a)] >= minCount, count[Int(gram[p + 1])] >= minCount else { continue }
                let key = Int64(a) << 32 | Int64(b)
                if let id = table[key] { next[p] = id; lastAt[Int(id)] = p }
                else { let id = Int32(table.count); table[key] = id; next[p] = id; lastAt.append(p) }
            }
            let c = tally(next, table.count, length: len)
            gram = next; count = c
            if len == 2 { pairs = gram; pairCount = count }
            grams[len] = gram
            found[len] = count.indices.filter { count[$0] >= minCount }.map { idx in
                let p = lastAt[idx]
                let denom = len == 2 ? unigramCount[Int(word[p])] : pairCount[Int(pairs[p])]
                return Found(start: p, words: len, count: Int(count[idx]),
                             purity: Double(count[idx]) / Double(max(1, denom)), id: Int32(idx))
            }
            if !count.contains(where: { $0 >= minCount }) { break }
        }

        // Collapse 4+ fragments that almost always extend into a longer n-gram
        // for the maximal long-sequence list, while retaining exact per-length
        // entries so dedicated length tabs (4, 5, 6, ...) stay populated.
        var maximalLong: [Found] = []
        let maxFoundLen = found.keys.max() ?? 0
        if maxFoundLen >= 4 {
            var pruned = found
            if maxFoundLen >= 5 {
                for len in 5...maxFoundLen {
                    guard let nextG = grams[len], let prevG = grams[len - 1],
                          let nextList = found[len], var shorter = pruned[len - 1] else { continue }
                    var nextCount: [Int32: Int] = [:]
                    for f in nextList { nextCount[f.id] = f.count }
                    var best: [Int32: Int] = [:]
                    for p in 0..<n where nextG[p] >= 0 {
                        guard let k = nextCount[nextG[p]] else { continue }
                        let a = prevG[p], b = p + 1 < n ? prevG[p + 1] : -1
                        if a >= 0 { best[a] = max(best[a, default: 0], k) }
                        if b >= 0 { best[b] = max(best[b, default: 0], k) }
                    }
                    shorter.removeAll { Double(best[$0.id, default: 0]) >= 0.65 * Double($0.count) }
                    pruned[len - 1] = shorter
                }
            }
            maximalLong = pruned.filter { $0.key >= 4 }.values.joined().map { $0 }
        }

        func clean(_ s: String) -> String {
            var t = s
            while let e = t.last, ",;:".contains(e) { t.removeLast() }
            return t
        }
        func contentCount(_ start: Int, _ len: Int) -> Int {
            surface[start..<(start + len)].reduce(0) { $0 + (Self.filler.contains(Self.norm($1)) ? 0 : 1) }
        }
        func buildRow(_ f: Found) -> NGramRow {
            let split = f.words == 2 ? 1 : 2
            let ctx = surface[f.start..<(f.start + split)].joined(separator: " ")
            let cont = clean(surface[(f.start + split)..<(f.start + f.words)].joined(separator: " "))
            var uses: [Corpus.Span] = []
            let g = grams[f.words]!
            for p in 0..<n where g[p] == f.id && p + f.words - 1 < n && observed[p + f.words - 1] {
                uses.append(lines[Int(lineOf[p])].span)
            }
            return makeRow(context: ctx, continuation: cont, words: f.words, purity: f.purity, uses: uses)
        }

        var rows: [NGramRow] = []
        var seenIDs = Set<String>()
        func appendUnique(_ row: NGramRow) {
            if seenIDs.insert(row.id).inserted { rows.append(row) }
        }

        // 1. Maximal long n-grams (4..maxWords): arbitrary-length recurring sequences.
        let longRanked = maximalLong.filter { f in
            f.purity >= 0.08 && (contentCount(f.start, f.words) >= 2 || f.words >= 5)
        }.sorted { a, b in
            let x = Double(a.count) * log2(Double(a.words)) * (0.35 + a.purity)
            let y = Double(b.count) * log2(Double(b.words)) * (0.35 + b.purity)
            return x != y ? x > y : a.words > b.words
        }
        var pickedLong: [(Found, String)] = []
        for f in longRanked {
            if pickedLong.count >= perBucket { break }
            let t = clean(surface[f.start..<(f.start + f.words)].joined(separator: " "))
            let low = t.lowercased()
            let bag = Set(low.split(separator: " "))
            if pickedLong.contains(where: { bag.count > 4 && bag.intersection($0.1.lowercased().split(separator: " ")).count * 10 >= bag.count * 7 }) { continue }
            if pickedLong.contains(where: { $0.1.lowercased().contains(low) || low.contains($0.1.lowercased()) }) { continue }
            pickedLong.append((f, t))
        }
        for (f, _) in pickedLong { appendUnique(buildRow(f)) }

        // 2. Exact per-length n-grams for lengths 4..12 so explicit numeric tabs stay useful.
        if maxFoundLen >= 4 {
            for len in 4...min(12, maxFoundLen) {
                let ranked = (found[len] ?? []).filter { f in
                    f.purity >= 0.08 && (contentCount(f.start, f.words) >= 2 || f.words >= 5)
                }.sorted { a, b in
                    let x = Double(a.count) * (0.35 + a.purity), y = Double(b.count) * (0.35 + b.purity)
                    return x != y ? x > y : a.start > b.start
                }
                for f in ranked.prefix(min(perBucket, 48)) { appendUnique(buildRow(f)) }
            }
        }

        // 3. 3-grams
        let triRanked = (found[3] ?? []).filter { f in
            f.purity >= 0.12 && (contentCount(f.start, 3) >= 1 || f.purity >= 0.5)
        }.sorted { a, b in
            let x = Double(a.count) * (0.35 + a.purity), y = Double(b.count) * (0.35 + b.purity)
            return x != y ? x > y : a.start > b.start
        }
        for f in triRanked.prefix(perBucket) { appendUnique(buildRow(f)) }

        // 4. 2-grams
        let biRanked = (found[2] ?? []).filter { f in
            let c = contentCount(f.start, 2)
            return (c >= 1 && f.purity >= 0.12) || (c == 0 && f.purity >= 0.65 && f.count >= minCount * 2)
        }.sorted { a, b in
            let x = Double(a.count) * (0.35 + a.purity), y = Double(b.count) * (0.35 + b.purity)
            return x != y ? x > y : a.start > b.start
        }
        for f in biRanked.prefix(perBucket) { appendUnique(buildRow(f)) }

        // 5. 1-grams (distinctive personal vocabulary: names, terms, non-filler words)
        let uniMin = max(minCount, 2)
        let uniRanked = unigramCount.indices.compactMap { idx -> (id: Int32, pos: Int, count: Int)? in
            let c = Int(unigramCount[idx])
            let p = unigramLast[idx]
            guard c >= uniMin, p >= 0 else { return nil }
            let k = Self.norm(surface[p])
            guard k.count >= 3, !Self.filler.contains(k) else { return nil }
            return (Int32(idx), p, c)
        }.sorted { a, b in a.count != b.count ? a.count > b.count : a.pos > b.pos }
        for u in uniRanked.prefix(perBucket) {
            var uses: [Corpus.Span] = []
            for p in 0..<n where word[p] == u.id && observed[p] { uses.append(lines[Int(lineOf[p])].span) }
            let token = clean(String(surface[u.pos]))
            if !token.isEmpty {
                appendUnique(makeRow(context: "", continuation: token, words: 1, purity: 1, uses: uses))
            }
        }

        return rows
    }
}
