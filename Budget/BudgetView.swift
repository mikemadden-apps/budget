import CoreData
import SwiftUI

struct BudgetView: View {
    @ObservedObject var household: Household
    @State private var month = Analytics.monthStart(Date())
    @State private var showSuggestions = false

    var body: some View {
        NavigationStack {
            BudgetMonthList(household: household, month: month)
                .navigationTitle(month.formatted(.dateTime.month(.wide).year()))
                .toolbar {
                    ToolbarItemGroup(placement: .topBarLeading) {
                        Button { month = Analytics.addMonths(-1, to: month) } label: { Image(systemName: "chevron.left") }
                        Button { month = Analytics.addMonths(1, to: month) } label: { Image(systemName: "chevron.right") }
                            .disabled(month >= Analytics.monthStart(Date()))
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button { showSuggestions = true } label: { Label("Suggest budgets", systemImage: "wand.and.stars") }
                    }
                }
                .sheet(isPresented: $showSuggestions) { SuggestionsView(household: household) }
        }
    }
}

struct BudgetMonthList: View {
    @ObservedObject var household: Household
    let month: Date
    @FetchRequest private var txns: FetchedResults<Txn>
    @FetchRequest private var yearTxns: FetchedResults<Txn>
    @FetchRequest private var categories: FetchedResults<BudgetCategory>
    @State private var editing: BudgetCategory?

    init(household: Household, month: Date) {
        self.household = household
        self.month = month
        let r = NSFetchRequest<Txn>(entityName: "Txn")
        r.predicate = Analytics.budgetPredicate(household, from: month, to: Analytics.addMonths(1, to: month))
        r.sortDescriptors = [NSSortDescriptor(key: "date", ascending: false)]
        _txns = FetchRequest(fetchRequest: r)
        // Year to date, for categories budgeted yearly.
        let yearStart = Calendar.current.date(from: Calendar.current.dateComponents([.year], from: month)) ?? month
        let y = NSFetchRequest<Txn>(entityName: "Txn")
        y.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
            Analytics.budgetPredicate(household, from: yearStart, to: Analytics.addMonths(1, to: month)),
            NSPredicate(format: "category.budgetStyle == %@", "annual"),
        ])
        y.sortDescriptors = [NSSortDescriptor(key: "date", ascending: false)]
        _yearTxns = FetchRequest(fetchRequest: y)
        let c = NSFetchRequest<BudgetCategory>(entityName: "BudgetCategory")
        c.predicate = NSPredicate(format: "household == %@ AND isTransfer == NO", household)
        c.sortDescriptors = [NSSortDescriptor(key: "sortOrder", ascending: true)]
        _categories = FetchRequest(fetchRequest: c)
    }

    private var spent: [NSManagedObjectID: Double] {
        var d: [NSManagedObjectID: Double] = [:]
        for t in txns { if let c = t.category { d[c.objectID, default: 0] += c.isIncome ? t.amount : -t.amount } }
        return d
    }

    private var ytd: [NSManagedObjectID: Double] {
        var d: [NSManagedObjectID: Double] = [:]
        for t in yearTxns { if let c = t.category { d[c.objectID, default: 0] -= t.amount } }
        return d
    }

    private var groups: [(String, [BudgetCategory])] {
        let spent = self.spent
        let visible = categories.filter { $0.monthlyBudget > 0 || abs(spent[$0.objectID] ?? 0) >= 0.5 }
        let byGroup = Dictionary(grouping: visible) { $0.group ?? "Other" }
        return byGroup.sorted {
            (Categorizer.groupOrder.firstIndex(of: $0.key) ?? 99) < (Categorizer.groupOrder.firstIndex(of: $1.key) ?? 99)
        }
        .map { ($0.key, $0.value) }
    }

    var body: some View {
        let spent = self.spent
        let ytd = self.ytd
        let expenseCats = categories.filter { !$0.isIncome }
        let budgeted = expenseCats.map(\.monthlyBudget).reduce(0, +)
        let totalSpent = expenseCats.map { spent[$0.objectID] ?? 0 }.reduce(0, +)
            + txns.filter { $0.category == nil }.reduce(0.0) { $0 - $1.amount }
        let income = categories.filter(\.isIncome).map { spent[$0.objectID] ?? 0 }.reduce(0, +)
        let plannedIncome = categories.filter(\.isIncome).map(\.monthlyBudget).reduce(0, +)

        List {
            Section {
                totalsRow("Income", actual: income, planned: plannedIncome, isIncome: true)
                totalsRow("Expenses", actual: totalSpent, planned: budgeted, isIncome: false)
                if plannedIncome > 0 || budgeted > 0 {
                    LabeledContent("Left to budget") {
                        Text(Money.format(plannedIncome - budgeted, cents: false)).monospacedDigit()
                            .foregroundStyle(plannedIncome - budgeted >= 0 ? Theme.accent : .red)
                    }
                }
            }
            if budgeted == 0 {
                Section {
                    Label("No budgets yet. Tap the wand to set starting budgets from your spending history.",
                          systemImage: "wand.and.stars")
                }
            }
            ForEach(groups, id: \.0) { group in
                Section(group.0) {
                    ForEach(group.1) { c in
                        Button { editing = c } label: {
                            CategoryBudgetRow(category: c, spent: spent[c.objectID] ?? 0, ytd: ytd[c.objectID] ?? 0,
                                              month: month)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .sheet(item: $editing) { c in
            CategoryBudgetEditor(category: c, household: household, month: month)
        }
    }

    private func totalsRow(_ title: String, actual: Double, planned: Double, isIncome: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title).bold()
                Spacer()
                Text("\(Money.format(actual, cents: false)) of \(Money.format(planned, cents: false))").monospacedDigit()
            }
            if planned > 0 {
                ProgressView(value: min(max(actual / planned, 0), 1)).progressViewStyle(.budgetBar)
                    .tint(isIncome ? Theme.accent : (actual > planned ? .red : Theme.accent))
            }
        }
    }
}

struct CategoryBudgetRow: View {
    @ObservedObject var category: BudgetCategory
    let spent: Double
    let ytd: Double
    let month: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(category.displayName)
                if category.isAnnual {
                    Text("yearly").font(.caption2).padding(.horizontal, 5).padding(.vertical, 1)
                        .background(.quaternary, in: Capsule())
                }
                Spacer()
                Text(Money.format(spent, cents: false)).monospacedDigit()
                if category.monthlyBudget > 0 {
                    Text("/ \(Money.format(category.monthlyBudget, cents: false))")
                        .monospacedDigit().foregroundStyle(.secondary)
                }
            }
            if category.isAnnual, category.monthlyBudget > 0 {
                let annual = category.monthlyBudget * 12
                ProgressView(value: min(max(ytd / annual, 0), 1)).progressViewStyle(.budgetBar).tint(ytd > annual ? .red : .purple)
                Text("\(Money.format(ytd, cents: false)) of \(Money.format(annual, cents: false)) this year")
                    .font(.caption).foregroundStyle(.secondary)
            } else if category.monthlyBudget > 0 {
                let ratio = spent / category.monthlyBudget
                ProgressView(value: min(max(ratio, 0), 1)).progressViewStyle(.budgetBar)
                    .tint(category.isIncome ? Theme.accent : ratio > 1 ? .red : ratio > 0.85 ? .orange : Theme.accent)
                if !category.isIncome {
                    let left = category.monthlyBudget - spent
                    Text(left >= 0 ? "\(Money.format(left, cents: false)) left" : "\(Money.format(-left, cents: false)) over")
                        .font(.caption).foregroundStyle(left >= 0 ? Color.secondary : Color.red)
                }
            }
        }
        .contentShape(Rectangle())
    }
}

struct CategoryBudgetEditor: View {
    @ObservedObject var category: BudgetCategory
    let household: Household
    let month: Date
    @Environment(\.dismiss) private var dismiss
    @State private var amount: Double = 0
    @State private var annual = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Budget", selection: $annual) {
                        Text("Monthly").tag(false)
                        Text("Yearly").tag(true)
                    }
                    .pickerStyle(.segmented)
                    LabeledContent(annual ? "Per year" : "Per month") {
                        TextField("0", value: $amount, format: .currency(code: "USD"))
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                    }
                } footer: {
                    Text(annual ? "For lumpy spending like travel, insurance or tuition: tracked against a yearly total (\(Money.format(amount / 12, cents: false))/month set aside)."
                                : "Tracked against this amount every month.")
                }
                Section("This month") {
                    NavigationLink("See transactions") {
                        TransactionsView(household: household, initialFilter: .category(category.objectID), month: month)
                    }
                }
            }
            .navigationTitle(category.displayName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        category.budgetStyle = annual ? "annual" : "monthly"
                        category.monthlyBudget = annual ? amount / 12 : amount
                        Persistence.shared.save()
                        dismiss()
                    }
                }
            }
            .onAppear {
                annual = category.isAnnual
                amount = annual ? category.monthlyBudget * 12 : category.monthlyBudget
            }
        }
        .presentationDetents([.medium, .large])
    }
}

struct SuggestionsView: View {
    @ObservedObject var household: Household
    @Environment(\.managedObjectContext) private var ctx
    @Environment(\.dismiss) private var dismiss
    @State private var items: [Analytics.Suggestion] = []
    @State private var income: Double = 0
    @State private var months = 0
    @State private var selected: Set<NSManagedObjectID> = []
    @State private var loaded = false
    /// Budgeted categories with nothing spent in the months looked at.
    @State private var unused: [BudgetCategory] = []

    private var everything: Set<NSManagedObjectID> {
        Set(items.map(\.category.objectID)).union(unused.map(\.objectID))
    }

    var body: some View {
        NavigationStack {
            List {
                if !loaded {
                    ProgressView()
                } else if items.isEmpty {
                    ContentUnavailableView("Not enough history yet", systemImage: "calendar.badge.clock",
                                           description: Text("Link accounts or import your Monarch history, then try again."))
                } else {
                    Section {
                        Text("From your last \(months) full month\(months == 1 ? "" : "s"): a typical month for steady categories, and a yearly total for lumpy ones. Typical monthly income: \(Money.format(income, cents: false)).")
                            .font(.footnote).foregroundStyle(.secondary)
                        HStack {
                            Button("Select all") { selected = everything }
                            Spacer()
                            Button("Select none") { selected = [] }
                        }
                        .buttonStyle(.borderless)
                    }
                    let total = items.filter { selected.contains($0.category.objectID) }.map(\.monthly).reduce(0, +)
                    Section("Selected total: \(Money.format(total, cents: false))/month") {
                        ForEach(items, id: \.category.objectID) { s in
                            Button { toggle(s.category.objectID) } label: { row(s) }
                                .buttonStyle(.plain)
                        }
                    }
                    if !unused.isEmpty {
                        Section {
                            ForEach(unused) { c in
                                Button { toggle(c.objectID) } label: { unusedRow(c) }.buttonStyle(.plain)
                            }
                        } header: {
                            Text("Budgeted, but nothing spent")
                        } footer: {
                            Text("Select one to set its budget to $0, for example after moving its transactions to Transfers.")
                        }
                    }
                }
            }
            .navigationTitle("Suggested budgets")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply") { apply() }.disabled(selected.isEmpty)
                }
            }
            .task {
                let r = Analytics.suggestions(household, ctx: ctx)
                items = r.items
                income = r.income
                months = r.months
                let used = Set(r.items.map(\.category.objectID))
                unused = (household.categories ?? [])
                    .filter { !$0.isIncome && !$0.isTransfer && $0.monthlyBudget > 0 && !used.contains($0.objectID) }
                    .sorted { $0.monthlyBudget > $1.monthlyBudget }
                // Pre-select categories that don't have a budget yet.
                selected = Set(r.items.filter { $0.category.monthlyBudget == 0 }.map(\.category.objectID))
                loaded = true
            }
        }
    }

    private func row(_ s: Analytics.Suggestion) -> some View {
        HStack {
            Image(systemName: selected.contains(s.category.objectID) ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(selected.contains(s.category.objectID) ? Color.accentColor : .secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(s.category.displayName)
                Text(s.annual
                     ? "Yearly: \(Money.format(s.monthly * 12, cents: false)) (spent in \(s.activeMonths) of \(s.lookbackMonths) months)"
                     : "Typical month (avg \(Money.format(s.average, cents: false)))")
                    .font(.caption).foregroundStyle(.secondary)
                if s.category.monthlyBudget > 0 {
                    Text("Now: \(Money.format(s.category.monthlyBudget, cents: false))/mo")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            Text("\(Money.format(s.monthly, cents: false))/mo").monospacedDigit()
        }
        .contentShape(Rectangle())
    }

    private func unusedRow(_ c: BudgetCategory) -> some View {
        HStack {
            Image(systemName: selected.contains(c.objectID) ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(selected.contains(c.objectID) ? Color.accentColor : .secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(c.displayName)
                Text("Now: \(Money.format(c.monthlyBudget, cents: false))/mo").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Text("\(Money.format(0, cents: false))/mo").monospacedDigit()
        }
        .contentShape(Rectangle())
    }

    private func toggle(_ id: NSManagedObjectID) {
        if selected.contains(id) { selected.remove(id) } else { selected.insert(id) }
    }

    private func apply() {
        for s in items where selected.contains(s.category.objectID) {
            s.category.monthlyBudget = s.monthly
            s.category.budgetStyle = s.annual ? "annual" : "monthly"
        }
        for c in unused where selected.contains(c.objectID) {
            c.monthlyBudget = 0
            c.budgetStyle = "monthly"
        }
        // Planned income, from the typical month.
        if income > 0, let paychecks = (household.categories ?? []).first(where: { $0.name == "Paychecks" }),
           paychecks.monthlyBudget == 0 {
            paychecks.monthlyBudget = Analytics.niceRound(income)
        }
        Persistence.shared.save()
        dismiss()
    }
}
