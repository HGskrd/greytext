import SwiftUI

struct PopoverActions {
    var togglePause: () -> Void = {}
    var installModel: () -> Void = {}
    var reloadModel: () -> Void = {}
    var unlockStorage: () -> Void = {}
    var openAccessibility: () -> Void = {}
    var quit: () -> Void = {}
}

struct StatusRootView: View {
    @ObservedObject var model: StatusModel
    let actions: PopoverActions
    static let width: CGFloat = 340
    static let tableWidth: CGFloat = 440
    private static let listHeight: CGFloat = 420

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if model.section != .home {
                Button { model.section = model.section.back } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "chevron.left").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                        Text(model.section.rawValue).font(.headline)
                        Spacer()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).keyboardShortcut("[", modifiers: .command)
                .accessibilityLabel("Back from \(model.section.rawValue)")
                .padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 12)
            }
            switch model.section {
            case .home: HomeView(model: model, actions: actions)
            case .ngrams: NGramTableView(model: model, unlock: actions.unlockStorage).frame(height: Self.listHeight)
            case .apps: AppsView(model: model).frame(height: Self.listHeight)
            case .forget: ForgetView(model: model, unlock: actions.unlockStorage)
            case .teach: TeachView(model: model, unlock: actions.unlockStorage).padding(.horizontal, 16).padding(.bottom, 16)
            case .accuracy: AccuracyView(report: model.accuracy)
            case .settings: SettingsView(model: model, actions: actions)
            }
        }
        .frame(width: model.section == .ngrams ? Self.tableWidth : Self.width)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// Destructive actions confirm in place; a dialog would close the popover.
struct ConfirmBar: View {
    let question: String
    let action: String
    let confirm: () -> Void
    let cancel: () -> Void
    var body: some View {
        HStack(spacing: 10) {
            Text(question).font(.callout).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
            Button(action, role: .destructive, action: confirm).tint(.red).buttonStyle(.borderedProminent)
        }
        .padding(10)
        .background(Color.red.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
    }
}

struct LockedView: View {
    let unlock: () -> Void
    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "lock").font(.largeTitle).foregroundStyle(.secondary)
            Text("Storage is locked").font(.headline)
            Text("What Greytext has learned is encrypted. Your fingerprint opens it.")
                .foregroundStyle(.secondary).multilineTextAlignment(.center).font(.callout)
            Button { unlock() } label: { Label("Unlock…", systemImage: "touchid") }
        }
        .padding(28).frame(maxWidth: .infinity)
    }
}
