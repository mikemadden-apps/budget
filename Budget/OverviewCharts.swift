import Charts
import CoreData
import SwiftUI

enum HistoryRange: String, CaseIterable, Identifiable {
    case month = "1M", quarter = "3M", year = "1Y", all = "All"
    var id: String { rawValue }

    var start: Date? {
        let today = Calendar.current.startOfDay(for: Date())
        switch self {
        case .month: return Analytics.addMonths(-1, to: today)
        case .quarter: return Analytics.addMonths(-3, to: today)
        case .year: return Analytics.addMonths(-12, to: today)
        case .all: return nil
        }
    }
}

/// Total invested, how it has moved, and each account's share.
struct InvestmentsCard: View {
    let items: [Analytics.InvestmentAccount]
    @AppStorage("investmentRange") private var stored = HistoryRange.all
    @State private var showAll = false
    private let shortList = 5

    private var firstDay: Date { items.compactMap { $0.history.first?.day }.min() ?? Date() }

    /// Only the ranges shorter than the history there is.
    private var ranges: [HistoryRange] {
        let first = firstDay
        return HistoryRange.allCases.filter { r in r.start.map { $0 > first } ?? true }
    }

    var body: some View {
        let range = ranges.contains(stored) ? stored : .all
        let histories = items.map(\.history)
        let points = BalanceHistory.total(histories, from: range.start)
        let total = items.map(\.account.balance).reduce(0, +)
        Card(title: "Investments") {
            VStack(alignment: .leading, spacing: 2) {
                Text(Money.format(total, cents: false)).font(.title.bold())
                if let first = points.first, points.count > 1 {
                    ChangeLabel(change: BalanceHistory.change(points),
                                suffix: " since \(Self.dayText(first.day))")
                        .font(.subheadline)
                }
            }
            if points.count > 1 {
                TrendChart(points: points, name: "Investments")
                if ranges.count > 1 {
                    Picker("Period", selection: Binding(get: { range }, set: { stored = $0 })) {
                        ForEach(ranges) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                }
                Text(BalanceHistory.hasLateStart(histories, from: range.start)
                     ? "Changes in balance, including money added or taken out. Accounts added partway are counted at their first balance before that."
                     : "Changes in balance, including money added or taken out.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Text("The chart fills in as balances are recorded each day.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Divider()
            let largest = max(items.first?.account.balance ?? 0, 1)
            ForEach(showAll ? items : Array(items.prefix(shortList))) { item in
                NavigationLink { AccountDetailView(account: item.account) } label: {
                    InvestmentRow(item: item, total: total, largest: largest, from: range.start)
                }
                .buttonStyle(.plain)
            }
            if items.count > shortList {
                Button(showAll ? "Show fewer" : "Show all \(items.count) accounts") {
                    withAnimation { showAll.toggle() }
                }
                .font(.subheadline)
            }
        }
    }

    static func dayText(_ d: Date) -> String {
        Calendar.current.isDate(d, equalTo: Date(), toGranularity: .year)
            ? d.formatted(.dateTime.month(.abbreviated).day())
            : d.formatted(.dateTime.month(.abbreviated).day().year())
    }
}

private struct InvestmentRow: View {
    let item: Analytics.InvestmentAccount
    let total: Double
    let largest: Double
    let from: Date?

    var body: some View {
        let a = item.account
        let points = BalanceHistory.total([item.history], from: from)
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(a.displayName).lineLimit(1)
                if a.isStale {
                    Image(systemName: "clock.badge.exclamationmark").foregroundStyle(.orange).imageScale(.small)
                        .accessibilityLabel("Balance is out of date")
                }
                Spacer()
                Text(Money.format(a.balance, cents: false)).monospacedDigit()
            }
            ProgressView(value: min(max(a.balance / largest, 0), 1)).progressViewStyle(.budgetBar)
                .accessibilityHidden(true)
            HStack {
                if total > 0, a.balance > 0 {
                    Text("\((a.balance / total).formatted(.percent.precision(.fractionLength(0)))) of total")
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if points.count > 1 { ChangeLabel(change: BalanceHistory.change(points)) }
            }
            .font(.caption)
        }
        .contentShape(Rectangle())
    }
}

struct NetWorthCard: View {
    let points: [Analytics.NetWorthPoint]

    var body: some View {
        if let last = points.last {
            Card(title: "Net worth") {
                Text(Money.format(last.net, cents: false)).font(.title.bold())
                HStack {
                    Text("Assets \(Money.format(last.assets, cents: false))")
                    Spacer()
                    Text("Debts \(Money.format(-last.debts, cents: false))")
                }
                .font(.subheadline).foregroundStyle(.secondary)
                if points.count > 1 {
                    TrendChart(points: points.map { BalancePoint(day: $0.day, value: $0.net) }, name: "Net worth")
                }
            }
        }
    }
}

/// This month's running total against last month's.
struct SpendingPaceCard: View {
    let this: [Analytics.PacePoint]
    let last: [Analytics.PacePoint]
    let budget: Double
    @State private var picked: Int?

    private func value(_ points: [Analytics.PacePoint], _ day: Int) -> Double? {
        points.isEmpty || day < 1 ? nil : points[min(day, points.count) - 1].total
    }

    private var headline: String {
        guard let now = this.last, let then = value(last, now.day) else { return "Spending so far this month" }
        let diff = now.total - then
        if abs(diff) < 1 { return "Same as this point last month" }
        return "\(Money.format(abs(diff), cents: false)) \(diff > 0 ? "more" : "less") than this point last month"
    }

    private var detail: String {
        guard let day = picked, (1...31).contains(day) else { return "Total spent by day of the month" }
        var parts = ["Day \(day)"]
        if let now = this.last, day <= now.day, let v = value(this, day) {
            parts.append("this month \(Money.format(v, cents: false))")
        }
        if let v = value(last, day) { parts.append("last month \(Money.format(v, cents: false))") }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        let top = max(this.last?.total ?? 0, last.map(\.total).max() ?? 0, budget) * 1.12
        Card(title: "Spending pace") {
            VStack(alignment: .leading, spacing: 2) {
                Text(headline).font(.headline)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Chart {
                if budget > 0 {
                    RuleMark(y: .value("Budget", budget))
                        .foregroundStyle(Color.secondary)
                        .lineStyle(StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
                        .annotation(position: .top, alignment: .leading) {
                            Text("Budget \(Money.format(budget, cents: false))").font(.caption2).foregroundStyle(.secondary)
                        }
                }
                ForEach(last + this) { p in
                    LineMark(x: .value("Day", p.day), y: .value("Spent", p.total))
                        .foregroundStyle(by: .value("Month", p.series))
                        .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                }
                if let p = this.last {
                    PointMark(x: .value("Day", p.day), y: .value("Spent", p.total))
                        .foregroundStyle(Theme.accent).symbolSize(60)
                }
                if let picked { RuleMark(x: .value("Day", picked)).foregroundStyle(Color.secondary.opacity(0.5)) }
            }
            .chartForegroundStyleScale(["This month": Theme.accent, "Last month": Color.gray.opacity(0.6)])
            .chartXScale(domain: 1...31)
            .chartYScale(domain: 0...max(top, 1))
            .chartXAxis { AxisMarks(values: [1, 8, 15, 22, 29]) }
            .chartYAxis {
                AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { v in
                    AxisGridLine()
                    AxisValueLabel { if let d = v.as(Double.self) { Text(Money.compact(d)) } }
                }
            }
            .chartXSelection(value: $picked)
            .frame(height: 190)
        }
    }
}

struct CashFlowCard: View {
    let flows: [Analytics.MonthFlow]
    @State private var picked: String?

    private var headline: String {
        // This month isn't over, so it doesn't count toward the average.
        let full = flows.filter { $0.month < Analytics.monthStart(Date()) }
        guard !full.isEmpty else { return "This month so far" }
        let avg = full.map(\.net).reduce(0, +) / Double(full.count)
        let amount = Money.format(abs(avg), cents: false)
        return avg >= 0 ? "\(amount) a month left over" : "\(amount) a month more out than in"
    }

    private var detail: String {
        if let f = flows.first(where: { $0.label == picked }) {
            return "\(f.label) · in \(Money.format(f.income, cents: false)) · out \(Money.format(f.spent, cents: false))"
        }
        let n = flows.filter { $0.month < Analytics.monthStart(Date()) }.count
        return n == 0 ? "Money in and out" : "Average of the last \(n == 1 ? "full month" : "\(n) full months")"
    }

    var body: some View {
        Card(title: "Income and spending") {
            VStack(alignment: .leading, spacing: 2) {
                Text(headline).font(.headline)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Chart {
                ForEach(flows) { f in
                    bar(f, "Income", f.income)
                    bar(f, "Spending", f.spent)
                }
            }
            .chartForegroundStyleScale(["Income": Theme.accent, "Spending": Theme.spending])
            .chartYAxis {
                AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { v in
                    AxisGridLine()
                    AxisValueLabel { if let d = v.as(Double.self) { Text(Money.compact(d)) } }
                }
            }
            .chartXSelection(value: $picked)
            .frame(height: 190)
        }
    }

    private func bar(_ f: Analytics.MonthFlow, _ kind: String, _ value: Double) -> some ChartContent {
        BarMark(x: .value("Month", f.label), y: .value("Amount", value), width: .fixed(14))
            .foregroundStyle(by: .value("Kind", kind))
            .position(by: .value("Kind", kind), span: .fixed(32))
            .cornerRadius(4)
            .opacity(picked == nil || picked == f.label ? 1 : 0.4)
    }
}
