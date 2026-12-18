import Charts
import CoreData
import SwiftUI

struct OverviewView: View {
    @ObservedObject var household: Household
    @Environment(\.managedObjectContext) private var ctx
    @ObservedObject private var sync = SyncEngine.shared
    @FetchRequest private var monthTxns: FetchedResults<Txn>
    @FetchRequest private var connections: FetchedResults<BankConnection>
    @State private var upcoming: [Analytics.Recurring] = []
    @State private var showSettings = UserDefaults.standard.string(forKey: "selectedTab") == "settings"

    init(household: Household) {
        self.household = household
        let start = Analytics.monthStart(Date())
        let r = NSFetchRequest<Txn>(entityName: "Txn")
        r.predicate = Analytics.budgetPredicate(household, from: start, to: Analytics.addMonths(1, to: start))
        r.sortDescriptors = [NSSortDescriptor(key: "date", ascending: false)]
        _monthTxns = FetchRequest(fetchRequest: r)
        let c = NSFetchRequest<BankConnection>(entityName: "BankConnection")
        c.predicate = NSPredicate(format: "household == %@", household)
        c.sortDescriptors = [NSSortDescriptor(key: "institution", ascending: true)]
        _connections = FetchRequest(fetchRequest: c)
    }

    private var categories: [BudgetCategory] { Array(household.categories ?? []) }

    var body: some View {
        NavigationStack {
            List {
                problemsSection
                monthSection
                overBudgetSection
                upcomingSection
                netWorthSection
            }
            .navigationTitle(household.name ?? "Budget")
            .refreshable { await sync.syncAll(force: true) }
            .task(id: sync.lastRun) {
                upcoming = Analytics.recurring(household, ctx: ctx)
                    .filter { !$0.isIncome && $0.nextDate < Date().addingTimeInterval(14 * 86400) }
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    if sync.isSyncing { ProgressView() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showSettings = true } label: { Label("Settings", systemImage: "gearshape") }
                }
            }
            .sheet(isPresented: $showSettings) {
                SettingsView(household: household)
                    .environment(\.managedObjectContext, ctx)
            }
        }
    }

    // MARK: Sections

    @ViewBuilder private var problemsSection: some View {
        let broken = connections.filter { $0.status == "reconnect" || $0.status == "error" }
        if !broken.isEmpty || sync.lastMessage != nil || (connections.isEmpty && sync.canSync == false) {
            Section {
                if connections.isEmpty {
                    Label("No accounts linked yet. Tap the gear to add your Plaid key, then Accounts → + to link.",
                          systemImage: "info.circle")
                }
                ForEach(broken) { c in
                    Label("\(c.institution ?? "A bank") needs attention: \(c.lastError ?? "reconnect in Settings")",
                          systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }
            }
        }
    }

    private var summary: (spent: Double, income: Double, budget: Double, uncategorized: Int) {
        var spent = 0.0, income = 0.0, unc = 0
        for t in monthTxns {
            if t.category?.isIncome == true { income += t.amount } else {
                spent -= t.amount
                if t.category == nil || t.category?.name == "Uncategorized" { unc += 1 }
            }
        }
        let budget = categories.filter { !$0.isIncome && !$0.isTransfer }.map(\.monthlyBudget).reduce(0, +)
        return (spent, income, budget, unc)
    }

    @ViewBuilder private var monthSection: some View {
        let s = summary
        Section(Date().formatted(.dateTime.month(.wide).year())) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline) {
                    Text(Money.format(s.spent, cents: false)).font(.largeTitle.bold()).monospacedDigit()
                    Text("spent").foregroundStyle(.secondary)
                    Spacer()
                    if s.budget > 0 {
                        Text("of \(Money.format(s.budget, cents: false))").foregroundStyle(.secondary)
                    }
                }
                if s.budget > 0 {
                    let dayFraction = dayOfMonthFraction()
                    ProgressView(value: min(s.spent / s.budget, 1))
                        .tint(s.spent / s.budget > dayFraction + 0.1 ? .orange : .green)
                    Text(paceText(spent: s.spent, budget: s.budget, fraction: dayFraction))
                        .font(.footnote).foregroundStyle(.secondary)
                }
                HStack {
                    Label(Money.format(s.income, cents: false), systemImage: "arrow.down.circle")
                        .foregroundStyle(.green)
                    Text("income").foregroundStyle(.secondary)
                    Spacer()
                    Text("Net \(Money.format(s.income - s.spent, cents: false))")
                        .foregroundStyle(s.income - s.spent >= 0 ? .green : .red)
                }
                .font(.subheadline)
            }
            .padding(.vertical, 4)
            if s.uncategorized > 0 {
                NavigationLink {
                    TransactionsView(household: household, initialFilter: .uncategorized, month: Analytics.monthStart(Date()))
                } label: {
                    Label("\(s.uncategorized) uncategorized this month", systemImage: "questionmark.circle")
                }
            }
        }
    }

    private func dayOfMonthFraction() -> Double {
        let cal = Calendar.current
        let day = Double(cal.component(.day, from: Date()))
        let days = Double(cal.range(of: .day, in: .month, for: Date())?.count ?? 30)
        return day / days
    }

    private func paceText(spent: Double, budget: Double, fraction: Double) -> String {
        let expected = budget * fraction
        let diff = spent - expected
        if abs(diff) < budget * 0.03 { return "Right on pace for the month." }
        return diff > 0
            ? "\(Money.format(diff, cents: false)) ahead of an even pace."
            : "\(Money.format(-diff, cents: false)) under an even pace."
    }

    @ViewBuilder private var overBudgetSection: some View {
        let spentBy = Dictionary(grouping: monthTxns.filter { $0.category != nil && $0.category?.isIncome == false },
                                 by: { $0.category!.objectID })
            .mapValues { $0.reduce(0.0) { $0 - $1.amount } }
        let rows = categories
            .filter { !$0.isIncome && !$0.isTransfer && !$0.isAnnual && $0.monthlyBudget > 0 }
            .compactMap { c -> (BudgetCategory, Double)? in
                let s = spentBy[c.objectID] ?? 0
                return s / c.monthlyBudget >= 0.85 ? (c, s) : nil
            }
            .sorted { $0.1 / $0.0.monthlyBudget > $1.1 / $1.0.monthlyBudget }
        if !rows.isEmpty {
            Section("Close to or over budget") {
                ForEach(rows, id: \.0.objectID) { row in
                    let c = row.0, s = row.1
                    HStack {
                        Text(c.displayName)
                        Spacer()
                        Text("\(Money.format(s, cents: false)) / \(Money.format(c.monthlyBudget, cents: false))")
                            .monospacedDigit()
                            .foregroundStyle(s > c.monthlyBudget ? .red : .orange)
                    }
                }
            }
        }
    }

    @ViewBuilder private var upcomingSection: some View {
        let soon = upcoming
        if !soon.isEmpty {
            Section("Bills in the next 2 weeks") {
                ForEach(soon.prefix(8)) { r in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(r.name)
                            Text(r.nextDate.formatted(.dateTime.weekday(.abbreviated).month().day()))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(Money.format(r.amount)).monospacedDigit()
                    }
                }
            }
        }
    }

    @ViewBuilder private var netWorthSection: some View {
        let points = Analytics.netWorthSeries(household)
        if let last = points.last {
            Section("Net worth") {
                VStack(alignment: .leading) {
                    Text(Money.format(last.net, cents: false)).font(.title2.bold()).monospacedDigit()
                    if points.count > 1 {
                        Chart(points) {
                            LineMark(x: .value("Day", $0.day), y: .value("Net worth", $0.net))
                        }
                        .chartYScale(domain: .automatic(includesZero: false))
                        .frame(height: 120)
                    }
                }
            }
        }
    }
}
