import AppKit
import GhostCore
import SwiftUI

struct NGramTableView: View {
    @ObservedObject var model: StatusModel
    let unlock: () -> Void
    @State private var forgetting: (row: NGramRow, matches: Int)?

    private static let nCol: CGFloat = 24
    private static let countCol: CGFloat = 42
    private static let purityCol: CGFloat = 42

    var body: some View {
        if !model.snapshot.storeAvailable { LockedView(unlock: unlock) } else {
            let rows = model.displayedNGrams
            let maxWords = model.displayedMaxWords
            VStack(alignment: .leading, spacing: 10) {
                header
                controls
                if let f = forgetting {
                    ConfirmBar(question: "Forget “\(f.row.text)”? This removes \(f.matches) recurring \(f.matches == 1 ? "n-gram" : "n-grams") containing it.",
                               action: "Forget", confirm: { model.forget(f.row); forgetting = nil }, cancel: { forgetting = nil })
                }
                if let error = model.detailError { Text(error).font(.callout).foregroundStyle(.orange) }
                if rows.isEmpty {
                    Text(model.ngramSearch.isEmpty ? "Nothing has come up twice yet." : "No matching n-grams.")
                        .foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(.top, 60)
                    Spacer()
                } else {
                    VStack(spacing: 0) {
                        columnHeader
                        ScrollView {
                            LazyVStack(spacing: 0) {
                                ForEach(rows) { item in
                                    NGramRowView(
                                        item: item,
                                        nCol: Self.nCol,
                                        countCol: Self.countCol,
                                        purityCol: Self.purityCol,
                                        onToggleWithheld: {
                                            if item.withheld { model.suggestAgain(item.row) }
                                            else { model.mute(item.row) }
                                        },
                                        onForget: {
                                            forgetting = (item.row, model.snippetCount(containing: item.row.text))
                                        }
                                    )
                                    Divider()
                                }
                            }
                        }
                        Divider()
                        footer(count: rows.count, maxWords: maxWords)
                    }
                }
            }
            .padding(.horizontal, 16)
        }
    }

    private var header: some View {
        let filters = model.displayedFilters
        return HStack(spacing: 3) {
            ForEach(filters, id: \.self) { filter in
                let selected = model.ngramFilter == filter
                Button { model.ngramFilter = filter; forgetting = nil } label: {
                    Text(filter.label)
                        .font(.system(size: 11.5, weight: selected ? .semibold : .regular))
                        .monospacedDigit()
                        .foregroundStyle(selected ? .primary : .secondary)
                        .padding(.horizontal, 6.5).padding(.vertical, 3)
                        .background(selected ? Color.primary.opacity(0.1) : .clear, in: RoundedRectangle(cornerRadius: 5))
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
            Spacer(minLength: 0)
        }
    }

    private var controls: some View {
        HStack(spacing: 8) {
            TextField("Search n-grams", text: $model.ngramSearch)
                .textFieldStyle(.roundedBorder)
            Picker("Sort", selection: $model.ngramSort) {
                ForEach(NGramRow.Sort.allCases, id: \.self) { s in
                    Text(s.rawValue).tag(s)
                }
            }
            .labelsHidden().fixedSize()
        }
    }

    private var columnHeader: some View {
        VStack(spacing: 4) {
            HStack(spacing: 6) {
                Text(model.ngramFilter == .exact(1) ? "TOKEN" : "CONTEXT → CONTINUATION")
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text("N").frame(width: Self.nCol, alignment: .trailing)
                Text("COUNT").frame(width: Self.countCol, alignment: .trailing)
                Text("P").frame(width: Self.purityCol, alignment: .trailing)
            }
            .font(.system(size: 9.5, weight: .semibold))
            .foregroundStyle(.tertiary)
            Divider()
        }
    }

    private func footer(count: Int, maxWords: Int) -> some View {
        HStack {
            Text("\(count.formatted()) \(count == 1 ? "row" : "rows")")
            if maxWords >= 2 { Text("· up to \(maxWords) words") }
            Spacer()
            Text("P = P(next | context)")
        }
        .font(.system(size: 10.5))
        .foregroundStyle(.tertiary)
        .padding(.top, 7)
        .padding(.bottom, 10)
    }
}

/// Isolated row view so hovering during scrolling invalidates only a single row,
/// never the parent list, filter bar, or sibling rows.
private struct NGramRowView: View, Equatable {
    let item: DisplayNGramRow
    let nCol: CGFloat
    let countCol: CGFloat
    let purityCol: CGFloat
    let onToggleWithheld: () -> Void
    let onForget: () -> Void
    @State private var hovered = false

    static func == (lhs: NGramRowView, rhs: NGramRowView) -> Bool {
        lhs.item == rhs.item
    }

    var body: some View {
        let r = item.row
        let toggleLabel = item.withheld ? "Suggest again" : "Mute"
        HStack(alignment: .center, spacing: 6) {
            VStack(alignment: .leading, spacing: 2) {
                ngramLabel(r)
                    .font(.system(size: 12.5))
                    .lineLimit(2)
                if !item.caption.isEmpty {
                    Text(item.caption).font(.system(size: 10.5)).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Group {
                if hovered {
                    HStack(spacing: 4) {
                        Button(action: onToggleWithheld) {
                            Image(systemName: item.withheld ? "arrow.uturn.backward" : "eye.slash")
                                .frame(width: 24, height: 24).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).foregroundStyle(.secondary).help(toggleLabel)

                        if r.count > 0 {
                            Button(action: onForget) {
                                Image(systemName: "trash")
                                    .frame(width: 24, height: 24).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain).foregroundStyle(.secondary).help("Forget")
                        }
                    }
                } else {
                    HStack(spacing: 6) {
                        Text(item.wordsText)
                            .foregroundStyle(.tertiary)
                            .frame(width: nCol, alignment: .trailing)
                        Text(item.countText)
                            .foregroundStyle(.secondary)
                            .frame(width: countCol, alignment: .trailing)
                        Text(item.purityText)
                            .foregroundStyle(item.highlightPurity ? .primary : .secondary)
                            .frame(width: purityCol, alignment: .trailing)
                    }
                    .font(.system(size: 11.5).monospacedDigit())
                }
            }
            .frame(width: nCol + countCol + purityCol + 12, alignment: .trailing)
        }
        .padding(.vertical, 7)
        .contentShape(Rectangle())
        .onHover { hovered = $0 }
        .contextMenu {
            Button("Copy") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(r.text, forType: .string)
            }
            Button(toggleLabel, action: onToggleWithheld)
            if r.count > 0 { Button("Forget…", role: .destructive, action: onForget) }
        }
        .accessibilityAction(named: toggleLabel, onToggleWithheld)
        .accessibilityAction(named: "Forget", onForget)
    }

    @ViewBuilder
    private func ngramLabel(_ r: NGramRow) -> some View {
        if r.context.isEmpty {
            Text(r.continuation)
                .strikethrough(item.withheld)
                .foregroundStyle(item.withheld ? .secondary : .primary)
        } else {
            (Text(r.context).foregroundColor(.secondary)
             + Text(" → ").foregroundColor(.secondary.opacity(0.6))
             + Text(r.continuation).fontWeight(item.withheld ? .regular : .medium).foregroundColor(item.withheld ? .secondary : .primary))
                .strikethrough(item.withheld)
        }
    }
}
