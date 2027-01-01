import SwiftUI

/// Everything learned laid out in time. Drag over a stretch to forget it.
struct ForgetView: View {
    @ObservedObject var model: StatusModel
    let unlock: () -> Void
    @State var days: Int? = 30
    @State var brush: ClosedRange<Double>?      // fractions of the plot width
    @State private var confirming = false
    @State private var confirmingAll = false

    private static let gutter: CGFloat = 80, rowHeight: CGFloat = 34, maxRows = 6

    var body: some View {
        if !model.snapshot.storeAvailable { LockedView(unlock: unlock) } else {
            let ribbon = model.ribbon(days: days)
            Group {
                VStack(alignment: .leading, spacing: 14) {
                    HStack {
                        Text("Drag across time to forget it.").foregroundStyle(.secondary).font(.callout)
                        Spacer()
                        Picker("Range", selection: Binding(get: { days ?? 0 }, set: { days = $0 == 0 ? nil : $0; clear() })) {
                            Text("7 days").tag(7); Text("30 days").tag(30); Text("All").tag(0)
                        }
                        .labelsHidden().fixedSize()
                    }
                    if ribbon.rows.isEmpty {
                        Text(days == nil ? "Nothing learned yet." : "Nothing learned in this period.")
                            .foregroundStyle(.secondary).frame(maxWidth: .infinity).padding(.vertical, 60)
                    } else {
                        plot(ribbon)
                    }
                    if let brush { summary(ribbon, brush) }
                    if let error = model.detailError { Text(error).font(.callout).foregroundStyle(.orange) }
                    Divider()
                    HStack {
                        Text("⌃⌥⌘⌫ forgets the last 5 minutes").font(.callout).foregroundStyle(.secondary)
                        Spacer()
                        Button("Everything…", role: .destructive) { confirmingAll = true }
                    }
                    if confirmingAll {
                        ConfirmBar(question: "Delete all saved text and everything learned from it? This cannot be undone.", action: "Forget Everything",
                                   confirm: { model.forgetAll(); confirmingAll = false; clear() }, cancel: { confirmingAll = false })
                    }
                }
                .padding(.horizontal, 16).padding(.bottom, 16)
            }
        }
    }

    private func clear() { brush = nil; confirming = false }

    private func plot(_ ribbon: StatusModel.Ribbon) -> some View {
        let rows = Array(ribbon.rows.prefix(Self.maxRows)), hidden = ribbon.rows.count - rows.count
        let height = CGFloat(rows.count) * Self.rowHeight
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    ForEach(rows) { r in
                        Text(model.app(r.id).name).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                            .padding(.trailing, 8)
                            .frame(width: Self.gutter, height: Self.rowHeight, alignment: .bottomLeading)
                    }
                }
                GeometryReader { g in
                    ZStack(alignment: .topLeading) {
                        Canvas { ctx, size in
                            let w = size.width / CGFloat(StatusModel.Ribbon.bins)
                            for (j, row) in rows.enumerated() {
                                let base = CGFloat(j + 1) * Self.rowHeight
                                ctx.fill(Path(CGRect(x: 0, y: base - 0.5, width: size.width, height: 0.5)), with: .color(.primary.opacity(0.15)))
                                for (i, v) in row.bins.enumerated() where v > 0 {
                                    // Square root keeps short replies visible beside long passages.
                                    let h = max(2, (Self.rowHeight - 6) * CGFloat((Double(v) / Double(ribbon.peak)).squareRoot()))
                                    ctx.fill(Path(CGRect(x: CGFloat(i) * w, y: base - h, width: max(1, w - 1), height: h)), with: .color(.accentColor))
                                }
                            }
                        }
                        if let brush {
                            Rectangle().fill(Color.red.opacity(0.16))
                                .overlay(alignment: .leading) { Rectangle().fill(.red).frame(width: 1.5) }
                                .overlay(alignment: .trailing) { Rectangle().fill(.red).frame(width: 1.5) }
                                .frame(width: max(2, g.size.width * (brush.upperBound - brush.lowerBound)))
                                .offset(x: g.size.width * brush.lowerBound)
                                .allowsHitTesting(false)
                        }
                    }
                    .contentShape(Rectangle())
                    .gesture(DragGesture(minimumDistance: 0).onChanged { d in
                        let a = min(1, max(0, d.startLocation.x / g.size.width)), b = min(1, max(0, d.location.x / g.size.width))
                        brush = min(a, b)...max(a, b)
                        confirming = false
                    }.onEnded { _ in if let b = brush, b.upperBound - b.lowerBound < 0.004 { clear() } })
                }
                .frame(height: height)
            }
            HStack {
                Text(label(ribbon.start)); Spacer(); Text(label((ribbon.start + ribbon.end) / 2)); Spacer(); Text("Now")
            }
            .font(.caption).foregroundStyle(.secondary).padding(.leading, Self.gutter)
            if hidden > 0 { Text("and \(hidden) more \(hidden == 1 ? "app" : "apps"), included when you forget").font(.caption).foregroundStyle(.secondary) }
        }
        .accessibilityElement(children: .ignore).accessibilityLabel("Text learned over time, by app")
    }

    private func label(_ ts: Double) -> String {
        Date(timeIntervalSince1970: ts).formatted(days == 7 ? .dateTime.weekday(.abbreviated).day() : .dateTime.day().month(.abbreviated))
    }

    private func summary(_ ribbon: StatusModel.Ribbon, _ brush: ClosedRange<Double>) -> some View {
        let length = ribbon.end - ribbon.start
        let from = ribbon.start + brush.lowerBound * length
        let to = brush.upperBound >= 0.999 ? Double.greatestFiniteMagnitude : ribbon.start + brush.upperBound * length
        let s = model.selection(from: from, to: to)
        let format = Date.FormatStyle.dateTime.day().month(.abbreviated).hour().minute()
        let when = Date(timeIntervalSince1970: from).formatted(format) + " to " + (to > ribbon.end ? "now" : Date(timeIntervalSince1970: to).formatted(format))
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(when).font(.callout.weight(.semibold))
                    Text(s.snippets == 0 ? "Nothing was learned in this stretch." :
                         "\(s.snippets.formatted()) \(s.snippets == 1 ? "record" : "records"), \(ByteCountFormatter.string(fromByteCount: Int64(s.bytes), countStyle: .file))")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Clear", action: clear)
                Button("Forget…", role: .destructive) { confirming = true }.disabled(s.snippets == 0)
            }
            ForEach(Array(s.samples.enumerated()), id: \.offset) { _, t in
                Text(t).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
            }
            if !s.phrases.isEmpty {
                Text("Weakens: " + s.phrases.map { "“\($0)”" }.joined(separator: ", "))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(3)
            }
            if confirming {
                ConfirmBar(question: "Forget \(s.snippets.formatted()) \(s.snippets == 1 ? "record" : "records")? This cannot be undone.", action: "Forget",
                           confirm: { model.forget(from: from, to: to); clear() }, cancel: { confirming = false })
            }
        }
    }
}
