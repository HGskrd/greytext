import AppKit
import SwiftUI

/// The whole interface: a popover under the menu-bar icon. There is no window.
final class PopoverController: NSObject, NSPopoverDelegate {
    let model: StatusModel
    private let popover = NSPopover()
    private weak var button: NSStatusBarButton?
    private var refreshTimer: Timer?
    private var returnTo: NSRunningApplication?

    init(model: StatusModel, button: NSStatusBarButton, actions: PopoverActions) {
        self.model = model
        self.button = button
        super.init()
        let host = NSHostingController(rootView: StatusRootView(model: model, actions: actions))
        host.sizingOptions = .preferredContentSize   // as tall as the page needs
        popover.contentViewController = host
        popover.behavior = .transient
        popover.delegate = self
    }

    var isShown: Bool { popover.isShown }

    func toggle() { popover.isShown ? popover.performClose(nil) : present() }

    func present(_ section: StatusSection? = nil) {
        guard let button else { return }
        if let section { model.section = section }
        model.refresh()
        if !popover.isShown {
            let front = NSWorkspace.shared.frontmostApplication
            returnTo = front?.bundleIdentifier == Bundle.main.bundleIdentifier ? nil : front
            NSApp.activate(ignoringOtherApps: true)
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
        }
        refreshTimer?.invalidate()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.model.refresh() }
        RunLoop.main.add(timer, forMode: .common)
        refreshTimer = timer
    }

    func close() { popover.performClose(nil) }

    func popoverDidClose(_ notification: Notification) {
        refreshTimer?.invalidate(); refreshTimer = nil
        model.section = .home        // drops decrypted history from the view
        // Hand the keyboard back to whatever the user was typing in.
        if NSApp.isActive { returnTo?.activate(options: []) }
        returnTo = nil
    }
}
