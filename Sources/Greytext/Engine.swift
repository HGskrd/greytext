import AppKit
import Carbon.HIToolbox
import GhostCore

/// Ties everything together: read the focused field, learn from what was
/// typed, predict, show, and insert on Tab. Runs entirely on the main thread.
final class Engine {
    let settings: Settings
    private let ax = AXReader()
    private let tap = EventTap()
    private let overlay = OverlayWindow()
    private let tracker = SegmentTracker()
    private var store: SecureStore?
    private var predictor: Predictor?

    /// Recurring n-gram memory (count >= 2 + one-way 64-bit seen-once sketch)
    /// persisted encrypted on disk; no raw one-off prose is retained.
    private(set) var memory = NGramMemory()
    /// Live in-memory suffix/hash-chain index rebuilt from `memory` for
    /// arbitrary-length ∞-gram recall and exact training-parity GRU hints.
    private(set) var corpus = Corpus(maxAppIndexes: 12)
    private(set) var storedBytes = 0
    private(set) var learnedBundles = Set<String>()

    /// On-demand archive for the Option inspector. Kept off the event tap
    /// and released after the query, even when the user has many apps.
    static func archive(_ records: [TypedRecord]) -> Corpus {
        let archive = Corpus()
        for r in records {
            archive.append(text: r.inspectionText, newSession: r.newSession || r.counts != nil,
                           bundle: r.bundle, ts: r.ts, source: r.source, counted: r.counts != nil)
        }
        return archive
    }

    private let inspectionQueue = DispatchQueue(label: "app.greytext.inspection", qos: .userInitiated)
    /// The reader uses only the store's immutable key and directory. Callers
    /// discard results if a concurrent edit changed the history revision.
    func inspect<T>(_ work: @escaping ([TypedRecord]) -> T, completion: @escaping (Result<T, Error>) -> Void) {
        guard let store else { completion(.failure(StoreError.locked)); return }
        inspectionQueue.async {
            let result = Result { work(try store.inspect()) }
            DispatchQueue.main.async { completion(result) }
        }
    }

    private(set) var rules = PhraseRules()
    private var teacher: Predictor?           // separate state, so practising never disturbs a real field

    private struct Shown {
        let suggestion: Suggestion
        let key: String, loc: Int, bundle: String, before: String
        /// The rest of a suggestion whose first words were already taken.
        var carried = false
        /// The user is typing the suggestion out; until then the field may lag behind it.
        var aheadUntil = Date.distantPast
        var text: String { suggestion.text }
    }
    private var shown: Shown?
    private struct Spot: Equatable { let key: String, loc: Int, before: String }
    private var check: PredictionCheck?
    private var beforeKey: Spot?              // the field as the latest key was pressed
    private var predicted: Spot?              // the field as last predicted for
    private var expectInsertUntil = Date.distantPast   // our own Tab insertion is still landing
    private var dismissedAt: (key: String, loc: Int)?
    private var trackerBundle: String?
    private var predictionKey: String?
    private var captureAllowed = false
    private let refreshScheduler = CaptureRefreshScheduler()
    private var idleTimer: Timer?
    private let watcher = ModelWatcher()
    private let micMonitor = MicrophoneMonitor()
    var onStatusChange: (() -> Void)?
    private var observedModelDate: Date?
    private var userModelURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Greytext/model.gtw")
    }
    private var userModelDate: Date? {
        (try? userModelURL.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    }
    private var dictation = DictationGate()
    private var micTimer: Timer?
    private var pasteUntil = Date.distantPast   // a real paste is landing; it is not dictation
    private var pendingDictated = false
    private var dictatedSnippets = 0
    private var whisperTimer: Timer?
    private var optionHeld = false
    private var describedPhrase: String?
    private var refusedAt: [String: Date] = [:]
    var onOpenNGrams: ((String) -> Void)?
    var onForgotRecent: (() -> Void)?
    private var captureDetail = "Waiting for typing in a supported text field."
    private var keyEvents = 0
    private var fieldReads = 0
    private var savedSnippets = 0
    private var suggestionDetail = "Waiting for a supported text field."
    private var suggestionsShown = 0

    private(set) var storeError: String?
    private var unlocking = false
    private(set) var modelLoaded = false
    private(set) var modelError: String?
    private(set) var tapRunning = false
    private var tabAccepts = 0
    private(set) var historyRevision: UInt64 = 0

    init(settings: Settings = .shared, store: SecureStore? = nil) {
        self.settings = settings
        self.store = store
        if let store { openStore(store) }
    }

    func setExcluded(_ bundle: String, excluded: Bool) {
        guard bundle != Bundle.main.bundleIdentifier else { return }
        settings.setExcluded(bundle, excluded: excluded)
        exclusionsChanged()
    }

    /// Cheap status reads; does not inspect fields, scan the store, or retain text.
    func statusSnapshot() -> StatusSnapshot {
        let week = settings.week()
        return StatusSnapshot(paused: settings.paused, accessibilityGranted: AXIsProcessTrusted(),
                       secureInput: IsSecureEventInputEnabled(), keyboardReady: tapRunning,
                       modelLoaded: modelLoaded, storeAvailable: store != nil,
                       storeError: storeError, modelError: modelError,
                       indexedBytes: storedBytes, learnedApps: learnedBundles.count,
                       excludedApps: settings.excluded.count, tabAccepts: tabAccepts,
                       captureDetail: captureDetail, keyEvents: keyEvents,
                       fieldReads: fieldReads, savedSnippets: savedSnippets,
                       suggestionDetail: suggestionDetail, suggestionsShown: suggestionsShown,
                       savedThisWeek: week.saved, acceptsThisWeek: week.accepts,
                       listening: dictation.isListening, dictatedSnippets: dictatedSnippets)
    }

    // MARK: Lifecycle

    func start() {
        unlockStorage()
        loadModel()
        observedModelDate = userModelDate
        try? FileManager.default.createDirectory(at: userModelURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        watcher.watch(userModelURL) { [weak self] in
            guard let self else { return }
            let date = self.userModelDate
            guard date != self.observedModelDate else { return }
            self.observedModelDate = date
            self.loadModel()
        }
        tap.onKey = { [weak self] code, flags, synthetic, typed in self?.onKey(code, flags, synthetic, typed) ?? false }
        tap.onFlags = { [weak self] flags in self?.onFlags(flags) }
        tap.onMouse = { [weak self] in
            guard let self else { return }
            // Clicking Send empties the field; keep what was in it.
            self.commitBeforeSend()
            self.check = nil
            self.captureAllowed = false
            self.pasteUntil = Date().addingTimeInterval(0.4)   // possibly Edit ▸ Paste
            self.scheduleRefresh()
        }
        if !settings.paused { startMicrophoneMonitor() }
        tapRunning = AXIsProcessTrusted() && tap.start()
        if let front = NSWorkspace.shared.frontmostApplication {
            ax.wakeAccessibility(pid: front.processIdentifier)
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                                          object: nil, queue: .main) { [weak self] note in
            if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication {
                self?.ax.wakeAccessibility(pid: app.processIdentifier)
            }
            self?.scheduleRefresh()
        }
        scheduleRefresh()
    }

    /// Asks for a fingerprint: once at launch, and again only from Unlock.
    func unlockStorage(then done: @escaping () -> Void = {}) {
        guard store == nil, !unlocking else { return }
        unlocking = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try SecureStore.unlock() }
            DispatchQueue.main.async {
                guard let self else { return }
                self.unlocking = false
                switch result {
                case .success(let s):
                    self.openStore(s)
                    self.scheduleRefresh()
                case .failure(let error as StoreError):
                    self.storeError = error.localizedDescription
                case .failure:
                    self.storeError = "Storage is locked. Nothing new is saved until you unlock it."
                }
                self.onStatusChange?()
                done()
            }
        }
    }

    private func openStore(_ s: SecureStore) {
        store = s
        storeError = nil
        do { rules = try s.loadRules() } catch { storeError = "Withheld phrases could not be read: \(error.localizedDescription)" }
        do { memory = try s.loadMemory() } catch {
            storeError = "N-gram memory could not be read: \(error.localizedDescription)"
            memory = NGramMemory()
        }
        // Migrate any legacy raw/WordCounts .gtlog files into the recurring
        // n-gram store once, then remove the raw log files.
        let legacy: [TypedRecord]
        do { legacy = try s.inspect() } catch {
            storeError = error.localizedDescription
            legacy = s.loadAll()
        }
        if !legacy.isEmpty {
            for r in legacy {
                if let counts = r.counts {
                    memory.ingest(counts: counts, bundle: r.bundle, ts: r.ts)
                } else {
                    memory.ingest(scrubbed: r.text, bundle: r.bundle, ts: r.ts, taught: r.source == TypedRecord.Source.teach)
                }
            }
            do {
                try s.save(memory)
                try s.removeLegacyLogs()
            } catch {
                storeError = "Could not compact legacy logs: \(error.localizedDescription)"
            }
        }
        rebuildFromMemory()
    }

    func shutdown() {
        watcher.stop()
        micMonitor.stop()
        micTimer?.invalidate()
        endCapture()
    }

    /// Called again once Accessibility permission has been granted.
    func retryTap() {
        if AXIsProcessTrusted(), !tapRunning {
            tapRunning = tap.start()
            if tapRunning { scheduleRefresh() }
        }
    }

    func loadModel() {
        modelError = nil
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Greytext/model.gtw")
        let candidates = [support, Bundle.main.url(forResource: "model", withExtension: "gtw")].compactMap { $0 }
        for url in candidates where FileManager.default.fileExists(atPath: url.path) {
            do {
                let m = try TinyGRU(contentsOf: url)
                predictor = Predictor(model: m)
                teacher = Predictor(model: m)
                modelLoaded = true
                modelError = nil
                hide()
                scheduleRefresh()
                return
            } catch {
                modelError = "Could not load \(url.lastPathComponent): \(error)"
            }
        }
    }

    func installModel(from url: URL) throws {
        let model = try TinyGRU(contentsOf: url)
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Greytext", isDirectory: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        try Data(contentsOf: url).write(to: support.appendingPathComponent("model.gtw"), options: .atomic)
        observedModelDate = userModelDate
        predictor = Predictor(model: model)
        teacher = Predictor(model: model)
        modelLoaded = true
        modelError = nil
        hide()
        scheduleRefresh()
    }

    private func rebuildFromMemory() {
        corpus = Corpus(maxAppIndexes: 12)
        memory.populate(corpus)
        storedBytes = memory.storedBytes
        learnedBundles = memory.learnedBundles
        historyRevision &+= 1
        predictor?.reset()
        teacher?.reset()
    }

    // MARK: Events

    private func onKey(_ code: Int64, _ flags: CGEventFlags, _ synthetic: Bool, _ typed: () -> String) -> Bool {
        keyEvents += 1
        let mods: CGEventFlags = [.maskShift, .maskControl, .maskAlternate, .maskCommand]
        let held = flags.intersection(mods)
        // ⌃⌥⌘⌫: something slipped in that should not be kept.
        if code == Int64(kVK_Delete), held == [.maskControl, .maskAlternate, .maskCommand] {
            DispatchQueue.main.async { [weak self] in
                self?.forget(since: Date().addingTimeInterval(-300))
                self?.onForgotRecent?()
            }
            return true
        }
        if settings.paused { return false }
        if overlay.whisperVisible, held == .maskAlternate, let s = shown {
            let phrase = describedPhrase ?? phrase(s)
            if code == Int64(kVK_Delete) {
                if !rules.isMuted(phrase) { updateRules { $0.mute(phrase) } }
                hide()
                return true
            }
            if code == Int64(kVK_Return) {
                hide()
                DispatchQueue.main.async { [weak self] in self?.onOpenNGrams?(phrase) }
                return true
            }
        }
        overlay.hideWhisper()
        describedPhrase = nil
        whisperTimer?.invalidate()
        // This callback runs before the event reaches the target app. Waiting
        // for the post-key refresh loses the first letter of each new field.
        let eligible = !synthetic && held.isDisjoint(with: [.maskCommand, .maskControl])
            && ![kVK_Delete, kVK_ForwardDelete, kVK_Tab, kVK_Return, kVK_ANSI_KeypadEnter,
                 kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow, kVK_Escape,
                 kVK_Home, kVK_End, kVK_PageUp, kVK_PageDown].contains(Int(code))
        prepareCaptureBeforeKey(score: eligible)
        if !flags.contains(.maskCommand), !flags.contains(.maskControl),
           ![kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow,
             kVK_Home, kVK_End, kVK_PageUp, kVK_PageDown, kVK_Escape].contains(Int(code)) {
            captureAllowed = true
        } else {
            captureAllowed = false
        }
        if let s = shown {
            if code == Int64(kVK_Tab), held.isEmpty || held == .maskAlternate {
                if accept(s, whole: held == .maskAlternate) { return true }
            }
            if code == Int64(kVK_Escape) {
                dismissedAt = (s.key, s.loc)
                if !s.carried { DispatchQueue.main.async { [weak self] in self?.turnedDown(s) } }
                hide()
                return true
            }
        }
        // Dictation tools often insert by posting ⌘V themselves.
        if flags.contains(.maskCommand), code == Int64(kVK_ANSI_V), !(synthetic && dictating) {
            pasteUntil = Date().addingTimeInterval(0.6)
            // A short clipboard paste is indistinguishable from typing in the diff.
            ingest(tracker.endSession(), bundle: trackerBundle)
            captureAllowed = false
        }
        // Return sends in chat apps, which empties the field. That must not
        // read as deleting everything just typed.
        if code == Int64(kVK_Return) || code == Int64(kVK_ANSI_KeypadEnter) { commitBeforeSend() }
        if let s = shown, overlay.isVisible, held.isDisjoint(with: [.maskCommand, .maskControl]), follow(s, typed()) {
            requestRefresh()
        } else {
            scheduleRefresh()
        }
        return false
    }

    /// Typing the suggestion out by hand: slide it along at once.
    private func follow(_ s: Shown, _ typed: String) -> Bool {
        guard !typed.isEmpty, s.text.hasPrefix(typed), let rest = s.suggestion.dropping(typed.count) else { return false }
        shown = Shown(suggestion: rest, key: s.key, loc: s.loc + typed.utf16.count, bundle: s.bundle,
                      before: Self.window(s.before + typed), carried: s.carried, aheadUntil: Date().addingTimeInterval(0.15))
        overlay.advance(past: typed, showing: rest)
        return true
    }

    private static func window(_ text: String) -> String {
        String(decoding: Array(text.utf16.suffix(AXReader.window)), as: UTF16.self)
    }

    private func isLagging(_ s: Shown) -> Bool { Date() < s.aheadUntil || (s.carried && Date() < expectInsertUntil) }

    private func commitBeforeSend() {
        guard tracker.hasPending else { return }
        let commits = tracker.flush(), bundle = trackerBundle
        DispatchQueue.main.async { [weak self] in self?.ingest(commits, bundle: bundle) }
    }

    // MARK: Dictation

    private var dictating: Bool { dictation.isOpen(now: Date().timeIntervalSince1970) && Date() > pasteUntil }

    private func startMicrophoneMonitor() {
        micMonitor.start { [weak self] in self?.pollMicrophone() }
    }

    private func pollMicrophone() {
        guard !settings.paused else { return }
        let wasListening = dictation.isListening
        let now = Date().timeIntervalSince1970
        dictation.update(owners: MicUsers.current(), now: now)
        let open = dictation.isOpen(now: now)
        if wasListening != dictation.isListening { onStatusChange?() }
        if open || micMonitor.needsPolling {
            if micTimer == nil {
                let mic = Timer(timeInterval: 0.6, repeats: true) { [weak self] _ in self?.pollMicrophone() }
                mic.tolerance = 0.2
                RunLoop.main.add(mic, forMode: .common)
                micTimer = mic
            }
        } else if micTimer != nil {
            micTimer?.invalidate()
            micTimer = nil
            scheduleRefresh()
        }
        if open {
            // No keystrokes announce dictated text, so look for it. The first
            // read, as the mic opens, records what was already in the field.
            refresh(isSettled: false)
        }
    }

    // MARK: Whisper

    private func onFlags(_ flags: CGEventFlags) {
        let held = flags.intersection([.maskShift, .maskControl, .maskAlternate, .maskCommand]) == .maskAlternate
        guard held != optionHeld else { return }
        optionHeld = held
        whisperTimer?.invalidate()
        guard held, shown != nil else { overlay.hideWhisper(); return }
        // Long enough that ⌥Tab and typing accents do not flash it.
        whisperTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: false) { [weak self] _ in self?.showWhisper() }
    }

    private func showWhisper() {
        guard optionHeld, let s = shown else { return }
        let info = corpus.provenance(before: s.before, text: String(s.text.prefix(max(1, s.suggestion.head))), bundle: s.bundle)
        describedPhrase = info.phrase
        overlay.showWhisper(WhisperView(info: info, appName: info.topApp.map(appName),
                                        hereName: appName(s.bundle), confidence: s.suggestion.confidence))
    }

    private let catalog = AppCatalog()
    private func appName(_ bundle: String) -> String { catalog.app(bundle).name }

    private func resolveCheck(_ f: FieldSnapshot, settled: Bool) {
        guard let check else { return }
        guard f.selLen == 0, f.atLineEnd, !dictating else { self.check = nil; return }
        let outcome = check.compare(key: f.key, loc: f.loc, before: f.before)
        if outcome == .waiting && !settled { return }
        self.check = nil
        settings.accuracy.record(outcome)
    }

    private func prepareCaptureBeforeKey(score: Bool) {
        beforeKey = nil
        guard AXIsProcessTrusted(), !IsSecureEventInputEnabled(),
              case .field(let field) = ax.read(isExcluded: settings.isExcluded, window: readWindow) else {
            check = nil
            return
        }
        resolveCheck(field, settled: true)
        beforeKey = Spot(key: field.key, loc: field.loc, before: field.before)
        if score, store != nil, field.selLen == 0, field.atLineEnd, !dictating,
           Date() >= expectInsertUntil, Date() >= pasteUntil {
            let visible = shown.flatMap { s -> Character? in
                guard overlay.isVisible, s.key == field.key, s.loc == field.loc, s.before == field.before else { return nil }
                return s.text.first
            }
            if visible != nil || (predicted == beforeKey && shown == nil) {
                check = PredictionCheck(key: field.key, loc: field.loc, before: field.before, guess: visible)
            }
        }
        let previousBundle = trackerBundle
        let commits = tracker.update(key: field.key, loc: field.loc,
                                     ctx: Array(field.before.utf16), total: field.total,
                                     expectedInsert: dictating,
                                     allowInsertion: captureAllowed || dictating, confirmedTyping: captureAllowed || dictating)
        trackerBundle = field.bundleID
        // Avoid disk writes inside the keyboard event-tap callback.
        if !commits.isEmpty {
            DispatchQueue.main.async { [weak self] in
                self?.ingest(commits, bundle: previousBundle)
            }
        }
    }

    private func scheduleRefresh() {
        hide()
        requestRefresh()
    }

    private func requestRefresh() {
        refreshScheduler.request { [weak self] settled in self?.refresh(isSettled: settled) }
    }

    private var readWindow: Int {
        dictation.isOpen(now: Date().timeIntervalSince1970) ? AXReader.dictationWindow : AXReader.window
    }

    private func hide() {
        overlay.hide()
        describedPhrase = nil
        shown = nil
        predicted = nil
    }

    /// Tab takes the next word and leaves the rest standing; ⌥Tab takes it all.
    private func accept(_ s: Shown, whole: Bool) -> Bool {
        // Focus and field contents can change without a key or mouse notification.
        // Right after our own insertion the field may still be catching up.
        guard AXIsProcessTrusted(), !IsSecureEventInputEnabled(),
              case .field(let f) = ax.read(isExcluded: settings.isExcluded),
              f.key == s.key, f.bundleID == s.bundle, f.selLen == 0, f.atLineEnd,
              WordStep.reached(before: f.before, loc: f.loc, expectedBefore: s.before, expectedLoc: s.loc,
                               inFlight: isLagging(s)) else {
            hide()
            return false
        }
        let taken = whole ? s.text : WordStep.next(s.text)
        expectInsertUntil = Date().addingTimeInterval(0.6)
        if !s.carried { settings.learn(in: s.bundle, accepted: true); acceptedPhrase(s) }
        EventTap.type(taken)
        tabAccepts += 1
        settings.recordAccept(in: s.bundle, characters: taken.count)

        guard let rest = s.suggestion.dropping(taken.count) else {
            hide()
            scheduleRefresh()
            return true
        }
        shown = Shown(suggestion: rest, key: s.key, loc: s.loc + taken.utf16.count, bundle: s.bundle,
                      before: Self.window(s.before + taken), carried: true)
        overlay.advance(past: taken, showing: rest)
        requestRefresh()
        return true
    }

    /// Stop reading: commit what was typed so far and take the overlay down.
    private func endCapture(cancelRefresh: Bool = true) {
        captureAllowed = false
        check = nil
        beforeKey = nil
        settings.accuracy.flush()
        idleTimer?.invalidate()
        if cancelRefresh { refreshScheduler.cancel() }
        ingest(tracker.endSession(), bundle: trackerBundle)
        trackerBundle = nil
        predictor?.reset()
        predictionKey = nil
        hide()
    }

    func ingest(_ commits: [Commit], bundle: String?, source: String? = nil) {
        guard let bundle, let store, !commits.isEmpty else { return }
        let source = source ?? (pendingDictated ? TypedRecord.Source.dictation : nil)
        pendingDictated = false
        let taught = source == TypedRecord.Source.teach
        let now = Date().timeIntervalSince1970
        var changed = false
        for c in commits {
            let text = Scrubber.scrub(c.text)
            if text.isEmpty { continue }
            memory.ingest(scrubbed: text, bundle: bundle, ts: now, taught: taught)
            corpus.append(text: text, newSession: c.newSession, bundle: bundle, ts: now, source: source)
            teacher?.reset()
            learnRules { $0.wrote(text) }
            if source == TypedRecord.Source.dictation { dictatedSnippets += 1 }
            savedSnippets += 1
            changed = true
        }
        guard changed else { return }
        do {
            try store.save(memory)
            storeError = nil
        } catch {
            storeError = "Could not save n-gram memory: \(error)"
        }
        storedBytes = memory.storedBytes
        learnedBundles = memory.learnedBundles
        historyRevision &+= 1
    }

    private func refresh(isSettled: Bool = true) {
        guard AXIsProcessTrusted(), !settings.paused else {
            suggestionDetail = settings.paused ? "Paused." : "Accessibility permission is missing."
            discardCapture(); return
        }
        // Secure input (password prompts, some terminals) blanks everything.
        if IsSecureEventInputEnabled() {
            suggestionDetail = "Suspended while macOS secure input is active."
            discardCapture(); return
        }

        // Never read our own window. Keep the last external capture result
        // visible while the user inspects diagnostics here.
        if NSWorkspace.shared.frontmostApplication?.bundleIdentifier == Bundle.main.bundleIdentifier {
            endCapture(cancelRefresh: false)
            return
        }
        let read = ax.read(isExcluded: settings.isExcluded, window: readWindow)
        guard case .field(let f) = read else {
            switch read {
            case .secure:
                captureDetail = "Password field: capture is suspended."
                suggestionDetail = "Suggestions are disabled in password fields."
                discardCapture()
                return
            case .excluded(let bundle):
                captureDetail = "Excluded app: \(bundle)"
                suggestionDetail = "Suggestions are disabled in this excluded app."
            default:
                captureDetail = "The focused control is not exposing a readable text selection."
                suggestionDetail = "The focused control does not expose the text needed for suggestions."
                // Preserve the baseline until the delayed read. Otherwise a
                // slow field can make every keystroke become a fresh baseline.
                if !isSettled { return }
            }
            // A transient AX failure must not cancel the later reads.
            endCapture(cancelRefresh: false)
            return
        }
        resolveCheck(f, settled: isSettled)
        fieldReads += 1
        captureDetail = store == nil ? "Readable field in \(f.bundleID), but storage is locked. Nothing is being saved." : "Reading typing in \(f.bundleID). History updates after a pause or focus change."
        if predictionKey != f.key { predictor?.reset(); predictionKey = f.key }

        // Learn.
        let dictating = self.dictating
        let expected = dictating || Date() < expectInsertUntil
        let pendingBefore = tracker.pendingCount
        let commits = tracker.update(key: f.key, loc: f.loc, ctx: Array(f.before.utf16), total: f.total,
                                     expectedInsert: expected,
                                     allowInsertion: captureAllowed || expected,
                                     confirmedTyping: captureAllowed || expected)
        if dictating, !captureAllowed, !commits.isEmpty || tracker.pendingCount > pendingBefore { pendingDictated = true }
        if isSettled { captureAllowed = false }
        ingest(commits, bundle: trackerBundle ?? f.bundleID)
        trackerBundle = f.bundleID
        // Live dictation rewrites its last words as it hears more; polling must
        // not keep postponing the save once it has gone quiet, though.
        if tracker.hasPending, tracker.pendingCount != pendingBefore || idleTimer?.isValid != true {
            idleTimer?.invalidate()
            idleTimer = Timer.scheduledTimer(withTimeInterval: dictation.isListening ? 8 : 3, repeats: false) { [weak self] _ in
                guard let self else { return }
                guard !self.settings.paused, !IsSecureEventInputEnabled(), AXIsProcessTrusted() else {
                    self.discardCapture()
                    return
                }
                self.settings.accuracy.flush()
                self.ingest(self.tracker.flush(), bundle: self.trackerBundle)
            }
        }

        // Partway through a suggestion, keep offering the rest of it rather
        // than predicting afresh, which could take the next Tab away.
        let spot = Spot(key: f.key, loc: f.loc, before: f.before), before = Self.window(f.before)
        guard f.selLen == 0 else { suggestionDetail = "Waiting until no text is selected."; hide(); return }
        guard f.atLineEnd else { suggestionDetail = "Suggestions appear only at the end of a line."; hide(); return }
        if let s = shown, s.key == f.key,
           s.carried || f.loc < s.loc,
           WordStep.reached(before: before, loc: f.loc, expectedBefore: s.before, expectedLoc: s.loc, inFlight: isLagging(s)) {
            if f.loc == s.loc, let caret = ax.placement(f) {
                overlay.show(s.suggestion, at: caret.rect, font: caret.font, tracking: caret.tracking)
                refreshScheduler.landed()
            } else if isSettled { hide() }
            return
        }

        if !isSettled, spot == beforeKey, shown == nil { return }
        if spot == predicted {
            if let s = shown {
                if let caret = ax.placement(f) { overlay.show(s.suggestion, at: caret.rect, font: caret.font, tracking: caret.tracking) }
                else if isSettled { hide() }
            }
            refreshScheduler.landed()
            return
        }

        // Predict. Only with a plain caret at the end of a line, so the grey
        // text never sits on top of existing text.
        if let d = dismissedAt, d.key == f.key, d.loc == f.loc {
            suggestionDetail = "Dismissed here. Continue typing to request another completion."
            hide(); return
        }
        dismissedAt = nil
        var ctx = Array(f.before.utf8.suffix(256))
        if f.atFieldStart && ctx.count < 256 { ctx.insert(HintSpec.sep, at: 0) }
        guard !f.before.isEmpty else {
            suggestionDetail = "Type some text to provide context."
            hide()
            if spot != beforeKey { refreshScheduler.landed() }
            return
        }

        let candidate = corpus.suggest(ctx: ctx, for: f.bundleID, tau: settings.threshold(for: f.bundleID), predictor: predictor)
        guard let sug = candidate.flatMap({ $0.prefix(rules.allowed(before: f.before, text: $0.text)) }), sug.head > 0 else {
            // Down to the last letter or two of what they are typing out.
            if candidate == nil, let s = shown, s.key == f.key, s.loc == f.loc, s.before == before {
                if let caret = ax.placement(f) { overlay.show(s.suggestion, at: caret.rect, font: caret.font, tracking: caret.tracking) }
                predicted = spot
                refreshScheduler.landed()
                return
            }
            suggestionDetail = candidate == nil ? "Nothing likely enough to suggest here yet." : "The only suggestion here is one you have dismissed before."
            hide(); predicted = spot; refreshScheduler.landed(); return
        }
        guard let caret = ax.placement(f) else {
            suggestionDetail = "A completion is ready, but this field does not expose a usable caret position."
            hide(); return
        }
        if shown?.key != f.key || shown?.loc != f.loc || shown?.text != sug.text { suggestionsShown += 1 }
        suggestionDetail = "Completion displayed in \(f.bundleID). Tab takes a word, ⌥Tab takes it all."
        overlay.show(sug, at: caret.rect, font: caret.font, tracking: caret.tracking)
        shown = Shown(suggestion: sug, key: f.key, loc: f.loc, bundle: f.bundleID,
                      before: before)
        predicted = spot
        refreshScheduler.landed()
    }

    // MARK: Menu actions

    private func discardCapture() {
        captureAllowed = false
        check = nil
        beforeKey = nil
        settings.accuracy.flush()
        idleTimer?.invalidate()
        refreshScheduler.cancel()
        tracker.discard()
        pendingDictated = false
        trackerBundle = nil
        predictor?.reset()
        predictionKey = nil
        expectInsertUntil = .distantPast
        hide()
    }

    func exclusionsChanged() {
        discardCapture()
        scheduleRefresh()
    }

    func setPaused(_ paused: Bool) {
        settings.paused = paused
        if paused {
            micMonitor.stop()
            micTimer?.invalidate(); micTimer = nil
            dictation = DictationGate()
            endCapture()
        } else {
            startMicrophoneMonitor()
            scheduleRefresh()
        }
    }

    // MARK: Phrases

    /// Wordings to withhold. Saved sealed; also applied when storage is locked, until quit.
    func updateRules(_ change: (inout PhraseRules) -> Void) {
        change(&rules)
        hide()
        do { try store?.save(rules) } catch { storeError = "Could not save which phrases to withhold: \(error.localizedDescription)" }
    }

    /// Same, for what is picked up along the way: only touches the disk on a change.
    private func learnRules(_ change: (inout PhraseRules) -> Void) {
        var next = rules
        change(&next)
        guard next != rules else { return }
        rules = next
        do { try store?.save(rules) } catch { storeError = "Could not save which phrases to withhold: \(error.localizedDescription)" }
    }

    private func phrase(_ s: Shown) -> String {
        // Feedback must never decrypt or walk history on a keyboard callback.
        let line = s.before.split(separator: "\n", omittingEmptySubsequences: false).last ?? ""
        let lead = line.split(whereSeparator: \.isWhitespace).suffix(2).joined(separator: " ")
        return lead + (line.last?.isWhitespace == true ? " " : "") + String(s.text.prefix(max(1, s.suggestion.head)))
    }

    /// Dismissed with Esc: be a little shyer here, and remember the wording.
    private func turnedDown(_ s: Shown) {
        settings.learn(in: s.bundle, accepted: false)
        let p = phrase(s), now = Date()
        // The same wrong guess again a moment later is still one refusal.
        if let last = refusedAt[p], now.timeIntervalSince(last) < 60 { return }
        refusedAt = refusedAt.filter { now.timeIntervalSince($0.value) < 60 }
        refusedAt[p] = now
        guard Scrubber.scrub(p) == p else { return }
        learnRules { $0.refuse(p) }
    }

    private func acceptedPhrase(_ s: Shown) {
        guard !rules.refusals.isEmpty else { return }
        let p = phrase(s)
        DispatchQueue.main.async { [weak self] in self?.learnRules { if !$0.isMuted(p) { $0.clear(p) } } }
    }

    /// Remove recurring n-grams containing `phrase`, ignoring case.
    func forget(phrase: String) {
        discardCapture()
        guard let store else { return }
        memory.forget(phrase: phrase)
        do {
            try store.save(memory)
            storeError = nil
            refusedAt = [:]
        } catch { storeError = "Could not save after forgetting: \(error.localizedDescription)" }
        rebuildFromMemory()
        updateRules { $0.clear(phrase) }
        forgetRefusals()
    }

    // MARK: Teach

    /// Store one practice line. Greytext never reads its own window, so this is explicit.
    func teach(_ line: String) {
        ingest([Commit(text: line + "\n", newSession: true)], bundle: Bundle.main.bundleIdentifier ?? "app.greytext.Greytext",
               source: TypedRecord.Source.teach)
    }

    func practise(_ text: String) -> Suggestion? {
        guard !text.isEmpty else { return nil }
        let ctx = [HintSpec.sep] + Array(text.utf8.suffix(254))
        let bundle = Bundle.main.bundleIdentifier ?? "app.greytext.Greytext"
        let tau = 0.35      // practice shows what has been learned, not guesses
        return corpus.suggest(ctx: ctx, for: bundle, tau: tau, predictor: teacher)
    }

    // MARK: Forget

    /// Forget everything typed since `date` (or everything, if nil).
    func forget(since date: Date?) {
        if let date { forget(from: date.timeIntervalSince1970, to: Double.greatestFiniteMagnitude); return }
        discardCapture()
        guard let store else { return }
        do {
            try store.wipe()
            settings.accuracy.clear()
            rules = PhraseRules()
            memory.wipe()
            storeError = nil
        } catch {
            storeError = "Could not forget all requested typing: \(error)"
        }
        rebuildFromMemory()
    }

    func forget(bundle: String) {
        discardCapture()
        guard let store else { return }
        memory.forget(bundle: bundle)
        do {
            try store.save(memory)
            storeError = nil
            refusedAt = [:]
        } catch { storeError = "Could not save after forgetting app: \(error.localizedDescription)" }
        rebuildFromMemory()
        forgetRefusals()
    }

    func forget(from: Double, to: Double) {
        discardCapture()
        guard let store else { return }
        memory.forget(from: from, to: to)
        do {
            try store.save(memory)
            storeError = nil
            refusedAt = [:]
        } catch { storeError = "Could not save after forgetting stretch: \(error.localizedDescription)" }
        rebuildFromMemory()
        forgetRefusals()
    }

    /// Drop refused wordings that no remaining n-gram contains.
    private func forgetRefusals() {
        guard !rules.refusals.isEmpty else { return }
        learnRules { $0.keepRefusals { phrase in memory.contains(phrase) } }
    }
}
