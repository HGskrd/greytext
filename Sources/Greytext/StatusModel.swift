import AppKit
import GhostCore
import SwiftUI

enum StatusSection: String {
    case home = "Greytext", ngrams = "N-grams", apps = "Apps", forget = "Forget"
    case teach = "Teach a phrase", settings = "Settings", accuracy = "Accuracy"
    var back: StatusSection { .home }
}

struct AppRow: Identifiable, Equatable {
    let id: String
    let excluded: Bool, threshold: Double, accepts: Int, refusals: Int, learned: Bool
}

struct DisplayNGramRow: Identifiable, Equatable {
    let id: String
    let row: NGramRow
    let caption: String
    let wordsText: String
    let countText: String
    let purityText: String
    let highlightPurity: Bool
    let withheld: Bool
    let muted: Bool
}

final class StatusModel: ObservableObject {
    @Published var snapshot: StatusSnapshot
    @Published private(set) var accuracy: AccuracyReport
    @Published var section = StatusSection.home {
        didSet {
            detailError = nil
            refresh()
        }
    }
    @Published private(set) var apps: [AppRow] = []
    @Published private(set) var excluded: Set<String> = []
    @Published private(set) var ngrams: [NGramRow] = []
    @Published private(set) var displayedNGrams: [DisplayNGramRow] = []
    @Published private(set) var displayedMaxWords: Int = 0
    @Published private(set) var displayedFilters: [NGramRow.Filter] = [.all]
    @Published private(set) var mining = false
    @Published private(set) var rules = PhraseRules()
    @Published private(set) var revision: UInt64 = 0
    @Published var detailError: String?
    @Published var ngramSearch = "" { didSet { if ngramSearch != oldValue { rebuildDisplayedNGrams() } } }
    @Published var ngramFilter: NGramRow.Filter = .all { didSet { if ngramFilter != oldValue { rebuildDisplayedNGrams() } } }
    @Published var ngramSort: NGramRow.Sort = .score { didSet { if ngramSort != oldValue { rebuildDisplayedNGrams() } } }

    let engine: Engine
    private let catalog = AppCatalog()
    private var minedRevision: UInt64?

    init(engine: Engine) {
        self.engine = engine
        accuracy = engine.settings.accuracy.report()
        snapshot = engine.statusSnapshot()
    }

    func app(_ id: String) -> ManagedApp { catalog.app(id) }

    func refresh() {
        let nextSnapshot = engine.statusSnapshot()
        if nextSnapshot != snapshot { snapshot = nextSnapshot }
        if section == .home || section == .accuracy {
            let report = engine.settings.accuracy.report()
            if report != accuracy { accuracy = report }
        }
        let nextExcluded = engine.settings.excluded
        if nextExcluded != excluded { excluded = nextExcluded }
        var rulesChanged = false
        if rules != engine.rules { rules = engine.rules; rulesChanged = true }
        if revision != engine.historyRevision { revision = engine.historyRevision }
        if section == .apps { refreshApps() }
        if section == .ngrams {
            mine()
            if rulesChanged { rebuildDisplayedNGrams() }
        }
    }

    // MARK: N-grams

    /// Build rows directly from the live recurring n-gram memory (no disk decrypt
    /// or full-corpus re-mining). Rebuilds only when historyRevision changes.
    private func mine() {
        guard minedRevision != engine.historyRevision else { return }
        ngrams = engine.memory.rows()
        minedRevision = engine.historyRevision
        rebuildDisplayedNGrams()
    }

    private func rebuildDisplayedNGrams() {
        let rows = ngramRows()
        let withheldSet = Set(rules.withheld.map { $0.lowercased() })
        let mutedSet = Set(rules.muted.map { $0.lowercased() })
        displayedMaxWords = rows.map(\.words).max() ?? 0
        displayedFilters = ngramFilters(forWidth: StatusRootView.tableWidth - 32)
        displayedNGrams = rows.map { r in
            let low = r.text.lowercased()
            let withheld = withheldSet.contains(low)
            let muted = mutedSet.contains(low)
            var parts: [String] = []
            if withheld { parts.append(muted ? "Muted" : "Turned down") }
            if r.taught { parts.append("Taught") }
            let appNames = r.apps.prefix(2).map { app($0).name }.joined(separator: ", ")
            if !appNames.isEmpty { parts.append(appNames) }
            return DisplayNGramRow(id: r.id, row: r, caption: parts.joined(separator: " · "),
                                   wordsText: "\(r.words)",
                                   countText: r.count > 0 ? "\(r.count.formatted())×" : "—",
                                   purityText: r.count > 0 && r.words > 1 ? "\(Int((r.purity * 100).rounded()))%" : "—",
                                   highlightPurity: r.purity >= 0.8 && r.words > 1 && !withheld,
                                   withheld: withheld, muted: muted)
        }
    }

    var maxNGramWords: Int {
        let fromRows = ngrams.map(\.words).max() ?? 0
        let fromRules = rules.withheld.map { max(1, $0.split(whereSeparator: \.isWhitespace).count) }.max() ?? 0
        return max(fromRows, fromRules)
    }

    /// Filter chips that fit cleanly across `availableWidth` without wrapping.
    /// Shows exact lengths `1, 2, 3, ...` and only adds `+` on the final chip
    /// when longer n-grams exist past the end of the row.
    func ngramFilters(forWidth availableWidth: CGFloat) -> [NGramRow.Filter] {
        let maxN = max(1, maxNGramWords)
        var out: [NGramRow.Filter] = [.all]
        var used: CGFloat = 32 // "All"
        let spacing: CGFloat = 3
        var n = 1
        while n <= maxN {
            let exactW: CGFloat = n < 10 ? 21 : 27
            let plusW: CGFloat = n < 10 ? 27 : 33
            let nextExactW: CGFloat = (n + 1) < 10 ? 21 : 27
            if n < maxN && used + spacing + exactW + spacing + max(nextExactW, plusW) > availableWidth {
                if used + spacing + plusW <= availableWidth {
                    out.append(.atLeast(n))
                } else if case .exact(let prev) = out.last {
                    out[out.count - 1] = .atLeast(prev)
                }
                break
            }
            if used + spacing + exactW > availableWidth {
                if case .exact(let prev) = out.last {
                    out[out.count - 1] = .atLeast(prev)
                }
                break
            }
            out.append(.exact(n))
            used += spacing + exactW
            n += 1
        }
        return out
    }

    /// Rows matching the selected n-gram length filter, search query, and sort order,
    /// plus any withheld rules that do not appear in the extracted table.
    func ngramRows(filter: NGramRow.Filter? = nil, sort: NGramRow.Sort? = nil, query: String? = nil) -> [NGramRow] {
        let activeFilter = filter ?? ngramFilter
        let activeSort = sort ?? ngramSort
        let q = (query ?? ngramSearch).trimmingCharacters(in: .whitespaces)

        func matchesBucket(_ words: Int) -> Bool {
            switch activeFilter {
            case .all: return !q.isEmpty || words >= 2
            case .exact(let n): return words == n
            case .atLeast(let n): return words >= n
            }
        }

        var tagged: [(row: NGramRow, low: String)] = []
        tagged.reserveCapacity(ngrams.count)
        for r in ngrams where matchesBucket(r.words) {
            tagged.append((r, r.text.lowercased()))
        }
        // In multi-length views ("All" or "N+") with no search query, hide
        // fragments that are wholly covered by a longer n-gram at nearly the same count.
        let multiLength: Bool
        switch activeFilter {
        case .all, .atLeast: multiLength = true
        case .exact: multiLength = false
        }
        if multiLength && q.isEmpty && tagged.count > 1 {
            // Sort descending by word count so each row only checks strictly longer accepted rows.
            tagged.sort { $0.row.words > $1.row.words }
            var kept: [(row: NGramRow, low: String)] = []
            kept.reserveCapacity(tagged.count)
            for item in tagged {
                let w = item.row.words
                let minLongerCount = (item.row.count * 8 + 9) / 10
                let covered = kept.contains { longer in
                    longer.row.words > w && longer.row.count >= minLongerCount && longer.low.contains(item.low)
                }
                if !covered { kept.append(item) }
            }
            tagged = kept
        }
        var known = Set<String>(minimumCapacity: tagged.count)
        for item in tagged { known.insert(item.low) }
        for phrase in rules.withheld {
            let low = phrase.lowercased()
            guard !known.contains(low) else { continue }
            let parts = phrase.split(whereSeparator: \.isWhitespace).map(String.init)
            let words = max(1, parts.count)
            guard matchesBucket(words) else { continue }
            let split = words <= 1 ? 0 : (words == 2 ? 1 : 2)
            let ctx = parts.prefix(split).joined(separator: " ")
            let cont = parts.dropFirst(split).joined(separator: " ")
            let row = NGramRow(context: ctx, continuation: cont.isEmpty ? phrase : cont,
                               words: words, count: 0, purity: 0, apps: [],
                               weeks: Array(repeating: 0, count: 8), last: 0)
            tagged.append((row, low))
            known.insert(low)
        }
        if !q.isEmpty {
            let qLow = q.lowercased()
            tagged = tagged.filter { $0.low.contains(qLow) }
        }
        let withheldSet = Set(rules.withheld.map { $0.lowercased() })
        let sortable = tagged.map { (row: $0.row, withheld: withheldSet.contains($0.low)) }
        return sortable.sorted { a, b in
            if activeSort == .score, a.withheld != b.withheld { return a.withheld }
            switch activeSort {
            case .score:
                if a.row.score != b.row.score { return a.row.score > b.row.score }
                return (a.row.count, a.row.last, a.row.text) > (b.row.count, b.row.last, b.row.text)
            case .count:
                if a.row.count != b.row.count { return a.row.count > b.row.count }
                return (a.row.purity, a.row.words, a.row.text) > (b.row.purity, b.row.words, b.row.text)
            case .length:
                if a.row.words != b.row.words { return a.row.words > b.row.words }
                return (a.row.count, a.row.purity, a.row.text) > (b.row.count, b.row.purity, b.row.text)
            case .recent:
                if a.row.last != b.row.last { return a.row.last > b.row.last }
                return (a.row.count, a.row.text) > (b.row.count, b.row.text)
            }
        }.map(\.row)
    }

    func ngramCount(for filter: NGramRow.Filter) -> Int {
        ngramRows(filter: filter, query: "").count
    }

    func mute(_ row: NGramRow) { engine.updateRules { $0.mute(row.text) }; refresh() }
    func suggestAgain(_ row: NGramRow) { engine.updateRules { $0.clear(row.text) }; refresh() }
    func snippetCount(containing phrase: String) -> Int {
        engine.memory.countContaining(phrase)
    }
    func forget(_ row: NGramRow) { engine.forget(phrase: row.text); refresh(); detailError = engine.storeError }

    // MARK: Apps

    private func row(_ id: String) -> AppRow {
        let s = engine.settings
        return AppRow(id: id, excluded: excluded.contains(id), threshold: s.threshold(for: id),
                      accepts: s.accepts(in: id), refusals: s.refusals(in: id), learned: engine.learnedBundles.contains(id))
    }

    private func refreshApps() {
        let running = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular }.compactMap(\.bundleIdentifier)
        let ids = Set(running).union(excluded).union(engine.settings.managedApps).union(engine.learnedBundles)
            .subtracting([Bundle.main.bundleIdentifier ?? "", "app.greytext.Greytext"])
        let next = ids.map(row).sorted { a, b in
            // Apps with a story first, then the rest by name, then the ones never read.
            func rank(_ r: AppRow) -> Int { r.excluded ? 2 : (r.learned || r.accepts + r.refusals > 0 ? 0 : 1) }
            if rank(a) != rank(b) { return rank(a) < rank(b) }
            return app(a.id).name.localizedStandardCompare(app(b.id).name) == .orderedAscending
        }
        if next != apps { apps = next }
    }

    /// Searching also finds installed apps that are not running.
    func appRows(matching search: String) -> [AppRow] {
        let q = search.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return apps }
        let known = Set(apps.map(\.id))
        let more = installed.filter { !known.contains($0.key) && $0.value.localizedCaseInsensitiveContains(q) }
            .sorted { $0.value.localizedStandardCompare($1.value) == .orderedAscending }.map { row($0.key) }
        return apps.filter { app($0.id).name.localizedCaseInsensitiveContains(q) || $0.id.localizedCaseInsensitiveContains(q) } + more
    }

    private lazy var installed: [String: String] = {
        var out: [String: String] = [:]
        let files = FileManager.default
        for folder in ["/Applications", "/Applications/Utilities", "/System/Applications", "/System/Applications/Utilities", NSHomeDirectory() + "/Applications"] {
            for name in (try? files.contentsOfDirectory(atPath: folder)) ?? [] where name.hasSuffix(".app") {
                if let id = Bundle(path: "\(folder)/\(name)")?.bundleIdentifier, id != Bundle.main.bundleIdentifier { out[id] = String(name.dropLast(4)) }
            }
        }
        return out
    }()

    func setExcluded(_ bundle: String, _ value: Bool) {
        engine.setExcluded(bundle, excluded: value)
        refresh()
    }

    // MARK: Ribbon

    struct RibbonRow: Identifiable { let id: String; let bins: [Int] }
    struct Ribbon {
        var start = 0.0, end = 1.0
        var rows: [RibbonRow] = []
        var peak = 1
        static let bins = 84
    }

    /// Recurring n-gram activity per app over the last `days` (nil: everything kept).
    func ribbon(days: Int?, now: Double = Date().timeIntervalSince1970) -> Ribbon {
        let allTimes = engine.memory.entries.values.flatMap { $0.times.isEmpty ? [$0.last] : $0.times }
        let first = allTimes.min() ?? now - 86_400
        let start = days.map { now - Double($0) * 86_400 } ?? min(first, now - 86_400)
        var byApp: [String: [Int]] = [:]
        for e in engine.memory.entries.values where e.words >= 2 || e.taught {
            let size = max(1, e.text.utf8.count)
            let timestamps = e.times.isEmpty ? [e.last] : e.times
            let primaryApp = e.apps.max { ($0.value, $1.key) < ($1.value, $0.key) }?.key
            guard let bundle = primaryApp else { continue }
            for ts in timestamps where ts >= start && ts <= now {
                let bin = min(Ribbon.bins - 1, max(0, Int((ts - start) / max(1, now - start) * Double(Ribbon.bins))))
                byApp[bundle, default: Array(repeating: 0, count: Ribbon.bins)][bin] += size
            }
        }
        let rows = byApp.map { RibbonRow(id: $0.key, bins: $0.value) }
            .sorted { ($1.bins.reduce(0, +), $0.id) < ($0.bins.reduce(0, +), $1.id) }
        return Ribbon(start: start, end: now, rows: rows, peak: max(1, rows.flatMap(\.bins).max() ?? 1))
    }

    struct Selection {
        var snippets = 0, bytes = 0
        var samples: [String] = []
        var phrases: [String] = []
    }

    /// What forgetting this stretch of time would remove.
    func selection(from: Double, to: Double) -> Selection {
        var out = Selection()
        var matched: [NGramMemory.Entry] = []
        for e in engine.memory.entries.values {
            let hits = e.times.isEmpty
                ? ((e.last >= from && e.last < to) ? 1 : 0)
                : e.times.filter { $0 >= from && $0 < to }.count
            guard hits > 0 else { continue }
            out.snippets += hits
            out.bytes += e.text.utf8.count
            if e.words >= 2 || e.taught { matched.append(e) }
        }
        matched.sort { ($0.words, $0.count, $0.last) > ($1.words, $1.count, $1.last) }
        out.samples = matched.prefix(3).map(\.text)
        out.phrases = matched.filter { $0.words >= 3 }.prefix(4).map(\.text)
        return out
    }

    func forget(from: Double, to: Double) { engine.forget(from: from, to: to); refresh(); detailError = engine.storeError }

    func forgetApp(_ bundle: String) {
        engine.forget(bundle: bundle)
        refresh()
        detailError = engine.storeError
    }

    func forgetAll() {
        engine.forget(since: nil)
        refresh()
        detailError = engine.storeError
    }

}
