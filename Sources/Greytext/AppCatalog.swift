import AppKit

struct ManagedApp: Identifiable {
    let id: String
    let name: String
    let icon: NSImage
}

/// Resolve friendly names once, without scanning the user's files or app contents.
final class AppCatalog {
    private var cache: [String: ManagedApp] = [:]
    private static let knownNames = [
        "com.1password.1password": "1Password", "com.agilebits.onepassword7": "1Password 7",
        "com.bitwarden.desktop": "Bitwarden", "com.apple.keychainaccess": "Keychain Access",
        "com.apple.Passwords": "Passwords", "com.lastpass.LastPass": "LastPass",
        "org.keepassxc.keepassxc": "KeePassXC", "com.apple.Terminal": "Terminal",
        "com.googlecode.iterm2": "iTerm2", "dev.warp.Warp-Stable": "Warp",
        "net.kovidgoyal.kitty": "kitty", "com.github.wez.wezterm": "WezTerm",
        "org.alacritty": "Alacritty", "com.mitchellh.ghostty": "Ghostty",
        "app.greytext.Greytext": "Taught in Greytext"
    ]

    func app(_ id: String) -> ManagedApp {
        if let app = cache[id] { return app }
        let running = NSWorkspace.shared.runningApplications.first { $0.bundleIdentifier == id }
        let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)
        var name = running?.localizedName ?? url.map { FileManager.default.displayName(atPath: $0.path) }
            ?? Self.knownNames[id] ?? id
        if name.hasSuffix(".app") { name.removeLast(4) }
        let icon = running?.icon ?? url.map { NSWorkspace.shared.icon(forFile: $0.path) }
            ?? NSImage(systemSymbolName: "app", accessibilityDescription: nil)!
        let result = ManagedApp(id: id, name: name, icon: icon)
        cache[id] = result
        return result
    }
}
