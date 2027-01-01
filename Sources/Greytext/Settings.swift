import Foundation

/// Preferences, kept in UserDefaults. Nothing here is sensitive.
final class Settings {
    static let shared = Settings()
    private let d: UserDefaults
    lazy var accuracy = AccuracyLedger(defaults: d)

    init(defaults: UserDefaults = .standard) { d = defaults }

    /// Apps that are never read. Password managers, and terminals because
    /// `sudo` and ssh prompts are ordinary text as far as Accessibility can tell.
    static let defaultExcluded: [String] = [
        "com.1password.1password", "com.agilebits.onepassword7", "com.bitwarden.desktop",
        "com.apple.keychainaccess", "com.apple.Passwords", "com.lastpass.LastPass",
        "org.keepassxc.keepassxc", "com.apple.Terminal", "com.googlecode.iterm2",
        "dev.warp.Warp-Stable", "net.kovidgoyal.kitty", "com.github.wez.wezterm",
        "org.alacritty", "com.mitchellh.ghostty",
    ]

    var paused: Bool {
        get { d.bool(forKey: "paused") }
        set { d.set(newValue, forKey: "paused") }
    }

    var excluded: Set<String> {
        get { Set(d.stringArray(forKey: "excluded") ?? Settings.defaultExcluded) }
        set { d.set(Array(newValue).sorted(), forKey: "excluded") }
    }

    /// Keep apps the user has managed visible even after allowing them again.
    var managedApps: Set<String> {
        get { Set(d.stringArray(forKey: "managedApps") ?? []) }
        set { d.set(Array(newValue).sorted(), forKey: "managedApps") }
    }

    func setExcluded(_ bundle: String, excluded: Bool) {
        var apps = self.excluded
        if excluded { apps.insert(bundle) } else { apps.remove(bundle) }
        self.excluded = apps
        managedApps.insert(bundle)
    }

    func isExcluded(_ bundleID: String) -> Bool {
        bundleID == Bundle.main.bundleIdentifier || excluded.contains(bundleID)
    }

    /// Most text kept on disk, in bytes. Oldest typing is dropped first.
    var maxStoreBytes: Int {
        let v = d.integer(forKey: "maxStoreBytes")
        return v > 0 ? v : 8_000_000
    }

    // How sure a suggestion must be, learned per app from Tab and Esc. Typing on
    // past one says nothing: with a guess at nearly every key, most are passed by.
    static let thresholdRange = 0.03...0.5
    private static let everywhere = "*"

    /// An app without its own history starts from what was learned in the others.
    func threshold(for bundleID: String) -> Double {
        let all = (d.dictionary(forKey: "levels") as? [String: Double]) ?? [:]
        return all[bundleID] ?? all[Settings.everywhere] ?? 0.05
    }

    /// The first answers in an app move it up to four times as far as later ones.
    func learn(in bundleID: String, accepted: Bool) {
        let seen = Double(accepts(in: bundleID) + refusals(in: bundleID))
        let factor = accepted ? 0.97 : 1.1
        let now = threshold(for: bundleID), shared = threshold(for: Settings.everywhere)
        var all = (d.dictionary(forKey: "levels") as? [String: Double]) ?? [:]
        func clamp(_ v: Double) -> Double { min(Settings.thresholdRange.upperBound, max(Settings.thresholdRange.lowerBound, v)) }
        all[bundleID] = clamp(now * pow(factor, max(1, 4 / (1 + seen / 4))))
        all[Settings.everywhere] = clamp(shared * factor)
        d.set(all, forKey: "levels")
        if !accepted { bump("dismissals", bundleID) }
    }

    // MARK: Outcomes (counts only)

    private func bump(_ key: String, _ item: String, by n: Int = 1) {
        var all = (d.dictionary(forKey: key) as? [String: Int]) ?? [:]
        all[item, default: 0] += n
        d.set(all, forKey: key)
    }
    private func count(_ key: String, _ item: String) -> Int { (d.dictionary(forKey: key) as? [String: Int])?[item] ?? 0 }

    func accepts(in bundleID: String) -> Int { count("accepts", bundleID) }
    /// Dismissed with Esc.
    func refusals(in bundleID: String) -> Int { count("dismissals", bundleID) }

    /// One Tab replaced `characters` keystrokes.
    func recordAccept(in bundleID: String, characters: Int, now: Date = Date()) {
        bump("accepts", bundleID)
        bump("acceptsByDay", Settings.day(now))
        bump("savedByDay", Settings.day(now), by: max(0, characters - 1))
    }

    private static func day(_ date: Date) -> String {
        let c = Calendar.current.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year!, c.month!, c.day!)
    }

    /// Totals over the last seven days, today included.
    func week(now: Date = Date()) -> (saved: Int, accepts: Int) {
        let days = (0..<7).compactMap { Calendar.current.date(byAdding: .day, value: -$0, to: now) }.map(Settings.day)
        let saved = d.dictionary(forKey: "savedByDay") as? [String: Int] ?? [:]
        let accepted = d.dictionary(forKey: "acceptsByDay") as? [String: Int] ?? [:]
        return (days.reduce(0) { $0 + saved[$1, default: 0] }, days.reduce(0) { $0 + accepted[$1, default: 0] })
    }

}
