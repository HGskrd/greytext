import AppKit
import ApplicationServices

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let engine = Engine()
    private var lastApp: NSRunningApplication?     // the app you were in before opening the menu
    private var permissionTimer: Timer?
    private var popover: PopoverController!
    private var glyph: GlyphState?
    private var menu = NSMenu()

    func applicationDidFinishLaunching(_ notification: Notification) {
        installApplicationMenu()
        // macOS puts new icons furthest left, where a full menu bar hides them.
        // Start near the clock instead; after that the user's ⌘-drag decides.
        let place = "NSStatusItem Preferred Position greytext"
        if UserDefaults.standard.object(forKey: place) == nil { UserDefaults.standard.set(200, forKey: place) }
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.autosaveName = "greytext"
        menu.delegate = self
        // Click opens the popover; right-click or Control-click opens the menu.
        statusItem.button?.target = self
        statusItem.button?.action = #selector(statusClicked)
        statusItem.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        popover = PopoverController(model: StatusModel(engine: engine), button: statusItem.button!, actions: PopoverActions(
            togglePause: { [weak self] in self?.togglePause() },
            installModel: { [weak self] in self?.installModel() },
            reloadModel: { [weak self] in self?.reloadModel() },
            unlockStorage: { [weak self] in self?.unlockStorage() },
            openAccessibility: { [weak self] in self?.openAccessibility() },
            quit: { [weak self] in self?.quit() }))
        engine.onOpenNGrams = { [weak self] phrase in
            self?.popover.model.ngramFilter = .all
            self?.popover.model.ngramSearch = phrase
            self?.popover.present(.ngrams)
        }
        engine.onForgotRecent = { [weak self] in self?.flash("checkmark") }
        engine.onStatusChange = { [weak self] in self?.updateIcon() }
        updateIcon()
        // App, pause, unlock and dictation changes arrive immediately. This
        // low-frequency guard covers external permission and Secure Input changes.
        let iconTimer = Timer(timeInterval: 5, repeats: true) { [weak self] _ in self?.updateIcon() }
        iconTimer.tolerance = 1
        RunLoop.main.add(iconTimer, forMode: .common)

        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                                          object: nil, queue: .main) { [weak self] note in
            if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
               app.bundleIdentifier != Bundle.main.bundleIdentifier {
                self?.lastApp = app
                self?.updateIcon()
            }
        }
        lastApp = NSWorkspace.shared.frontmostApplication

        // Asks for a fingerprint once, because nothing is learned while storage is
        // locked. Accessibility prompts still wait for an explicit setup action.
        engine.start()
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] t in
            guard let self else { return }
            if AXIsProcessTrusted() {
                self.engine.retryTap()
                if self.engine.tapRunning { t.invalidate() }
            }
        }
        if CommandLine.arguments.contains("--show-status") {
            // The status item needs a moment to get its place in the menu bar.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in self?.openStatus() }
        }
    }

    private func installApplicationMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu(title: "Greytext")
        appMenu.addItem(withTitle: "Quit Greytext", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)
        let editItem = NSMenuItem()
        let edit = NSMenu(title: "Edit")
        for (title, action, key) in [
            ("Undo", "undo:", "z"), ("Cut", "cut:", "x"),
            ("Copy", "copy:", "c"), ("Paste", "paste:", "v"),
            ("Select All", "selectAll:", "a")
        ] {
            edit.addItem(withTitle: title, action: Selector(action), keyEquivalent: key)
        }
        editItem.submenu = edit
        main.addItem(editItem)
        NSApp.mainMenu = main
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openStatus()
        return true
    }

    @objc private func openStatus() { popover.present() }

    @objc private func statusClicked() {
        let event = NSApp.currentEvent
        if event?.type == .rightMouseUp || event?.modifierFlags.contains(.control) == true {
            statusItem.menu = menu
            statusItem.button?.performClick(nil)
            statusItem.menu = nil      // otherwise the next plain click opens the menu too
        } else {
            popover.toggle()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        engine.shutdown()   // commit whatever was typed but not yet stored
    }

    private var flashUntil = Date.distantPast

    private func flash(_ symbol: String) {
        flashUntil = Date().addingTimeInterval(1.5)
        glyph = nil
        statusItem.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Forgot the last five minutes")
    }

    private func updateIcon() {
        guard Date() > flashUntil else { return }
        let s = engine.statusSnapshot()
        let next = GlyphState(warmth: GlyphState.warmth(bytes: s.indexedBytes),
                              asleep: lastApp?.bundleIdentifier.map(engine.settings.isExcluded) ?? false,
                              secure: s.secureInput, paused: s.paused,
                              needsAttention: !s.accessibilityGranted || !s.storeAvailable || s.storeError != nil,
                              listening: s.listening)
        guard next != glyph else { return }
        glyph = next
        statusItem.button?.image = next.image()
        statusItem.button?.toolTip = next.description
    }

    // The menu is rebuilt each time it opens, so it always reflects the current state.
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        func info(_ s: String) { let i = NSMenuItem(title: s, action: nil, keyEquivalent: ""); i.isEnabled = false; menu.addItem(i) }
        func item(_ title: String, _ action: Selector, checked: Bool = false) {
            let i = NSMenuItem(title: title, action: action, keyEquivalent: "")
            i.target = self
            i.state = checked ? .on : .off
            menu.addItem(i)
        }

        item("Open Greytext…", #selector(openStatus))
        menu.addItem(.separator())

        if !AXIsProcessTrusted() {
            info("Needs Accessibility permission")
            item("Open Accessibility Settings…", #selector(openAccessibility))
        } else if !engine.tapRunning {
            info("Could not start the keyboard tap")
        } else if let e = engine.storeError {
            info(e)
        } else {
            info(engine.settings.paused ? "Paused: not reading anything" : "Learning from what you type")
        }
        if !engine.modelLoaded { info("Using repeated phrases only") }
        if let error = engine.modelError { info(error) }
        if !engine.statusSnapshot().storeAvailable { item("Unlock Storage…", #selector(unlockStorage)) }
        menu.addItem(.separator())

        item(engine.settings.paused ? "Resume" : "Pause", #selector(togglePause))
        if let app = lastApp, let id = app.bundleIdentifier {
            let name = app.localizedName ?? id
            item("Never read \(name)", #selector(toggleExclude), checked: engine.settings.excluded.contains(id))
            item("Forget everything from \(name)", #selector(forgetApp))
        }
        menu.addItem(.separator())
        item("Forget the last 5 minutes", #selector(forgetFiveMinutes))
        item("Forget the last hour", #selector(forgetHour))
        item("Forget a stretch of time…", #selector(openForget))
        menu.addItem(.separator())
        item("Quit Greytext", #selector(quit))
    }

    @objc private func openAccessibility() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func unlockStorage() { engine.unlockStorage { [weak self] in self?.popover.model.refresh() } }

    @objc private func togglePause() {
        engine.setPaused(!engine.settings.paused)
        popover.model.refresh()
        updateIcon()
    }

    @objc private func toggleExclude() {
        guard let id = lastApp?.bundleIdentifier else { return }
        engine.setExcluded(id, excluded: !engine.settings.excluded.contains(id))
    }

    @objc private func reloadModel() { engine.loadModel() }

    @objc private func installModel() {
        let panel = NSOpenPanel()
        panel.title = "Install a Greytext model (.gtw)"
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try engine.installModel(from: url)
        } catch {
            let alert = NSAlert()
            alert.messageText = "Could not install model"
            alert.informativeText = "The existing model has been kept. \(error)"
            alert.runModal()
        }
    }

    @objc private func forgetApp() {
        guard let id = lastApp?.bundleIdentifier else { return }
        engine.forget(bundle: id)
    }

    @objc private func forgetHour() {
        engine.forget(since: Date().addingTimeInterval(-3600))
    }

    @objc private func forgetFiveMinutes() {
        engine.forget(since: Date().addingTimeInterval(-300))
        flash("checkmark")
    }

    @objc private func openForget() { popover.present(.forget) }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}
