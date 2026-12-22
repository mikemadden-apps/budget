import CoreData
import Foundation

enum Analytics {
    static var calendar: Calendar { Calendar.current }

    static func monthStart(_ d: Date) -> Date {
        calendar.date(from: calendar.dateComponents([.year, .month], from: d)) ?? d
    }

    static func addMonths(_ n: Int, to d: Date) -> Date {
        calendar.date(byAdding: .month, value: n, to: d) ?? d
    }

    /// Transactions that count toward budgets: not hidden, not transfers,
    /// in accounts that are in the budget and not hidden.
    static func budgetPredicate(_ h: Household, from: Date, to: Date) -> NSPredicate {
        NSPredicate(format: """
            household == %@ AND hidden == NO AND date >= %@ AND date < %@ \
            AND (account == nil OR (account.includeInBudget == YES AND account.hidden == NO)) \
            AND (category == nil OR category.isTransfer == NO)
            """, h, from as NSDate, to as NSDate)
    }

    static func fetch(_ h: Household, from: Date, to: Date, ctx: NSManagedObjectContext) -> [Txn] {
        let req = NSFetchRequest<Txn>(entityName: "Txn")
        req.predicate = budgetPredicate(h, from: from, to: to)
        req.relationshipKeyPathsForPrefetching = ["category"]
        return (try? ctx.fetch(req)) ?? []
    }

    // MARK: Month

    struct MonthSummary {
        var spentByCategory: [NSManagedObjectID: Double] = [:]
        var income: Double = 0
        var spent: Double = 0
        var uncategorizedCount = 0
    }

    static func summary(_ h: Household, month: Date, ctx: NSManagedObjectContext) -> MonthSummary {
        let start = monthStart(month)
        var s = MonthSummary()
        for t in fetch(h, from: start, to: addMonths(1, to: start), ctx: ctx) {
            if let c = t.category, c.isIncome {
                s.income += t.amount
            } else {
                // Spending is positive; refunds reduce it.
                let v = -t.amount
                if let c = t.category {
                    s.spentByCategory[c.objectID, default: 0] += v
                    if c.name == "Uncategorized" { s.uncategorizedCount += 1 }
                } else {
                    s.uncategorizedCount += 1
                }
                s.spent += v
            }
        }
        return s
    }

    // MARK: Budget suggestions

    struct Suggestion {
        let category: BudgetCategory
        let monthly: Double
        let annual: Bool
        /// Months (out of the lookback) with any spending.
        let activeMonths: Int
        let lookbackMonths: Int
        let average: Double
    }

    static func niceRound(_ v: Double) -> Double {
        guard v > 0 else { return 0 }
        let step: Double = v < 100 ? 5 : v < 500 ? 10 : v < 2000 ? 25 : 50
        return (v / step).rounded(.up) * step
    }

    private static func median(_ xs: [Double]) -> Double {
        guard !xs.isEmpty else { return 0 }
        let s = xs.sorted()
        return s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
    }

    /// Starting budgets from up to 12 full months of history: a typical
    /// (median) month for steady categories, and a yearly total spread over
    /// 12 months for lumpy ones (travel, insurance, tuition…).
    static func suggestions(_ h: Household, ctx: NSManagedObjectContext) -> (items: [Suggestion], income: Double, months: Int) {
        let thisMonth = monthStart(Date())
        var start = addMonths(-12, to: thisMonth)
        let earliestReq = NSFetchRequest<Txn>(entityName: "Txn")
        earliestReq.predicate = NSPredicate(format: "household == %@", h)
        earliestReq.sortDescriptors = [NSSortDescriptor(key: "date", ascending: true)]
        earliestReq.fetchLimit = 1
        if let first = (try? ctx.fetch(earliestReq))?.first?.date {
            // Skip a partial first month.
            let firstFull = monthStart(first) == first ? first : addMonths(1, to: monthStart(first))
            start = max(start, firstFull)
        }
        let n = max(1, calendar.dateComponents([.month], from: start, to: thisMonth).month ?? 1)

        var totals: [NSManagedObjectID: [Double]] = [:]
        var cats: [NSManagedObjectID: BudgetCategory] = [:]
        var income = Array(repeating: 0.0, count: n)
        for t in fetch(h, from: start, to: thisMonth, ctx: ctx) {
            guard let d = t.date, let c = t.category else { continue }
            let i = calendar.dateComponents([.month], from: start, to: monthStart(d)).month ?? 0
            guard i >= 0, i < n else { continue }
            if c.isIncome { income[i] += t.amount; continue }
            cats[c.objectID] = c
            var arr = totals[c.objectID] ?? Array(repeating: 0.0, count: n)
            arr[i] += -t.amount
            totals[c.objectID] = arr
        }

        var items: [Suggestion] = []
        for (id, months) in totals {
            guard let c = cats[id], c.name != "Uncategorized" else { continue }
            let total = months.reduce(0, +)
            guard total > 0 else { continue }
            let active = months.filter { $0 > 0.5 }.count
            let average = total / Double(n)
            let steady = Double(active) >= (Double(n) * 0.75).rounded(.up)
            let monthly = steady ? niceRound(median(months)) : niceRound(average)
            items.append(Suggestion(category: c, monthly: monthly, annual: !steady,
                                    activeMonths: active, lookbackMonths: n, average: average))
        }
        items.sort { $0.monthly > $1.monthly }
        return (items, median(income), n)
    }

    // MARK: Recurring

    struct Recurring: Identifiable {
        var id: String { key }
        let key: String
        let name: String
        let cadence: String
        let days: Double
        let amount: Double
        let lastDate: Date
        let nextDate: Date
        let category: String?
        let isIncome: Bool
        let count: Int
        var monthlyCost: Double { amount * 30.44 / days }
    }

    /// Finds charges that repeat on a schedule at a steady amount.
    static func recurring(_ h: Household, ctx: NSManagedObjectContext) -> [Recurring] {
        let since = addMonths(-13, to: Date())
        let req = NSFetchRequest<Txn>(entityName: "Txn")
        req.predicate = NSPredicate(format: """
            household == %@ AND date >= %@ AND pending == NO \
            AND (account == nil OR account.hidden == NO) \
            AND (category == nil OR category.isTransfer == NO)
            """, h, since as NSDate)
        req.sortDescriptors = [NSSortDescriptor(key: "date", ascending: true)]
        let txns = (try? ctx.fetch(req)) ?? []
        let dismissed = Set((h.recurringMarks ?? []).filter { $0.status == "dismissed" }.compactMap(\.key))

        var groups: [String: [Txn]] = [:]
        for t in txns {
            guard let k = t.merchantKey, !k.isEmpty, abs(t.amount) >= 1 else { continue }
            groups[k + (t.amount > 0 ? "+" : "-"), default: []].append(t)
        }

        let cadences: [(String, Double, ClosedRange<Double>)] = [
            ("Weekly", 7, 6...8), ("Every 2 weeks", 14, 12...16), ("Twice a month", 15.2, 13...17),
            ("Monthly", 30.44, 26...35), ("Every 2 months", 61, 55...67), ("Quarterly", 91, 82...100),
            ("Twice a year", 182, 165...200), ("Yearly", 365, 340...390),
        ]

        var out: [Recurring] = []
        for (key, list) in groups where list.count >= 2 && !dismissed.contains(key) {
            // One charge per day at most (split tenders etc. would confuse intervals).
            var byDay: [Date: Txn] = [:]
            for t in list { if let d = t.date { byDay[calendar.startOfDay(for: d)] = t } }
            let items = byDay.sorted { $0.key < $1.key }
            guard items.count >= 2 else { continue }
            var gaps: [Double] = []
            for i in 1..<items.count {
                gaps.append(items[i].key.timeIntervalSince(items[i - 1].key) / 86400)
            }
            let medGap = median(gaps)
            guard let cadence = cadences.first(where: { $0.2.contains(medGap) }) else { continue }
            // Short cadences need more evidence.
            let needed = cadence.1 >= 300 ? 2 : cadence.1 >= 80 ? 2 : 3
            guard items.count >= needed else { continue }
            let onSchedule = gaps.filter { cadence.2.contains($0) }.count
            guard Double(onSchedule) >= Double(gaps.count) * 0.7 else { continue }
            let last = items.last!
            let amounts = items.map { abs($0.value.amount) }
            let medAmount = median(amounts)
            let recent = Array(amounts.suffix(4))
            let spread = (recent.max() ?? 0) - (recent.min() ?? 0)
            // Bills that vary (utilities) get more leeway than subscriptions;
            // regular shopping at the same store (groceries) isn't a bill.
            let variableBills: Set<String> = ["Gas & Electric", "Water", "Phone", "Internet & Cable", "Insurance"]
            let tolerance = variableBills.contains(last.value.category?.name ?? "") ? 0.6 : 0.2
            guard medAmount > 0, spread / medAmount <= tolerance else { continue }
            // Drop things that stopped: more than 1.6 cycles overdue.
            let next = last.key.addingTimeInterval(cadence.1 * 86400)
            guard Date().timeIntervalSince(next) < cadence.1 * 0.6 * 86400 else { continue }
            out.append(Recurring(key: key, name: last.value.displayMerchant, cadence: cadence.0, days: cadence.1,
                                 amount: abs(last.value.amount), lastDate: last.key, nextDate: next,
                                 category: last.value.category?.name, isIncome: last.value.amount > 0,
                                 count: items.count))
        }
        return out.sorted { $0.nextDate < $1.nextDate }
    }

    // MARK: Net worth

    struct NetWorthPoint: Identifiable {
        var id: Date { day }
        let day: Date
        let assets: Double
        let debts: Double
        var net: Double { assets + debts }
    }

    static func netWorthSeries(_ h: Household) -> [NetWorthPoint] {
        let accounts = (h.accounts ?? []).filter { $0.includeInNetWorth && !$0.hidden && $0.source != "monarch" }
        var events: [(Date, NSManagedObjectID, Double)] = []
        for a in accounts {
            for s in a.snapshots ?? [] { if let d = s.day { events.append((d, a.objectID, s.balance)) } }
        }
        events.sort { $0.0 < $1.0 }
        var current: [NSManagedObjectID: Double] = [:]
        var points: [NetWorthPoint] = []
        var i = 0
        while i < events.count {
            let day = events[i].0
            while i < events.count && events[i].0 == day {
                current[events[i].1] = events[i].2
                i += 1
            }
            let assets = current.values.filter { $0 > 0 }.reduce(0, +)
            let debts = current.values.filter { $0 < 0 }.reduce(0, +)
            points.append(NetWorthPoint(day: day, assets: assets, debts: debts))
        }
        return points
    }
}

enum Money {
    private static let formatter: NumberFormatter = {
        let f = NumberFormatter()
        f.numberStyle = .currency
        f.currencyCode = "USD"
        return f
    }()
    private static let whole: NumberFormatter = {
        let f = NumberFormatter()
        f.numberStyle = .currency
        f.currencyCode = "USD"
        f.maximumFractionDigits = 0
        return f
    }()

    static func format(_ v: Double, cents: Bool = true) -> String {
        (cents ? formatter : whole).string(from: NSNumber(value: v)) ?? "$\(v)"
    }
}

extension Money {
    /// Short form for chart axes: "$412K", "$1.15M". `step` is the gap between
    /// labels, so closely spaced ones get enough decimals to differ.
    static func compact(_ v: Double, step: Double = 0) -> String {
        let a = abs(v)
        let (unit, letter): (Double, String) = a >= 1_000_000 ? (1_000_000, "M") : a >= 10_000 ? (1_000, "K") : (1, "")
        guard unit > 1 else { return format(v, cents: false) }
        var decimals = unit == 1_000_000 ? 1 : 0
        if step > 0 { decimals = max(decimals, min(3, Int((-log10(step / unit)).rounded(.up)))) }
        return (v < 0 ? "-$" : "$") + String(format: "%.\(decimals)f", a / unit) + letter
    }
}

// MARK: Overview charts

extension Analytics {
    struct InvestmentAccount: Identifiable {
        let account: Account
        /// Ends today at the account's current balance.
        let history: [BalancePoint]
        var id: NSManagedObjectID { account.objectID }
    }

    /// Investment accounts that count toward net worth, largest first.
    static func investments(_ h: Household) -> [InvestmentAccount] {
        let today = calendar.startOfDay(for: Date())
        return (h.accounts ?? [])
            .filter { $0.accountKind == .investment && $0.includeInNetWorth && !$0.hidden && $0.source != "monarch" }
            .map { a in
                var points = (a.snapshots ?? []).compactMap { s in s.day.map { BalancePoint(day: $0, value: s.balance) } }
                points.removeAll { $0.day >= today }
                points.append(BalancePoint(day: today, value: a.balance))
                return InvestmentAccount(account: a, history: points.sorted { $0.day < $1.day })
            }
            .sorted { $0.account.balance > $1.account.balance }
    }

    struct MonthFlow: Identifiable {
        let month: Date
        var income = 0.0
        var spent = 0.0
        var id: Date { month }
        var net: Double { income - spent }
        var label: String { month.formatted(.dateTime.month(.abbreviated)) }
    }

    /// Income and spending for this month and the ones before it, leaving out
    /// months from before there was any data.
    static func cashFlow(_ h: Household, months: Int = 6, ctx: NSManagedObjectContext) -> [MonthFlow] {
        let this = monthStart(Date())
        let start = addMonths(1 - months, to: this)
        var flows = (0..<months).map { MonthFlow(month: addMonths($0, to: start)) }
        for t in fetch(h, from: start, to: addMonths(1, to: this), ctx: ctx) {
            guard let d = t.date,
                  let i = calendar.dateComponents([.month], from: start, to: monthStart(d)).month,
                  flows.indices.contains(i) else { continue }
            if t.category?.isIncome == true { flows[i].income += t.amount } else { flows[i].spent -= t.amount }
        }
        return Array(flows.drop { $0.income == 0 && $0.spent == 0 })
    }

    struct PacePoint: Identifiable {
        let series: String
        let day: Int
        let total: Double
        var id: String { "\(series)\(day)" }
    }

    /// Running total of spending by day of the month: this month through
    /// today, and all of last month.
    static func spendingPace(_ h: Household, ctx: NSManagedObjectContext) -> (this: [PacePoint], last: [PacePoint]) {
        let start = monthStart(Date())
        func running(_ name: String, _ from: Date, through days: Int) -> [PacePoint] {
            let txns = fetch(h, from: from, to: addMonths(1, to: from), ctx: ctx).filter { $0.category?.isIncome != true }
            guard !txns.isEmpty else { return [] }
            var byDay = Array(repeating: 0.0, count: days + 1)
            for t in txns {
                guard let d = t.date else { continue }
                byDay[min(calendar.component(.day, from: d), days)] -= t.amount
            }
            var sum = 0.0
            return (1...days).map { sum += byDay[$0]; return PacePoint(series: name, day: $0, total: sum) }
        }
        let previous = addMonths(-1, to: start)
        let length = calendar.range(of: .day, in: .month, for: previous)?.count ?? 30
        return (running("This month", start, through: calendar.component(.day, from: Date())),
                running("Last month", previous, through: length))
    }
}
