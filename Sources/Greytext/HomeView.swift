import GhostCore
import ServiceManagement
import SwiftUI

struct HomeView: View {
    @ObservedObject var model: StatusModel
    let actions: PopoverActions

    private var status: StatusSnapshot { model.snapshot }

    /// Only spoken about when something is off; working is the normal state.
    private var problem: (text: String, button: String, action: () -> Void)? {
        switch status.state {
        case .ready, .paused: return nil
        case .needsPermission: return ("Greytext needs Accessibility access to read and suggest.", "Allow…", actions.openAccessibility)
        case .needsKeyboard: return ("The keyboard listener could not start.", "Open Settings…", actions.openAccessibility)
        case .storageIssue: return status.storeAvailable ? (status.storeError ?? "Storage needs attention.", "Settings", { model.section = .settings })
            : ("Storage is locked, so nothing is being learned.", "Unlock…", actions.unlockStorage)
        case .secureInput: return ("macOS is protecting the keyboard. Greytext resumes afterwards.", "", {})
        case .learning: return ("Using repeated phrases only. Install a model for more suggestions.", "Install…", actions.installModel)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Greytext").font(.headline)
                Spacer()
                Toggle("Greytext on", isOn: Binding(get: { !status.paused }, set: { _ in actions.togglePause() }))
                    .toggleStyle(.switch).labelsHidden().controlSize(.small)
                    .help(status.paused ? "Paused. Nothing is read." : "Turn off to stop reading and suggesting")
            }
            .padding(.horizontal, 16).padding(.top, 14)
            Text(summary).font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 16).padding(.top, 3).padding(.bottom, 10)
            if let problem {
                HStack(spacing: 10) {
                    Text(problem.text).font(.callout).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    if !problem.button.isEmpty { Button(problem.button, action: problem.action) }
                }
                .padding(10).background(Color.orange.opacity(0.16), in: RoundedRectangle(cornerRadius: 8))
                .padding(.horizontal, 12).padding(.bottom, 10)
            }
            Divider().padding(.horizontal, 16)
            VStack(spacing: 0) {
                NavRow(icon: "tablecells", title: "N-grams", detail: "What it has learned") { model.section = .ngrams }
                NavRow(icon: "square.grid.2x2", title: "Apps", detail: "Where it reads") { model.section = .apps }
                NavRow(icon: "graduationcap", title: "Teach a phrase", detail: "") { model.section = .teach }
                NavRow(icon: "eraser", title: "Forget", detail: "") { model.section = .forget }
            }
            .padding(6)
            Divider().padding(.horizontal, 16)
            VStack(spacing: 0) {
                NavRow(icon: "chart.xyaxis.line", title: "Accuracy", detail: model.accuracy.total.error.map {
                    $0.formatted(.percent.precision(.fractionLength(0...1))) + " error"
                } ?? "Next character") { model.section = .accuracy }
                NavRow(icon: "gearshape", title: "Settings", detail: "") { model.section = .settings }
            }
            .padding(6)
        }
    }

    private var summary: String {
        if status.paused { return "Paused. Nothing is read." }
        if status.listening { return "On. Learning what you dictate" }
        if status.savedThisWeek > 0 { return "On. \(status.savedThisWeek.formatted()) keystrokes saved this week" }
        return "On. Suggestions appear in grey as you type. Tab takes a word, ⌥Tab takes it all."
    }
}

struct NavRow: View {
    let icon: String, title: String, detail: String
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon).frame(width: 20).foregroundStyle(.secondary)
                Text(title)
                Spacer()
                Text(detail).font(.callout).foregroundStyle(.secondary)
                Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 10).frame(height: 32)
            .background(hovering ? Color.primary.opacity(0.09) : .clear, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).onHover { hovering = $0 }
    }
}

struct SettingsView: View {
    @ObservedObject var model: StatusModel
    let actions: PopoverActions
    @State private var opensAtLogin = SMAppService.mainApp.status == .enabled
    @State private var loginError: String?

    private var status: StatusSnapshot { model.snapshot }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Open at login")
                Spacer()
                Toggle("Open at login", isOn: Binding(get: { opensAtLogin }, set: setLogin)).toggleStyle(.switch).labelsHidden().controlSize(.small)
            }
            line("Accessibility", status.accessibilityGranted ? "Allowed" : "Not allowed", status.accessibilityGranted) {
                if !status.accessibilityGranted { Button("Allow…", action: actions.openAccessibility) }
            }
            line("Model", status.modelLoaded ? "∞-grams + GRU" : "∞-grams only", status.modelLoaded) {
                Button(status.modelLoaded ? "Replace…" : "Install…", action: actions.installModel)
            }
            line("Storage", !status.storeAvailable ? "Locked" : status.storeError != nil ? "Needs attention"
                 : ByteCountFormatter.string(fromByteCount: Int64(status.indexedBytes), countStyle: .file) + " learned",
                 status.storeAvailable && status.storeError == nil) {
                if !status.storeAvailable { Button("Unlock…", action: actions.unlockStorage) }
            }
            ForEach([status.storeError, status.modelError, loginError].compactMap { $0 }, id: \.self) {
                Text($0).font(.callout).foregroundStyle(.orange).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            VStack(alignment: .leading, spacing: 4) {
                Text(status.captureDetail)
                Text(status.suggestionDetail)
                Text("Dictated text is learned too. Sound is never recorded, and nothing leaves this Mac.")
            }
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Divider()
            HStack { Spacer(); Button("Quit Greytext", action: actions.quit).keyboardShortcut("q", modifiers: .command) }
        }
        .padding(.horizontal, 16).padding(.bottom, 14)
    }

    private func line<Action: View>(_ title: String, _ value: String, _ good: Bool, @ViewBuilder action: () -> Action) -> some View {
        HStack { Text(title); Spacer(); Text(value).foregroundStyle(good ? Color.secondary : .orange); action() }.frame(minHeight: 22)
    }

    private func setLogin(_ on: Bool) {
        do { on ? try SMAppService.mainApp.register() : try SMAppService.mainApp.unregister(); loginError = nil }
        catch { loginError = "Could not change the login item: \(error.localizedDescription)" }
        opensAtLogin = SMAppService.mainApp.status == .enabled
    }
}

/// Type something three times and watch it start being predicted, using the
/// real index and model.
struct TeachView: View {
    @ObservedObject var model: StatusModel
    let unlock: () -> Void
    @State private var text = ""
    @State private var taught: [String] = []
    @State private var tabMonitor: Any?
    @FocusState private var focused: Bool

    private var suggestion: Suggestion? { text.count < 2 ? nil : model.engine.practise(text) }

    /// How sure the model now is of the last line, given its first few letters.
    private var recall: Double {
        guard let line = taught.last else { return 0 }
        let lead = String(line.prefix(max(3, min(5, line.count / 3))))
        guard let s = model.engine.practise(lead), line.lowercased().hasPrefix((lead + String(s.text.prefix(s.head))).lowercased()) else { return 0 }
        return s.confidence
    }

    var body: some View {
        if !model.snapshot.storeAvailable { LockedView(unlock: unlock) } else {
            let guess = suggestion, known = recall
            VStack(alignment: .leading, spacing: 10) {
                Text(taught.isEmpty ? "Type how you sign off, then press Return." :
                     taught.count < 3 ? "Again, \(3 - taught.count) more \(taught.count == 2 ? "time" : "times")." :
                     known > 0 ? "Learned. Type the first few letters anywhere." : "Saved. It needs a little more practice to predict this.")
                    .font(.headline)
                ZStack(alignment: .leading) {
                    HStack(spacing: 0) {
                        Text(text).foregroundColor(.clear)
                        Text(guess?.text ?? "").foregroundColor(.secondary)
                    }
                    .font(.system(size: 15)).lineLimit(1).allowsHitTesting(false).accessibilityHidden(true)
                    TextField(taught.isEmpty ? "Best, …" : "", text: $text)
                        .textFieldStyle(.plain).font(.system(size: 15)).focused($focused).onSubmit(submit)
                }
                .padding(.horizontal, 12).padding(.vertical, 10)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(focused ? Color.accentColor : Color(nsColor: .separatorColor)))
                HStack(spacing: 6) {
                    ForEach(0..<3) { i in
                        Capsule().fill(i < taught.count ? Color.accentColor : Color(nsColor: .separatorColor)).frame(height: 5)
                    }
                }
                .accessibilityElement().accessibilityLabel("\(min(3, taught.count)) of 3")
                Text(known > 0 ? "\(Int((known * 100).rounded()))% sure of it from the first letters." : "What you type here is saved like any other typing.")
                    .font(.callout).foregroundStyle(.secondary)
                if !taught.isEmpty { Button("Teach another") { taught = []; text = ""; focused = true }.buttonStyle(.link) }
            }
            .onAppear {
                focused = true
                tabMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                    guard event.keyCode == 48, event.modifierFlags.intersection([.command, .control, .shift]).isEmpty,
                          let s = model.engine.practise(text), text.count >= 2 else { return event }
                    text += event.modifierFlags.contains(.option) ? s.text : WordStep.next(s.text)
                    return nil
                }
            }
            .onDisappear { if let tabMonitor { NSEvent.removeMonitor(tabMonitor) }; tabMonitor = nil }
        }
    }

    private func submit() {
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard line.count >= 3 else { return }
        if let last = taught.last, last.lowercased() != line.lowercased() { taught = [] }
        model.engine.teach(line)
        taught.append(line)
        text = ""
        focused = true
        model.refresh()
    }
}
