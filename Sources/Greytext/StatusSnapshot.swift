import Foundation

/// Aggregate diagnostics only: never includes captured text or suggestions.
struct StatusSnapshot: Equatable {
    var paused = false
    var accessibilityGranted = false
    var secureInput = false
    var keyboardReady = false
    var modelLoaded = false
    var storeAvailable = false
    var storeError: String?
    var modelError: String?
    var indexedBytes = 0
    var learnedApps = 0
    var excludedApps = 0
    var tabAccepts = 0
    var captureDetail = "Waiting for typing in a supported text field."
    var keyEvents = 0
    var fieldReads = 0
    var savedSnippets = 0
    var suggestionDetail = "Waiting for a supported text field."
    var suggestionsShown = 0
    var savedThisWeek = 0
    var acceptsThisWeek = 0
    var listening = false
    var dictatedSnippets = 0

    enum State {
        case paused, needsPermission, secureInput, needsKeyboard, storageIssue, learning, ready

        var title: String {
            switch self {
            case .paused: return "Paused"
            case .needsPermission: return "Accessibility needed"
            case .secureInput: return "Secure input is active"
            case .needsKeyboard: return "Keyboard access unavailable"
            case .storageIssue: return "Storage needs attention"
            case .learning: return "Repeated phrases only"
            case .ready: return "Ready to suggest"
            }
        }

        var detail: String {
            switch self {
            case .paused: return "Greytext is not reading or suggesting. Resume whenever you’re ready."
            case .needsPermission: return "Allow Accessibility access to learn from typing and show suggestions."
            case .secureInput: return "Reading and suggestions are suspended while macOS protects keyboard input."
            case .needsKeyboard: return "The keyboard listener could not start. Check Accessibility access, then reopen Greytext."
            case .storageIssue: return "Learning could not be saved reliably. See Settings."
            case .learning: return "Repeated phrases work locally. Install a trained model to suggest unfamiliar words."
            case .ready: return "Suggestions are available in supported text fields. Tab takes a word, ⌥Tab takes it all."
            }
        }
    }

    var state: State {
        if paused { return .paused }
        if !accessibilityGranted { return .needsPermission }
        if secureInput { return .secureInput }
        if !keyboardReady { return .needsKeyboard }
        if !storeAvailable || storeError != nil { return .storageIssue }
        return modelLoaded ? .ready : .learning
    }
}
