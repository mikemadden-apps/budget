import CoreData
import SwiftUI

struct OverviewView: View {
    @ObservedObject var household: Household
    @Environment(\.managedObjectContext) private var ctx
    @ObservedObject private var sync = SyncEngine.shared
    @FetchRequest private var monthTxns: FetchedResults<Txn>
    @FetchRequest private var connections: FetchedResults<BankConnection>
    @State private var upcoming: [Analytics.Recurring] = []
    @State private var netWorth: [Analytics.NetWorthPoint] = []
    @State private var investments: [Analytics.InvestmentAccount] = []
    @State private var flows: [Analytics.MonthFlow] = []
    @State private var pace: (this: [Analytics.PacePoint], last: [Analytics.PacePoint]) = ([], [])
    /// Bumped when data changes, to recompute the charts.
    @State private var version = 0
    @State private var wide = false
    /// Screenshots pass -showProblems YES to open the list.
    @State private var showProblems = UserDefaults.standard.bool(forKey: "showProblems")
    @State private var settingsNext = false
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
            ScrollView {
                VStack(spacing: 16) {
                    problemsCard
                    if wide {
                        HStack(alignment: .top, spacing: 16) {
                            VStack(spacing: 16) { spendingCards }
                            VStack(spacing: 16) { moneyCards }
                        }
                    } else {
                        monthCard
                        paceCard
                        investmentsCard
                        netWorthCard
                        cashFlowCard
                        topCategoriesCard
                        budgetWatchCard
                        upcomingCard
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 24)
            }
            .defaultScrollAnchor(Self.demoAnchor)
            .background(Color(uiColor: .systemGroupedBackground))
            .onGeometryChange(for: Bool.self) { $0.size.width >= 700 } action: { wide = $0 }
            .navigationTitle(household.name ?? "Budget")
            .refreshable { await sync.syncAll(force: true) }
            .onReceive(NotificationCenter.default.publisher(for: .NSManagedObjectContextObjectsDidChange, object: ctx)) { _ in
                version += 1
            }
            .task(id: "\(version) \(sync.lastRun?.timeIntervalSince1970 ?? 0)") {
                // Changes arrive in bursts during a sync; wait for a pause.
                if version > 0 { try? await Task.sleep(for: .milliseconds(400)) }
                if !Task.isCancelled { reload() }
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    if sync.isSyncing { ProgressView() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showSettings = true } label: { Label("Settings", systemImage: "gearshape") }
                }
            }
            .sheet(isPresented: $showProblems, onDismiss: {
                // One sheet has to close before the next can open.
                if settingsNext { settingsNext = false; showSettings = true }
            }) {
                ConnectionProblemsSheet(simpleFIN: simpleFINProblems, plaid: plaidProblems) { settingsNext = true }
            }
            .sheet(isPresented: $showSettings) {
                SettingsView(household: household)
                    .environment(\.managedObjectContext, ctx)
            }
        }
    }

    private func reload() {
        upcoming = Analytics.recurring(household, ctx: ctx)
            .filter { !$0.isIncome && $0.nextDate < Date().addingTimeInterval(14 * 86400) }
        netWorth = Analytics.netWorthSeries(household)
        investments = Analytics.investments(household)
        flows = Analytics.cashFlow(household, ctx: ctx)
        pace = Analytics.spendingPace(household, ctx: ctx)
    }

    /// Screenshots pass -overviewAnchor to capture the lower half of the page.
    private static var demoAnchor: UnitPoint? {
        #if DEBUG
        if let y = UserDefaults.standard.string(forKey: "overviewAnchor").flatMap(Double.init) {
            return UnitPoint(x: 0.5, y: y)
        }
        #endif
        return nil
    }

    // MARK: Cards

    @ViewBuilder private var spendingCards: some View {
        monthCard
        paceCard
        topCategoriesCard
        budgetWatchCard
    }

    @ViewBuilder private var moneyCards: some View {
        investmentsCard
        netWorthCard
        cashFlowCard
        upcomingCard
    }

    @ViewBuilder private var investmentsCard: some View {
        if !investments.isEmpty { InvestmentsCard(items: investments) }
    }

    private var netWorthCard: some View { NetWorthCard(points: netWorth) }

    @ViewBuilder private var cashFlowCard: some View {
        if !flows.isEmpty { CashFlowCard(flows: flows) }
    }

    @ViewBuilder private var paceCard: some View {
        if !pace.this.isEmpty || !pace.last.isEmpty {
            SpendingPaceCard(this: pace.this, last: pace.last, budget: summary.budget)
        }
    }

    private var brokenConnections: [BankConnection] {
        connections.filter { $0.status == "reconnect" || $0.status == "error" }
    }

    private var simpleFINProblems: [ConnectionProblem] {
        brokenConnections.filter { $0.provider == "simplefin" }
            .flatMap { ConnectionProblem.parseSimpleFIN($0.lastError ?? "Couldn't sync") }
    }

    private var plaidProblems: [ConnectionProblem] {
        brokenConnections.filter { $0.provider != "simplefin" }.map { c in
            let signIn = c.status == "reconnect"
            return ConnectionProblem(name: c.institution ?? "A bank",
                                     detail: signIn ? "Sign in again" : c.lastError ?? "Couldn't sync", needsSignIn: signIn)
        }
    }

    @ViewBuilder private var problemsCard: some View {
        let problems = simpleFINProblems + plaidProblems
        if !problems.isEmpty {
            Button { showProblems = true } label: {
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    Text(ConnectionProblem.headline(problems)).multilineTextAlignment(.leading)
                    Spacer()
                    Image(systemName: "chevron.right").imageScale(.small).foregroundStyle(.secondary)
                }
                .font(.subheadline)
                .padding(.horizontal, 18)
                .padding(.vertical, 14)
                .background(Color(uiColor: .secondarySystemGroupedBackground),
                            in: RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        } else if connections.isEmpty && !sync.canSync {
            Card {
                Label("No accounts linked yet. Tap the gear to add your Plaid key, then Accounts → + to link.",
                      systemImage: "info.circle")
            }
            .font(.subheadline)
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

    private var monthCard: some View {
        let s = summary
        return VStack(alignment: .leading, spacing: 14) {
            Text(Date().formatted(.dateTime.month(.wide).year()))
                .font(.subheadline.weight(.semibold)).opacity(0.85)
            HStack(alignment: .firstTextBaseline) {
                Text(Money.format(s.spent, cents: false)).font(.system(size: 44, weight: .bold))
                    .lineLimit(1).minimumScaleFactor(0.6)
                Text("spent").opacity(0.85)
                Spacer()
                if s.budget > 0 { Text("of \(Money.format(s.budget, cents: false))").opacity(0.85) }
            }
            if s.budget > 0 {
                let day = dayOfMonthFraction()
                HeroBar(fraction: s.spent / s.budget, marker: day, ahead: s.spent / s.budget > day + 0.1)
                Text(paceText(spent: s.spent, budget: s.budget, fraction: day)).font(.footnote).opacity(0.85)
            }
            HStack(spacing: 10) {
                heroStat("Income", s.income)
                heroStat("Net", s.income - s.spent)
            }
            if s.uncategorized > 0 {
                NavigationLink {
                    TransactionsView(household: household, initialFilter: .uncategorized, month: Analytics.monthStart(Date()))
                } label: {
                    HStack {
                        Label("\(s.uncategorized) uncategorized", systemImage: "questionmark.circle")
                        Spacer()
                        Image(systemName: "chevron.right").imageScale(.small)
                    }
                    .font(.subheadline)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .foregroundStyle(.white)
        .padding(20)
        .background(Theme.hero, in: RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
    }

    private func heroStat(_ title: String, _ value: Double) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption).opacity(0.85)
            Text(Money.format(value, cents: false)).font(.headline)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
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

    /// This month's spending by category.
    private var spentByCategory: [NSManagedObjectID: Double] {
        Dictionary(grouping: monthTxns.filter { $0.category != nil && $0.category?.isIncome == false },
                   by: { $0.category!.objectID })
            .mapValues { $0.reduce(0.0) { $0 - $1.amount } }
    }

    private struct CategorySpend: Identifiable {
        let category: BudgetCategory
        let spent: Double
        var id: NSManagedObjectID { category.objectID }
        var ratio: Double { spent / category.monthlyBudget }
    }

    private var categorySpending: [CategorySpend] {
        let spent = spentByCategory
        return categories.map { CategorySpend(category: $0, spent: spent[$0.objectID] ?? 0) }
    }

    private var topCategories: [CategorySpend] {
        let used = categorySpending.filter { $0.spent >= 0.5 }
        return Array(used.sorted { $0.spent > $1.spent }.prefix(6))
    }

    private var nearBudget: [CategorySpend] {
        let monthly = categorySpending.filter { row in
            let c = row.category
            return !c.isIncome && !c.isTransfer && !c.isAnnual && c.monthlyBudget > 0
        }
        return monthly.filter { $0.ratio >= 0.85 }.sorted { $0.ratio > $1.ratio }
    }

    @ViewBuilder private var topCategoriesCard: some View {
        let rows = topCategories
        if let largest = rows.first?.spent {
            Card(title: "Where it went this month") {
                ForEach(rows) { row in
                    let c = row.category, amount = row.spent
                    NavigationLink {
                        TransactionsView(household: household, initialFilter: .category(c.objectID),
                                         month: Analytics.monthStart(Date()))
                    } label: {
                        categoryRow(c, value: amount / largest, tint: Theme.accent) {
                            Text(Money.format(amount, cents: false))
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    @ViewBuilder private var budgetWatchCard: some View {
        let rows = nearBudget
        if !rows.isEmpty {
            Card(title: "Close to or over budget") {
                ForEach(rows) { row in
                    let c = row.category, amount = row.spent
                    let left = c.monthlyBudget - amount
                    categoryRow(c, value: amount / c.monthlyBudget, tint: left < 0 ? .red : .orange) {
                        Text(left < 0 ? "\(Money.format(-left, cents: false)) over"
                                      : "\(Money.format(left, cents: false)) left")
                            .foregroundStyle(left < 0 ? Color.red : Color.secondary)
                    }
                }
            }
        }
    }

    private func categoryRow(_ c: BudgetCategory, value: Double, tint: Color,
                             @ViewBuilder trailing: () -> some View) -> some View {
        HStack(spacing: 12) {
            EmojiBadge(emoji: c.emoji)
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(c.name ?? "").lineLimit(1)
                    Spacer()
                    trailing().monospacedDigit()
                }
                .font(.subheadline)
                ProgressView(value: min(max(value, 0), 1)).progressViewStyle(.budgetBar).tint(tint)
            }
        }
        .contentShape(Rectangle())
    }

    @ViewBuilder private var upcomingCard: some View {
        if !upcoming.isEmpty {
            Card(title: "Bills in the next 2 weeks") {
                ForEach(upcoming.prefix(8)) { r in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(r.name).lineLimit(1)
                            Text(r.nextDate.formatted(.dateTime.weekday(.abbreviated).month().day()))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(Money.format(r.amount)).monospacedDigit()
                    }
                    .font(.subheadline)
                }
            }
        }
    }
}

/// Spending against the budget, with a tick where an even pace would be today.
private struct HeroBar: View {
    let fraction: Double
    let marker: Double
    let ahead: Bool

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.22)).frame(height: 10)
                Capsule().fill(ahead ? Theme.highlight : .white)
                    .frame(width: fraction <= 0 ? 0 : max(10, geo.size.width * min(fraction, 1)), height: 10)
                RoundedRectangle(cornerRadius: 1).fill(.white)
                    .frame(width: 2, height: 18)
                    .offset(x: geo.size.width * min(marker, 1) - 1)
            }
            .frame(maxHeight: .infinity)
        }
        .frame(height: 18)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Budget used")
        .accessibilityValue(fraction.formatted(.percent.precision(.fractionLength(0))))
    }
}
