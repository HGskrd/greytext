import Foundation

/// A pending check exists only between a normal key-down and the confirmed
/// edit. Neither the guess nor the field contents are written to the ledger.
struct PredictionCheck {
    let key: String, loc: Int, before: String
    let guess: Character?
    enum Outcome: Equatable { case waiting, ignore, silent, hit, miss }

    func compare(key: String, loc: Int, before: String) -> Outcome {
        guard key == self.key else { return .ignore }
        if loc == self.loc && before == self.before { return .waiting }
        guard let ch = before.last, !ch.isNewline, ch != "\t",
              loc - self.loc == ch.utf16.count else { return .ignore }
        let prefix = before.dropLast().utf16
        // At the left edge of the AX window, an old character can slide out.
        guard prefix.count <= self.before.utf16.count, !prefix.isEmpty || self.before.isEmpty,
              self.before.utf16.suffix(prefix.count).elementsEqual(prefix) else { return .ignore }
        guard let guess else { return .silent }
        return guess == ch ? .hit : .miss
    }
}

struct AccuracyBin: Codable, Equatable, Identifiable {
    let start: Date
    var eligible = 0, shown = 0, misses = 0
    var id: Date { start }
    var error: Double? { shown == 0 ? nil : Double(misses) / Double(shown) }
    var coverage: Double? { eligible == 0 ? nil : Double(shown) / Double(eligible) }

    mutating func add(_ other: AccuracyBin) {
        eligible += other.eligible
        shown += other.shown
        misses += other.misses
    }
}

struct AccuracyReport: Equatable {
    let hourly: Bool
    let bins: [AccuracyBin]
    var total: AccuracyBin {
        bins.reduce(into: AccuracyBin(start: bins.first?.start ?? .distantPast)) { $0.add($1) }
    }

    /// The first day is useful immediately. After that, show calendar days,
    /// preserving gaps and weighting the headline by trials, not by days.
    init(hours: [AccuracyBin], now: Date = Date(), calendar: Calendar = .current) {
        let today = calendar.startOfDay(for: now)
        let oldest = calendar.date(byAdding: .day, value: -13, to: today)!
        let valid = hours.filter { $0.start >= oldest && $0.start <= now }
        let byHour = !valid.contains { $0.start < today }
        let unit: Calendar.Component = byHour ? .hour : .day
        let last = byHour ? calendar.dateInterval(of: .hour, for: now)!.start : today
        var totals: [Date: AccuracyBin] = [:]
        for bin in valid {
            let time = byHour ? bin.start : calendar.startOfDay(for: bin.start)
            totals[time, default: AccuracyBin(start: time)].add(bin)
        }
        hourly = byHour
        bins = (0..<(byHour ? 12 : 14)).reversed().map { n in
            let time = calendar.date(byAdding: unit, value: -n, to: last)!
            return totals[time] ?? AccuracyBin(start: time)
        }
    }
}

/// A rolling, local set of hourly counters. No texts, keys or app identifiers.
final class AccuracyLedger {
    private let defaults: UserDefaults
    private let key = "predictionAccuracy.v1"
    private var hours: [AccuracyBin]
    private var dirty = 0

    init(defaults: UserDefaults) {
        self.defaults = defaults
        hours = defaults.data(forKey: key).flatMap { try? JSONDecoder().decode([AccuracyBin].self, from: $0) } ?? []
    }

    func report(now: Date = Date()) -> AccuracyReport { AccuracyReport(hours: hours, now: now) }

    func record(_ outcome: PredictionCheck.Outcome, now: Date = Date()) {
        guard outcome != .ignore && outcome != .waiting else { return }
        if hours.last.map({ now < $0.start || now.timeIntervalSince($0.start) >= 3600 }) ?? true {
            let start = Calendar.current.dateInterval(of: .hour, for: now)!.start
            hours.removeAll { $0.start < start.addingTimeInterval(-14 * 86400) || $0.start > start }
            if hours.last?.start != start { hours.append(AccuracyBin(start: start)) }
        }
        let i = hours.count - 1
        hours[i].eligible += 1
        if outcome != .silent { hours[i].shown += 1 }
        if outcome == .miss { hours[i].misses += 1 }
        dirty += 1
        if dirty >= 32 { flush() }
    }

    func flush() {
        guard dirty > 0, let data = try? JSONEncoder().encode(hours) else { return }
        defaults.set(data, forKey: key)
        dirty = 0
    }

    func clear() {
        hours = []
        dirty = 0
        defaults.removeObject(forKey: key)
    }
}
