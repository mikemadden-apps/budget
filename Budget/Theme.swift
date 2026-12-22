import Charts
import SwiftUI
import UIKit

/// Colors and small pieces shared by every tab. The palette comes from the
/// app icon: green to deep teal, with its yellow for spending.
enum Theme {
    /// Buttons, links, income and gains. Defined in Assets as AccentColor.
    static let accent = Color.accentColor
    static let spending = Color(light: 0xD9942A, dark: 0xC98F1F)
    /// The icon's yellow, for warnings on the green card.
    static let highlight = Color(light: 0xFFD466, dark: 0xFFD466)
    static let hero = LinearGradient(colors: [Color(light: 0x107A58, dark: 0x0E684C),
                                              Color(light: 0x0B475E, dark: 0x0A3A4D)],
                                     startPoint: .topLeading, endPoint: .bottomTrailing)
    static let cardRadius: CGFloat = 22
}

extension Color {
    init(light: UInt32, dark: UInt32) {
        self.init(uiColor: UIColor { $0.userInterfaceStyle == .dark ? UIColor(hex: dark) : UIColor(hex: light) })
    }
}

extension UIColor {
    convenience init(hex: UInt32) {
        self.init(red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
}

/// A rounded panel with a small title, used on Overview.
struct Card<Content: View>: View {
    var title: String?
    @ViewBuilder var content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let title {
                Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                    .accessibilityAddTraits(.isHeader)
            }
            content
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
    }
}

/// A thicker, rounded progress bar in the current tint.
struct BudgetBarStyle: ProgressViewStyle {
    func makeBody(configuration: Configuration) -> some View {
        let fraction = min(max(configuration.fractionCompleted ?? 0, 0), 1)
        Capsule().fill(Color(uiColor: .tertiarySystemFill))
            .overlay(alignment: .leading) {
                GeometryReader { geo in
                    Capsule().fill(.tint)
                        .frame(width: fraction == 0 ? 0 : max(8, geo.size.width * fraction))
                }
            }
            .frame(height: 8)
            .accessibilityValue(Text(fraction.formatted(.percent.precision(.fractionLength(0)))))
    }
}

extension ProgressViewStyle where Self == BudgetBarStyle {
    static var budgetBar: BudgetBarStyle { BudgetBarStyle() }
}

struct EmojiBadge: View {
    let emoji: String?

    var body: some View {
        Text(emoji ?? "❓")
            .font(.body)
            .frame(width: 36, height: 36)
            .background(Color(uiColor: .tertiarySystemFill), in: Circle())
            .accessibilityHidden(true)
    }
}

/// "+$1,204" / "−$310", with an arrow so it doesn't rely on color.
struct ChangeLabel: View {
    let change: Double
    var suffix = ""

    var body: some View {
        let flat = abs(change) < 0.5
        HStack(spacing: 3) {
            if !flat { Image(systemName: change > 0 ? "arrow.up.right" : "arrow.down.right").imageScale(.small) }
            Text(flat ? "No change\(suffix)" : "\(Money.format(abs(change), cents: false))\(suffix)")
        }
        .foregroundStyle(flat ? Color.secondary : change > 0 ? Theme.accent : Color.red)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(flat ? "No change\(suffix)"
                                 : "\(change > 0 ? "Up" : "Down") \(Money.format(abs(change), cents: false))\(suffix)")
    }
}

/// A balance over time. Drag across it (or click, on a Mac) to read a day's value.
struct TrendChart: View {
    let points: [BalancePoint]
    let name: String
    var height: CGFloat = 150
    @State private var picked: Date?

    private var range: ClosedRange<Double> {
        let lo = points.map(\.value).min() ?? 0, hi = points.map(\.value).max() ?? 0
        let pad = max((hi - lo) * 0.15, abs(hi) * 0.002, 1)
        return (lo - pad)...(hi + pad)
    }

    private var pickedPoint: BalancePoint? {
        guard let picked else { return nil }
        return points.min { abs($0.day.timeIntervalSince(picked)) < abs($1.day.timeIntervalSince(picked)) }
    }

    var body: some View {
        let range = self.range
        let step = (range.upperBound - range.lowerBound) / 3
        let fade = LinearGradient(colors: [Theme.accent.opacity(0.22), Theme.accent.opacity(0.02)],
                                  startPoint: .top, endPoint: .bottom)
        Chart {
            ForEach(points) { p in
                AreaMark(x: .value("Day", p.day), yStart: .value("Low", range.lowerBound),
                         yEnd: .value(name, p.value))
                    .foregroundStyle(fade)
                LineMark(x: .value("Day", p.day), y: .value(name, p.value))
                    .foregroundStyle(Theme.accent)
                    .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
            }
            if let p = pickedPoint {
                RuleMark(x: .value("Day", p.day))
                    .foregroundStyle(Color.secondary.opacity(0.5))
                    .annotation(position: .top, overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(p.day.formatted(date: .abbreviated, time: .omitted)).foregroundStyle(.secondary)
                            Text(Money.format(p.value, cents: false)).bold()
                        }
                        .font(.caption)
                        .padding(8)
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
                    }
            }
            if let p = pickedPoint ?? points.last {
                PointMark(x: .value("Day", p.day), y: .value(name, p.value))
                    .foregroundStyle(Theme.accent)
                    .symbolSize(60)
            }
        }
        .chartYScale(domain: range)
        .chartYAxis {
            AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { v in
                AxisGridLine()
                AxisValueLabel {
                    if let d = v.as(Double.self) { Text(Money.compact(d, step: step)) }
                }
            }
        }
        .chartXAxis { AxisMarks(values: .automatic(desiredCount: 4)) }
        .chartXSelection(value: $picked)
        .frame(height: height)
    }
}
