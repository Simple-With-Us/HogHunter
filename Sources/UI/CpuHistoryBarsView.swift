import SwiftUI

/// What both CPU history styles say about themselves, so the bars and the
/// line read the same to a pointer and to VoiceOver.
enum CpuHistoryChartCopy {
    static let accessibilityLabel = "CPU over the last 30 minutes"
    static let help = "Last 30 minutes.\u{00A0} Each minute shows its average; empty minutes have no reading."

    static func accessibilityValue(_ values: [Double?]) -> String {
        values.compactMap { $0 }.last.map { String(format: "Last reading %.0f%%", $0) } ?? "No readings"
    }
}

struct CpuHistoryBarsView: View {
    let history: CpuMinuteHistory
    /// The height of the graph.  It fills the width it is given, so the same
    /// view serves a wide dashboard card and a half-width panel column.
    var height: CGFloat = 30

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { timeline in
            let values = history.bars(at: timeline.date)
            GeometryReader { geometry in
                HStack(alignment: .bottom, spacing: 2) {
                    ForEach(Array(values.enumerated()), id: \.offset) { _, value in
                        RoundedRectangle(cornerRadius: 1)
                            .fill(value.map { Severity.forMachineCpu($0).color } ?? .clear)
                            .frame(maxWidth: .infinity)
                            .frame(height: value.map { max(1, geometry.size.height * $0 / 100) } ?? 1)
                    }
                }
                .frame(height: geometry.size.height, alignment: .bottom)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(CpuHistoryChartCopy.accessibilityLabel)
            .accessibilityValue(CpuHistoryChartCopy.accessibilityValue(values))
        }
        .frame(height: height)
        .help(CpuHistoryChartCopy.help)
    }
}

/// The 30-minute line, drawn in the severity color of its latest minute like
/// the bars, with a faint fill under it so it holds its own beside them in a
/// short column.
struct CpuHistoryLineView: View {
    let history: CpuMinuteHistory
    var height: CGFloat = 30

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            let values = history.bars(at: context.date)
            let color = values.compactMap { $0 }.last.map { Severity.forMachineCpu($0).color } ?? .secondary
            Canvas { graphics, size in
                let step = size.width / CGFloat(max(1, values.count - 1))
                func point(_ index: Int, _ value: Double) -> CGPoint {
                    CGPoint(x: CGFloat(index) * step,
                            y: 2 + max(0, size.height - 4) * CGFloat(1 - value / 100))
                }
                // Each unbroken run of minutes is its own stroke and fill, so
                // a minute with no reading leaves a gap rather than a bridge.
                var runs: [[CGPoint]] = []
                var current: [CGPoint] = []
                for (index, value) in values.enumerated() {
                    if let value {
                        current.append(point(index, value))
                    } else if !current.isEmpty {
                        runs.append(current)
                        current = []
                    }
                }
                if !current.isEmpty { runs.append(current) }

                for run in runs {
                    guard let first = run.first, let last = run.last else { continue }
                    if run.count == 1 {
                        graphics.fill(Path(ellipseIn: CGRect(x: first.x - 1.5, y: first.y - 1.5,
                                                            width: 3, height: 3)),
                                      with: .color(color))
                        continue
                    }
                    var line = Path()
                    line.move(to: first)
                    for next in run.dropFirst() { line.addLine(to: next) }
                    var area = line
                    area.addLine(to: CGPoint(x: last.x, y: size.height))
                    area.addLine(to: CGPoint(x: first.x, y: size.height))
                    area.closeSubpath()
                    graphics.fill(area, with: .color(color.opacity(0.15)))
                    graphics.stroke(line, with: .color(color), lineWidth: 1.5)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(CpuHistoryChartCopy.accessibilityLabel)
            .accessibilityValue(CpuHistoryChartCopy.accessibilityValue(values))
        }
        .frame(height: height)
        .help(CpuHistoryChartCopy.help)
    }
}

/// How every 30-minute CPU history chart draws: the drop-down, the dashboard
/// and the server card.  It is local to this Mac and never changes the
/// menu-bar icon (that has its own Menu Bar Shows setting) or any reading.
/// The raw values are what UserDefaults holds; never change them.
enum DashboardCpuChartStyle: String, CaseIterable, Identifiable {
    case historyBars = "History Bars"
    case line = "Line"

    static let preferenceKey = "dashboardCpuChartStyle"
    /// The style shown when nothing is stored (HH-237 chose the line).  The
    /// chart and the Settings picker both read this, so they cannot disagree.
    static let defaultStyle: DashboardCpuChartStyle = .line

    var id: String { rawValue }

    var displayLabel: String {
        switch self {
        case .historyBars: return "History Bars"
        case .line: return "History Line"
        }
    }

    /// A stored value nobody recognises falls back to the default.
    static func resolved(stored: String?) -> DashboardCpuChartStyle {
        stored.flatMap(DashboardCpuChartStyle.init(rawValue:)) ?? defaultStyle
    }
}

/// The style-aware CPU history chart.  Every CPU history graph goes through
/// this view, so the Settings choice reaches the drop-down too.
struct CpuHistoryChartView: View {
    let history: CpuMinuteHistory
    let height: CGFloat
    /// A test seam: when set, it wins over the stored preference, so a render
    /// test can draw both styles without touching UserDefaults.
    private let styleOverride: DashboardCpuChartStyle?
    @AppStorage(DashboardCpuChartStyle.preferenceKey) private var storedStyle = DashboardCpuChartStyle.defaultStyle.rawValue

    init(history: CpuMinuteHistory, height: CGFloat = 30, style: DashboardCpuChartStyle? = nil) {
        self.history = history
        self.height = height
        self.styleOverride = style
    }

    var body: some View {
        switch styleOverride ?? DashboardCpuChartStyle.resolved(stored: storedStyle) {
        case .historyBars:
            CpuHistoryBarsView(history: history, height: height)
        case .line:
            CpuHistoryLineView(history: history, height: height)
        }
    }
}
