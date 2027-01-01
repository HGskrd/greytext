import XCTest
import CryptoKit
import GhostCore
import SwiftUI
@testable import Greytext

/// Draws the real interface to PNG files for a visual check. Opt-in:
/// GREYTEXT_RENDER_DIR=/some/dir scripts/test.sh --filter RenderTests
/// GREYTEXT_RENDER_RECORDS names a JSON array of TypedRecord to learn, in a throwaway store.
final class RenderTests: XCTestCase {
    private var out: URL!
    private var records: [TypedRecord] = []
    private var bundle: String { records.last?.bundle ?? "com.apple.TextEdit" }
    override func setUpWithError() throws {
        guard let dir = ProcessInfo.processInfo.environment["GREYTEXT_RENDER_DIR"] else { throw XCTSkip("set GREYTEXT_RENDER_DIR") }
        guard let file = ProcessInfo.processInfo.environment["GREYTEXT_RENDER_RECORDS"] else { throw XCTSkip("set GREYTEXT_RENDER_RECORDS") }
        records = try JSONDecoder().decode([TypedRecord].self, from: Data(contentsOf: URL(fileURLWithPath: file)))
        out = URL(fileURLWithPath: dir)
        _ = NSApplication.shared
    }

    private func png<V: View>(_ view: V, _ name: String, size: NSSize?, dark: Bool = false) throws {
        let host = NSHostingView(rootView: view.background(Color(nsColor: .windowBackgroundColor)))
        let size = size ?? host.fittingSize
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -4000, y: 0), size: size), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = host
        window.orderFrontRegardless()
        RunLoop.main.run(until: Date().addingTimeInterval(0.5))
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: out.appendingPathComponent(name + ".png"))
        window.close()
    }

    func testRender() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "GreytextTests.\(UUID().uuidString)"
        let settings = Greytext.Settings(defaults: UserDefaults(suiteName: suite)!)
        defer { try? FileManager.default.removeItem(at: dir); UserDefaults().removePersistentDomain(forName: suite) }
        let store = try SecureStore(directory: dir, key: SymmetricKey(size: .bits256))
        var t = Date(); try store.append(contentsOf: records)
        let engine = Engine(settings: settings, store: store)
        engine.loadModel()
        print("RENDER store + index \(Date().timeIntervalSince(t))s, model \(engine.modelLoaded)")
        for (app, taken, refused) in [("com.apple.mail", 14, 3), ("com.apple.Notes", 9, 2), ("com.apple.TextEdit", 5, 1), ("com.apple.MobileSMS", 4, 2)] {
            for _ in 0..<taken { settings.learn(in: app, accepted: true); settings.recordAccept(in: app, characters: 7) }
            for _ in 0..<refused { settings.learn(in: app, accepted: false) }
        }

        let model = StatusModel(engine: engine)
        let size: NSSize? = nil
        model.refresh()
        model.snapshot.accessibilityGranted = true
        model.snapshot.keyboardReady = true
        try png(StatusRootView(model: model, actions: .init()), "home", size: size)
        try png(StatusRootView(model: model, actions: .init()), "home-dark", size: size, dark: true)
        let locked = StatusModel(engine: Engine(settings: settings))
        locked.refresh()
        try png(StatusRootView(model: locked, actions: .init()), "locked-home", size: size)
        locked.section = .ngrams
        try png(StatusRootView(model: locked, actions: .init()), "locked", size: size)
        model.section = .ngrams
        t = Date()
        while model.mining || model.ngrams.isEmpty { RunLoop.main.run(until: Date().addingTimeInterval(0.05)); if Date().timeIntervalSince(t) > 60 { break } }
        print("RENDER mining \(Date().timeIntervalSince(t))s")
        for f in [NGramRow.Filter.all, .exact(1), .exact(2), .exact(3), .exact(6), .atLeast(10)] {
            print("RENDER", f.label, model.ngramRows(filter: f).prefix(10).map { "\($0.text) [n=\($0.words)] ×\($0.count) \(Int($0.purity * 100))%" })
        }
        if let r = model.ngramRows(filter: .all).dropFirst(2).first { engine.updateRules { rules in for _ in 0..<3 { rules.refuse(r.text) } }; model.refresh() }
        try png(StatusRootView(model: model, actions: .init()), "ngrams", size: size)
        try png(StatusRootView(model: model, actions: .init()), "ngrams-dark", size: size, dark: true)
        model.ngramFilter = .atLeast(10)
        try png(StatusRootView(model: model, actions: .init()), "ngrams-long", size: size)
        model.ngramFilter = .all
        model.section = .apps
        try png(StatusRootView(model: model, actions: .init()), "apps", size: size)
        try png(StatusRootView(model: model, actions: .init()), "apps-dark", size: size, dark: true)
        model.section = .forget
        try png(ForgetView(model: model, unlock: {}, days: nil, brush: 0.4...0.62).frame(width: StatusRootView.width), "forget", size: nil)
        model.section = .teach
        try png(StatusRootView(model: model, actions: .init()), "teach", size: size)
        model.section = .settings
        try png(StatusRootView(model: model, actions: .init()), "settings", size: size)

        let states = [GlyphState(warmth: 1), GlyphState(warmth: 5), GlyphState(warmth: 10), GlyphState(warmth: 10, asleep: true),
                      GlyphState(warmth: 10, secure: true), GlyphState(warmth: 10, paused: true),
                      GlyphState(warmth: 3, needsAttention: true), GlyphState(warmth: 10, listening: true)]
        try png(HStack(spacing: 14) { ForEach(states.indices, id: \.self) { i in
            Image(nsImage: states[i].image()).renderingMode(.template).resizable().frame(width: 54, height: 54) } }.padding(10), "glyphs", size: NSSize(width: 570, height: 80))

        let predictor = Predictor(model: try TinyGRU(contentsOf: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Greytext/model.gtw")))
        for before in ["commit pu", "Please let me kn", "can you ", "analyze the co"] {
            let ctx = [HintSpec.sep] + Array(before.utf8)
            guard let s = engine.corpus.suggest(ctx: ctx, for: bundle, tau: 0.05, predictor: predictor) else { print("RENDER no suggestion for", before); continue }
            print("RENDER suggest", before, "|", s.text, "head", s.head, s.probs.map { Int($0 * 100) })
            let slug = before.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: " ", with: "-")
            let ink = OverlayWindow.ink(s, font: .systemFont(ofSize: 16))
            let picture = NSImage(size: ink.size(), flipped: true) { ink.draw(in: $0); return true }
            let info = engine.corpus.provenance(before: before, text: String(s.text.prefix(s.head)), bundle: bundle)
            let card = VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 0) {
                    Text(before).font(.system(size: 16))
                    Rectangle().fill(Color.accentColor).frame(width: 1.5, height: 19)
                    Image(nsImage: picture)
                }
                .fixedSize()
                WhisperView(info: info, appName: info.topApp.map { model.app($0).name }, hereName: model.app(bundle).name, confidence: s.confidence)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            try png(card, "ink-" + slug, size: NSSize(width: 560, height: 260))
        }
    }

    /// Replays the opt-in records in chronological order. Display fixtures
    /// stay in a private defaults suite and never affect the real counters.
    func testReplayNewestMessages() throws {
        let suite = "GreytextTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = Greytext.Settings(defaults: defaults)
        let engine = Engine(settings: settings)
        let status = StatusModel(engine: engine)
        status.section = .accuracy
        let view = StatusRootView(model: status, actions: .init())
        try png(view, "accuracy-empty", size: nil)
        let model = try TinyGRU(contentsOf: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Greytext/model.gtw"))
        let p = Predictor(model: model), corpus = Corpus(maxAppIndexes: 12)
        let split = records.count * 9 / 10
        let ledger = settings.accuracy
        for (n, record) in records.enumerated() {
            if n >= split {
                p.reset()
                var context: [UInt8] = [HintSpec.sep]
                let chars = Array(record.text.prefix(64))
                for i in chars.indices.dropLast() {
                    context += String(chars[i]).utf8
                    guard !chars[i].isNewline, !chars[i + 1].isNewline else { continue }
                    let guess = corpus.suggest(ctx: context, for: record.bundle, tau: 0.05, predictor: p)
                    let outcome: PredictionCheck.Outcome = guess.map { $0.text.first == chars[i + 1] ? .hit : .miss } ?? .silent
                    ledger.record(outcome, now: Date(timeIntervalSince1970: record.ts))
                }
            }
            corpus.append(text: record.text, newSession: record.newSession, bundle: record.bundle, ts: record.ts)
        }
        status.refresh()
        try png(view, "accuracy", size: nil)
        try png(view, "accuracy-dark", size: nil, dark: true)
        ledger.clear()
        ledger.record(.hit)
        status.refresh()
        try png(view, "accuracy-first", size: nil)
    }
}
