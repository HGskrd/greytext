import SwiftUI

/// Which apps are read. How eagerly each gets suggestions is learned, not set.
struct AppsView: View {
    @ObservedObject var model: StatusModel
    @State private var search = ""

    var body: some View {
        let rows = model.appRows(matching: search)
        VStack(alignment: .leading, spacing: 10) {
            TextField("Search", text: $search).textFieldStyle(.roundedBorder)
            if let error = model.detailError { Text(error).font(.callout).foregroundStyle(.orange) }
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(rows) { row($0) }
                }
                .padding(.bottom, 12)
            }
            .overlay { if rows.isEmpty { Text("No matching apps").foregroundStyle(.secondary) } }
        }
        .padding(.horizontal, 16)
    }

    private func row(_ r: AppRow) -> some View {
        let app = model.app(r.id), note = AppsView.note(r)
        return HStack(spacing: 10) {
            Image(nsImage: app.icon).resizable().frame(width: 24, height: 24).opacity(r.excluded ? 0.45 : 1)
            VStack(alignment: .leading, spacing: 1) {
                Text(app.name).lineLimit(1).foregroundStyle(r.excluded ? .secondary : .primary)
                if let note { Text(note).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
            }
            Spacer(minLength: 8)
            Toggle("Read \(app.name)", isOn: Binding(get: { !r.excluded }, set: { model.setExcluded(r.id, !$0) }))
                .toggleStyle(.switch).labelsHidden().controlSize(.mini)
        }
        .frame(height: 42).help(r.id)
    }

    /// What it has picked up about suggesting in this app.
    static func note(_ r: AppRow) -> String? {
        if r.excluded { return nil }
        guard r.accepts + r.refusals > 0 else { return r.learned ? "Learning" : nil }
        let level = r.threshold < 0.08 ? "Suggests freely" : r.threshold < 0.2 ? "Suggests when fairly sure" : "Suggests only if very sure"
        return "\(level) · took \(r.accepts), dismissed \(r.refusals)"
    }
}
