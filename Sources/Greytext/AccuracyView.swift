import SwiftUI

/// A gap means there was nothing to check. A zero is a measured perfect bin.
struct AccuracyView: View {
    let report: AccuracyReport
    @State private var hovered: Int?

    private var selected: AccuracyBin {
        guard let hovered, report.bins.indices.contains(hovered) else { return report.total }
        return report.bins[hovered]
    }
    private func label(_ bin: AccuracyBin) -> String {
        if report.hourly { return bin.start.formatted(.dateTime.hour().minute()) }
        return bin.start.formatted(.dateTime.month(.abbreviated).day())
    }
    private func percent(_ value: Double?) -> String {
        value?.formatted(.percent.precision(.fractionLength(0...1))) ?? "—"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if report.total.shown == 0 {
                Text("No predictions checked yet").font(.headline)
                Text("Keep typing when grey text appears. Your first result will show up here.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(percent(selected.error)).font(.system(size: 24, weight: .semibold)).monospacedDigit()
                    Text("error rate").foregroundStyle(.secondary)
                    Spacer()
                    Text(hovered == nil ? (report.hourly ? "Last 12 hours" : "Last 14 days") : label(selected))
                        .font(.callout).foregroundStyle(.secondary)
                }
                Text("\(selected.misses.formatted()) of \(selected.shown.formatted()) incorrect")
                    .font(.callout).monospacedDigit().foregroundStyle(.secondary)
                    .padding(.top, -8)
                plot
                Divider()
                HStack {
                    Text("Suggestion coverage")
                    Spacer()
                    Text(percent(selected.coverage)).monospacedDigit().fontWeight(.medium)
                }
            }
            Text("Greytext checks the next character you type, including spaces. It skips Tab, Esc, pastes and dictation.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if report.total.shown > 0 {
                Text("Coverage is the share of checked typing positions with a suggestion. Gaps mean no checks.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 16).padding(.bottom, 16)
    }

    private var plot: some View {
        let bins = report.bins
        return VStack(spacing: 4) {
            HStack(spacing: 8) {
                VStack(alignment: .trailing) {
                    Text("100%"); Spacer(); Text("50%"); Spacer(); Text("0%")
                }
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                GeometryReader { geo in
                    Canvas { ctx, size in
                        let step = (size.width - 10) / CGFloat(bins.count - 1)
                        for y in [CGFloat(5), size.height / 2, size.height - 5] {
                            var line = Path()
                            line.move(to: CGPoint(x: 0, y: y))
                            line.addLine(to: CGPoint(x: size.width, y: y))
                            ctx.stroke(line, with: .color(.secondary.opacity(0.25)), lineWidth: 0.75)
                        }
                        var prev: CGPoint?
                        for (i, bin) in bins.enumerated() {
                            let x = 5 + CGFloat(i) * step
                            if i == hovered {
                                ctx.fill(Path(CGRect(x: x - 0.5, y: 1, width: 1, height: size.height - 2)),
                                         with: .color(.secondary.opacity(0.45)))
                            }
                            guard let error = bin.error else { prev = nil; continue }
                            let pt = CGPoint(x: x, y: 5 + (size.height - 10) * (1 - error))
                            if let prev {
                                var line = Path()
                                line.move(to: prev)
                                line.addLine(to: pt)
                                ctx.stroke(line, with: .color(.accentColor), lineWidth: 1.8)
                            }
                            let radius: CGFloat = i == hovered ? 4.5 : 3
                            ctx.fill(Path(ellipseIn: CGRect(x: pt.x-radius, y: pt.y-radius, width: radius*2, height: radius*2)),
                                     with: .color(.accentColor))
                            prev = pt
                        }
                    }
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let p):
                            let fraction = (p.x - 5) / max(1, geo.size.width - 10)
                            hovered = min(bins.count - 1, max(0, Int((fraction * CGFloat(bins.count - 1)).rounded())))
                        case .ended: hovered = nil
                        }
                    }
                }
            }
            .frame(height: 106)
            HStack {
                Text(label(bins[0]))
                Spacer()
                Text(label(bins[bins.count/2]))
                Spacer()
                Text(report.hourly ? "Now" : "Today")
            }
            .padding(.leading, 32).font(.caption).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Next character error rate")
        .accessibilityValue(bins.filter { $0.shown > 0 }.map { "\(label($0)), \(percent($0.error)) from \($0.shown) checks" }.joined(separator: ". "))
    }
}
