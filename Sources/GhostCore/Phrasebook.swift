import Foundation

/// Wordings not to offer: told so outright, or learned from being turned down.
public struct PhraseRules: Codable, Equatable {
    public struct Refusal: Codable, Equatable { public var phrase: String; public var count: Int }
    public var muted: [String] = []
    public private(set) var refusals: [Refusal] = []
    /// Turned down this many more times than written: stop offering it.
    public static let limit = 3
    public init() {}

    private static func fold(_ s: String) -> [Character] { s.map { Character($0.lowercased().first.map(String.init) ?? String($0)) } }
    public static func same(_ a: String, _ b: String) -> Bool { fold(a) == fold(b) }

    /// Everything currently withheld.
    public var withheld: [String] { muted + refusals.filter { $0.count >= Self.limit }.map(\.phrase) }
    public func isMuted(_ p: String) -> Bool { muted.contains { Self.same($0, p) } }
    public func isWithheld(_ p: String) -> Bool { withheld.contains { Self.same($0, p) } }

    public mutating func mute(_ p: String) { clear(p); muted.append(p) }
    public mutating func clear(_ p: String) {
        muted.removeAll { Self.same($0, p) }
        refusals.removeAll { Self.same($0.phrase, p) }
    }

    /// The user saw `p` and typed something else or pressed Esc. Single words
    /// are too common to judge this way.
    public mutating func refuse(_ p: String) {
        guard p.count >= 6, p.split(separator: " ").count >= 2 else { return }
        if let i = refusals.firstIndex(where: { Self.same($0.phrase, p) }) { refusals[i].count += 1 }
        else { refusals.append(Refusal(phrase: p, count: 1)) }
        if refusals.count > 400 { refusals.removeFirst(refusals.count - 400) }
    }

    /// The user wrote `text`: any refused phrase in it earns its way back.
    public mutating func wrote(_ text: String) {
        guard !refusals.isEmpty else { return }
        let text = text.lowercased()
        for i in refusals.indices where text.contains(refusals[i].phrase.lowercased()) { refusals[i].count -= 1 }
        refusals.removeAll { $0.count <= 0 }
    }

    /// Refusals quote what was typed, so forgetting text forgets them too.
    public mutating func keepRefusals(where stays: (String) -> Bool) { refusals.removeAll { !stays($0.phrase) } }

    /// How many characters of `text` may be shown without offering a withheld
    /// phrase. A phrase counts as offered once half of it is on screen.
    public func allowed(before: String, text: String) -> Int {
        let blocked = withheld
        guard !blocked.isEmpty else { return text.count }
        let ctx = Self.fold(String(before.suffix(200)))
        let full = ctx + Self.fold(text)
        var limit = text.count
        for phrase in blocked {
            let p = Self.fold(phrase)
            guard p.count >= 2 else { continue }
            for start in full.indices {
                if start > 0, full[start - 1].isLetter || full[start - 1].isNumber { continue }
                var k = 0
                while k < p.count, start + k < full.count, full[start + k] == p[k] { k += 1 }
                let complete = k == p.count, cutOff = start + k == full.count && k * 2 >= p.count
                if (complete || cutOff), start + k > ctx.count { limit = min(limit, max(0, start - ctx.count)) }
            }
        }
        return limit
    }
}

public struct Phrase: Identifiable, Equatable {
    public enum Kind: String, CaseIterable { case phrases = "Phrases", people = "People", signoffs = "Sign-offs" }
    public var id: String { kind.rawValue + text.lowercased() }
    public let text: String
    public let kind: Kind
    public let count: Int
    /// Of the times the first two words were written, the share that went on to this.
    public let purity: Double
    public let apps: [String]      // most used first
    public let weeks: [Int]        // uses in each of the last eight weeks, oldest first
    public let last: Double

    public init(text: String, kind: Kind, count: Int, purity: Double, apps: [String], weeks: [Int], last: Double) {
        self.text = text; self.kind = kind; self.count = count; self.purity = purity
        self.apps = apps; self.weeks = weeks; self.last = last
    }
}

/// Finds the wordings worth showing in a snapshot of the corpus.
public struct PhraseMiner {
    public struct Line { public let text: String; public let span: Corpus.Span; public let closesRecord: Bool }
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
                // Rows are sorted by context, so their order says nothing
                // about sign-offs. Only explicit line ends are candidates.
                for row in text.split(separator: "\n") {
                    let ends = row.last == "\u{1E}"
                    let body = ends ? row.dropLast() : row
                    if !body.isEmpty { lines.append(Line(text: String(body), span: s, closesRecord: ends)) }
                }
                continue
            }
            let parts = text.split(whereSeparator: { $0 == "\n" || $0 == "\u{1E}" })
                .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            for (j, part) in parts.enumerated() { lines.append(Line(text: part, span: s, closesRecord: j >= parts.count - 2)) }
        }
        self.lines = lines
    }

    public func make(text: String, kind: Phrase.Kind, purity: Double, uses: [Corpus.Span]) -> Phrase {
        var weeks = [Int](repeating: 0, count: 8), byApp: [String: Int] = [:], last = 0.0
        for u in uses {
            let w = Int((now - u.ts) / 604_800)
            if (0..<8).contains(w) { weeks[7 - w] += 1 }
            byApp[u.bundle, default: 0] += 1
            last = max(last, u.ts)
        }
        let apps = byApp.sorted { ($1.value, $0.key) < ($0.value, $1.key) }.map(\.key)
        return Phrase(text: text, kind: kind, count: uses.count, purity: purity, apps: apps, weeks: weeks, last: last)
    }

    private static let closers: Set<String> = ["best", "thanks", "thank", "cheers", "regards", "kind", "warm", "warmly", "sincerely",
        "yours", "talk", "love", "xo", "xx", "merci", "cordialement", "bien", "amicalement", "bises", "bisous", "bonne", "belle"]

    public func signoffs(minCount: Int = 2) -> [Phrase] {
        var uses: [String: (text: String, spans: [Corpus.Span])] = [:]
        for l in lines where l.closesRecord && l.text.count >= 4 && l.text.count <= 60 {
            let words = l.text.split(separator: " ")
            guard words.count <= 6, let first = words.first,
                  Self.closers.contains(first.lowercased().trimmingCharacters(in: .punctuationCharacters)) else { continue }
            let key = l.text.lowercased().trimmingCharacters(in: .punctuationCharacters)
            uses[key, default: ("", [])].spans.append(l.span)
            uses[key]!.text = l.text
        }
        return uses.values.filter { $0.spans.count >= minCount }
            .map { make(text: $0.text, kind: .signoffs, purity: 1, uses: $0.spans) }
            .sorted { ($0.count, $0.last) > ($1.count, $1.last) }
    }

    /// Words that carry no phrasing of their own (English and French).
    private static let filler: Set<String> = Set("""
        a an the this that these those it its is are was were be been being am i i'm i'd i'll i've you your you're we we're our they their he she his her me my us them \
        to of in on at by for from with as into about than then so and or but if not no do does did don't doesn't can could would should will may might must have has had having \
        there here what which who when where how why all any some every each other one two able order sort kind way lot lots couple bit more most less much many very just also \
        get got go going make made like want need see look now right through instead rather out up down over again still even only really actually yeah okay ok um uh know think sure \
        le la les un une des du de d'un d'une et ou mais donc que qui quoi ce c'est cette ces ça cela il elle on nous vous ils elles je j'ai tu est sont était être avoir a ont \
        ne pas plus dans sur pour par avec sans en au aux se sa son ses mon ma mes ton ta tout tous toute toutes bien très fait faire peut comme si y qu'il qu'on qu'elle parce
        """.split(whereSeparator: \.isWhitespace).map(String.init))

    /// Recurring word sequences, counted level by level so that only extensions
    /// of already frequent sequences are ever considered.
    public func phrases(minCount: Int = 3, maxWords: Int = 40, limit: Int = 80) -> [Phrase] {
        var ids: [String: Int32] = [:], word: [Int32] = [], surface: [Substring] = [], lineOf: [Int32] = []
        // Each token also appears as context in the next two count rows.
        // Keep those positions for matching, but give each occurrence one vote.
        var observed: [Bool] = []
        for (li, l) in lines.enumerated() {
            for w in l.text.split(whereSeparator: \.isWhitespace) {
                observed.append(!l.span.counted || w.endIndex == l.text.endIndex)
                let key = w.lowercased().trimmingCharacters(in: .punctuationCharacters)
                if key.isEmpty { word.append(-1) } else {
                    let next = Int32(ids.count)
                    word.append(ids[key, default: next]); if ids[key] == nil { ids[key] = next }
                }
                surface.append(w); lineOf.append(Int32(li))
                if let e = w.last, ".?!".contains(e) { word.append(-1); surface.append(""); lineOf.append(Int32(li)); observed.append(false) }
            }
            word.append(-1); surface.append(""); lineOf.append(Int32(li)); observed.append(false)
        }
        let n = word.count
        guard n > 3 else { return [] }
        func tally(_ g: [Int32], _ size: Int, length: Int = 1) -> [Int32] {
            var c = [Int32](repeating: 0, count: size)
            for (p, x) in g.enumerated() where x >= 0 && observed[p + length - 1] { c[Int(x)] += 1 }
            return c
        }
        var gram = word, count = tally(word, ids.count)
        struct Found { let start: Int; let words: Int; let count: Int; let purity: Double; let id: Int32 }
        var found: [Int: [Found]] = [:], grams: [Int: [Int32]] = [:]
        var pairs: [Int32] = [], pairCount: [Int32] = []
        for len in 2...maxWords {
            var table: [Int64: Int32] = [:], next = [Int32](repeating: -1, count: n), firstAt: [Int] = []
            for p in 0..<(n - 1) {
                let a = gram[p], b = p + len - 1 < n ? word[p + len - 1] : -1
                guard a >= 0, b >= 0, gram[p + 1] >= 0, count[Int(a)] >= minCount, count[Int(gram[p + 1])] >= minCount else { continue }
                let key = Int64(a) << 32 | Int64(b)
                if let id = table[key] { next[p] = id; firstAt[Int(id)] = p }
                else { let id = Int32(table.count); table[key] = id; next[p] = id; firstAt.append(p) }
            }
            let c = tally(next, table.count, length: len)
            // A sequence that nearly always continues the same way is a fragment of the longer one.
            if var shorter = found[len - 1] {
                var best = [Int32](repeating: 0, count: count.count)
                for p in 0..<n where next[p] >= 0 {
                    let k = c[Int(next[p])]
                    best[Int(gram[p])] = max(best[Int(gram[p])], k)
                    best[Int(gram[p + 1])] = max(best[Int(gram[p + 1])], k)
                }
                shorter.removeAll { Double(best[Int($0.id)]) >= 0.6 * Double($0.count) }
                found[len - 1] = shorter
            }
            gram = next; count = c
            if len == 2 { pairs = gram; pairCount = count }
            grams[len] = gram
            if len >= 3 || len == 2 {
                found[len] = count.indices.filter { count[$0] >= minCount }.map {
                    let p = firstAt[$0]
                    return Found(start: p, words: len, count: Int(count[$0]),
                                 purity: Double(count[$0]) / Double(max(1, pairCount[Int(pairs[p])])), id: Int32($0))
                }
            }
            if !count.contains(where: { $0 >= minCount }) { break }
        }
        var picked: [(Found, String)] = []
        func text(_ f: Found) -> String {
            var t = surface[f.start..<(f.start + f.words)].joined(separator: " ")
            while let e = t.last, ",;:".contains(e) { t.removeLast() }
            return t
        }
        func content(_ f: Found) -> Int {
            surface[f.start..<(f.start + f.words)].reduce(0) {
                $0 + (Self.filler.contains($1.lowercased().replacingOccurrences(of: "’", with: "'").trimmingCharacters(in: .punctuationCharacters)) ? 0 : 1)
            }
        }
        // Filler earns a place only when it is long enough to be a turn of phrase.
        let ranked = found.values.joined().filter {
            guard $0.purity >= 0.12 else { return false }
            let c = content($0)
            return $0.words == 2 ? c == 2 && $0.count >= minCount * 3 : c >= 2 || (c == 1 && $0.words >= 4) || $0.words >= 5
        }
            .sorted { a, b in
                let x = Double(a.count) * Double(a.words - 1) * (0.4 + a.purity), y = Double(b.count) * Double(b.words - 1) * (0.4 + b.purity)
                return x != y ? x > y : a.start < b.start
            }
        for f in ranked {
            if picked.count >= limit { break }
            let t = text(f), low = t.lowercased()
            // The same long passage must not appear shifted by a word.
            let bag = Set(low.split(separator: " "))
            if picked.contains(where: { bag.count > 4 && bag.intersection($0.1.lowercased().split(separator: " ")).count * 10 >= bag.count * 7 }) { continue }
            if t.count < 10 || picked.contains(where: { $0.1.lowercased().contains(low) || low.contains($0.1.lowercased()) }) { continue }
            picked.append((f, t))
        }
        return picked.map { f, t in
            var uses: [Corpus.Span] = []
            let g = grams[f.words]!
            for p in 0..<n where g[p] == f.id && observed[p + f.words - 1] { uses.append(lines[Int(lineOf[p])].span) }
            return make(text: t, kind: .phrases, purity: min(1, f.purity), uses: uses)
        }
    }
}
