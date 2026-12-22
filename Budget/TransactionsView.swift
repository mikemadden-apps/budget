import CoreData
import SwiftUI

enum TxnFilter: Hashable {
    case all, uncategorized
    case category(NSManagedObjectID)
    case account(NSManagedObjectID)
}

struct TransactionsView: View {
    @ObservedObject var household: Household
    @Environment(\.managedObjectContext) private var ctx
    @State private var month: Date?
    @State private var filter: TxnFilter
    @State private var search = ""

    /// With no month, shows everything newest first and keeps loading older
    /// transactions as you scroll; the calendar menu jumps to one month.
    init(household: Household, initialFilter: TxnFilter = .all, month: Date? = nil) {
        self.household = household
        _filter = State(initialValue: initialFilter)
        _month = State(initialValue: month)
    }

    private var predicate: NSPredicate {
        var parts: [NSPredicate] = [NSPredicate(format: "household == %@", household)]
        if let month {
            parts.append(NSPredicate(format: "date >= %@ AND date < %@", month as NSDate,
                                     Analytics.addMonths(1, to: month) as NSDate))
        }
        switch filter {
        case .all: break
        case .uncategorized:
            parts.append(NSPredicate(format: "(category == nil OR category.name == %@) AND hidden == NO", "Uncategorized"))
        case .category(let id):
            if let c = try? ctx.existingObject(with: id) { parts.append(NSPredicate(format: "category == %@", c)) }
        case .account(let id):
            if let a = try? ctx.existingObject(with: id) { parts.append(NSPredicate(format: "account == %@", a)) }
        }
        // Hidden accounts' transactions stay out of lists, except when you
        // open that account's own transactions.
        if case .account = filter {} else {
            parts.append(NSPredicate(format: "account == nil OR account.hidden == NO"))
        }
        let q = search.trimmingCharacters(in: .whitespaces)
        if !q.isEmpty {
            parts.append(NSPredicate(format: "merchant CONTAINS[cd] %@ OR originalDescription CONTAINS[cd] %@ OR notes CONTAINS[cd] %@ OR category.name CONTAINS[cd] %@",
                                     q, q, q, q))
        }
        return NSCompoundPredicate(andPredicateWithSubpredicates: parts)
    }

    private var filterLabel: String {
        switch filter {
        case .all: return "All"
        case .uncategorized: return "Uncategorized"
        case .category(let id): return (try? ctx.existingObject(with: id) as? BudgetCategory)?.displayName ?? "Category"
        case .account(let id): return (try? ctx.existingObject(with: id) as? Account)?.displayName ?? "Account"
        }
    }

    var body: some View {
        TransactionList(predicate: predicate)
            .searchable(text: $search, prompt: "Merchant, notes, category")
            .navigationTitle(month.map { $0.formatted(.dateTime.month(.wide).year()) } ?? "Transactions")
            .refreshable { await SyncEngine.shared.syncAll(force: true) }
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Menu {
                        Picker("Show", selection: $filter) {
                            Text("All").tag(TxnFilter.all)
                            Text("Uncategorized").tag(TxnFilter.uncategorized)
                            if case .category = filter { Text(filterLabel).tag(filter) }
                            if case .account = filter { Text(filterLabel).tag(filter) }
                        }
                    } label: {
                        Label(filterLabel, systemImage: filter == .all ? "line.3.horizontal.decrease.circle"
                                                                       : "line.3.horizontal.decrease.circle.fill")
                    }
                    Menu {
                        Button("All (scroll back)") { month = nil }
                        Divider()
                        ForEach(0..<24, id: \.self) { i in
                            let m = Analytics.addMonths(-i, to: Analytics.monthStart(Date()))
                            Button(m.formatted(.dateTime.month(.wide).year())) { month = m }
                        }
                    } label: {
                        Label("Month", systemImage: "calendar")
                    }
                }
            }
    }
}

/// Loads transactions a page at a time as you scroll, so years of history
/// (including a Monarch import) stay quick.
struct TransactionList: View {
    let predicate: NSPredicate
    @Environment(\.managedObjectContext) private var ctx
    @State private var txns: [Txn] = []
    @State private var exhausted = false
    @State private var loaded = false
    private let pageSize = 300

    private var days: [(Date, [Txn])] {
        let groups = Dictionary(grouping: txns) { Calendar.current.startOfDay(for: $0.date ?? .distantPast) }
        return groups.sorted { $0.key > $1.key }.map { ($0.key, $0.value) }
    }

    var body: some View {
        List {
            if loaded && txns.isEmpty {
                ContentUnavailableView("No transactions", systemImage: "tray",
                                       description: Text("Nothing matches. Try another month or filter."))
            }
            ForEach(days, id: \.0) { day in
                Section {
                    ForEach(day.1) { t in
                        NavigationLink { TxnDetailView(txn: t) } label: { TxnRow(txn: t) }
                            .onAppear { if t == txns.last { loadMore() } }
                    }
                } header: {
                    HStack {
                        Text(Self.dayLabel(day.0))
                        Spacer()
                        let counted = day.1.filter(\.countsInTotals)
                        if !counted.isEmpty {
                            Text(Money.format(counted.reduce(0.0) { $0 + $1.amount })).monospacedDigit()
                        }
                    }
                }
            }
            if loaded && !exhausted && !txns.isEmpty {
                HStack { Spacer(); ProgressView(); Spacer() }
                    .onAppear { loadMore() }
            }
        }
        .task(id: predicate) { reload(keeping: 0) }
        .onReceive(NotificationCenter.default.publisher(for: .NSManagedObjectContextObjectsDidChange, object: ctx)) { note in
            // New or deleted transactions (a sync, an import): refetch what's shown.
            let keys = [NSInsertedObjectsKey, NSDeletedObjectsKey]
            let changed = keys.contains { key in
                ((note.userInfo?[key] as? Set<NSManagedObject>) ?? []).contains { $0 is Txn }
            }
            if changed { reload(keeping: txns.count) }
        }
    }

    static func dayLabel(_ d: Date) -> String {
        let sameYear = Calendar.current.isDate(d, equalTo: Date(), toGranularity: .year)
        return sameYear ? d.formatted(.dateTime.weekday(.wide).month().day())
                        : d.formatted(.dateTime.weekday(.abbreviated).month().day().year())
    }

    private func request(offset: Int, limit: Int) -> NSFetchRequest<Txn> {
        let r = NSFetchRequest<Txn>(entityName: "Txn")
        r.predicate = predicate
        r.sortDescriptors = [NSSortDescriptor(key: "date", ascending: false),
                             NSSortDescriptor(key: "merchant", ascending: true)]
        r.fetchOffset = offset
        r.fetchLimit = limit
        r.relationshipKeyPathsForPrefetching = ["category", "account"]
        return r
    }

    private func reload(keeping count: Int) {
        let limit = max(count, pageSize)
        let page = (try? ctx.fetch(request(offset: 0, limit: limit))) ?? []
        txns = page
        exhausted = page.count < limit
        loaded = true
    }

    private func loadMore() {
        guard !exhausted, loaded else { return }
        let page = (try? ctx.fetch(request(offset: txns.count, limit: pageSize))) ?? []
        txns += page
        if page.count < pageSize { exhausted = true }
    }
}

struct TxnRow: View {
    @ObservedObject var txn: Txn

    var body: some View {
        HStack(spacing: 12) {
            EmojiBadge(emoji: txn.category?.emoji)
            VStack(alignment: .leading, spacing: 2) {
                Text(txn.displayMerchant).lineLimit(1)
                HStack(spacing: 4) {
                    Text(txn.category?.name ?? "Uncategorized")
                    Text("·")
                    Text(txn.account?.displayName ?? txn.accountName ?? "")
                }
                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                Text(Money.format(txn.amount))
                    .monospacedDigit()
                    .foregroundStyle(txn.amount > 0 ? Theme.accent : .primary)
                if txn.pending { Text("Pending").font(.caption2).foregroundStyle(.orange) }
                if txn.hidden && !txn.isOneOffTransfer { Text("Hidden").font(.caption2).foregroundStyle(.secondary) }
            }
        }
        .opacity(txn.hidden ? 0.5 : 1)
    }
}

struct TxnDetailView: View {
    @ObservedObject var txn: Txn
    @Environment(\.managedObjectContext) private var ctx
    @State private var askRule = false
    @State private var categoryBeforeEdit: BudgetCategory?

    private var categories: [BudgetCategory] {
        (txn.household?.categories ?? []).sorted {
            let g0 = Categorizer.groupOrder.firstIndex(of: $0.group ?? "") ?? 99
            let g1 = Categorizer.groupOrder.firstIndex(of: $1.group ?? "") ?? 99
            return g0 != g1 ? g0 < g1 : $0.sortOrder < $1.sortOrder
        }
    }

    var body: some View {
        Form {
            Section {
                HStack {
                    Text(Money.format(txn.amount)).font(.largeTitle.bold()).monospacedDigit()
                        .foregroundStyle(txn.amount > 0 ? Theme.accent : .primary)
                    Spacer()
                    if txn.pending { Text("Pending").foregroundStyle(.orange) }
                }
                TextField("Merchant", text: Binding(get: { txn.merchant ?? "" }, set: {
                    txn.merchant = $0
                    txn.merchantKey = Categorizer.merchantKey($0)
                }))
                .onSubmit { Persistence.shared.save() }
            }
            Section {
                Picker("Category", selection: Binding<NSManagedObjectID?>(
                    get: { txn.category?.objectID },
                    set: { id in
                        categoryBeforeEdit = txn.category
                        if txn.isOneOffTransfer { txn.hidden = false }
                        txn.category = id.flatMap { try? ctx.existingObject(with: $0) as? BudgetCategory }
                        txn.markAsYours()
                        Persistence.shared.save()
                        if txn.category != categoryBeforeEdit, !(txn.merchant ?? "").isEmpty { askRule = true }
                    })) {
                    ForEach(categories) { c in
                        Text(c.displayName).tag(Optional(c.objectID))
                    }
                }
                if !txn.isOneOffTransfer {
                    Toggle("Hide from budgets and reports", isOn: Binding(get: { txn.hidden }, set: {
                        txn.hidden = $0
                        Persistence.shared.save()
                    }))
                }
            }
            if txn.isOneOffTransfer {
                Section {
                    Button("Not a transfer") { undoTransfer() }
                } footer: {
                    Text("Marked as a transfer: left out of spending, income and budgets.")
                }
            } else if txn.category?.isTransfer != true {
                Section {
                    Button {
                        txn.markOneOffTransfer()
                        Persistence.shared.save()
                    } label: {
                        Label("This is a transfer", systemImage: "arrow.left.arrow.right")
                    }
                } footer: {
                    Text("For money moved between your own accounts, like a rollover. Leaves out just this transaction; others from the same merchant aren't affected. If the money also came in to an account here, mark that one too.")
                }
            }
            Section("Notes") {
                TextField("Notes", text: Binding(get: { txn.notes ?? "" }, set: { txn.notes = $0.isEmpty ? nil : $0 }),
                          axis: .vertical)
                    .lineLimit(2...6)
            }
            Section("Details") {
                LabeledContent("Date", value: txn.date?.formatted(date: .long, time: .omitted) ?? "")
                LabeledContent("Account", value: txn.account?.displayName ?? txn.accountName ?? "—")
                if let d = txn.originalDescription, !d.isEmpty {
                    LabeledContent("Bank description") { Text(d).textSelection(.enabled) }
                }
                LabeledContent("Source", value: sourceLabel)
            }
        }
        .navigationTitle(txn.displayMerchant)
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear { Persistence.shared.save() }
        .alert("Always categorize \(txn.displayMerchant) as \(txn.category?.name ?? "")?", isPresented: $askRule) {
            Button("Create rule") { makeRule() }
            Button("Just this one", role: .cancel) {}
        } message: {
            Text("Applies to future transactions and to past ones you haven't categorized yourself.")
        }
    }

    private func undoTransfer() {
        guard let h = txn.household else { return }
        txn.hidden = false
        txn.categoryLocked = false
        if txn.plaidCategory == Txn.yoursMark { txn.plaidCategory = nil }
        txn.category = nil
        Categorizer(household: h, ctx: ctx).categorize(txn)
        Persistence.shared.save()
    }

    private var sourceLabel: String {
        switch txn.source {
        case "plaid": return "Plaid"
        case "simplefin": return "SimpleFIN"
        case "monarch": return "Monarch history"
        default: return "Manual"
        }
    }

    private func makeRule() {
        guard let h = txn.household, let merchant = txn.merchant, !merchant.isEmpty else { return }
        let r = Rule(context: ctx)
        Persistence.shared.assign(r, to: h, in: ctx)
        r.id = UUID()
        r.field = "merchant"
        r.match = "equals"
        r.pattern = merchant
        r.category = txn.category
        r.createdAt = Date()
        r.sortOrder = Int64((h.rules ?? []).count)
        r.household = h
        RulesEngine.applyToExisting(rule: r, household: h, ctx: ctx)
        Persistence.shared.save()
    }
}

enum RulesEngine {
    /// Applies one rule to past transactions nobody categorized by hand.
    static func applyToExisting(rule: Rule, household h: Household, ctx: NSManagedObjectContext) {
        let req = NSFetchRequest<Txn>(entityName: "Txn")
        req.predicate = NSPredicate(format: "household == %@", h)
        for t in (try? ctx.fetch(req)) ?? [] where Categorizer.ruleMatches(rule, t) {
            if let name = rule.renameTo, !name.isEmpty {
                t.merchant = name
                t.merchantKey = Categorizer.merchantKey(name)
            }
            if rule.hide { t.hidden = true }
            if let c = rule.category, !t.categoryLocked {
                t.category = c
            }
        }
    }

    /// Re-runs every rule over past transactions that weren't categorized by hand.
    static func applyAll(household h: Household, ctx: NSManagedObjectContext) -> Int {
        let categorizer = Categorizer(household: h, ctx: ctx)
        let req = NSFetchRequest<Txn>(entityName: "Txn")
        req.predicate = NSPredicate(format: "household == %@", h)
        var changed = 0
        for t in (try? ctx.fetch(req)) ?? [] {
            let cat = t.category?.objectID, merchant = t.merchant, hidden = t.hidden
            categorizer.applyRules(to: t)
            if cat != t.category?.objectID || merchant != t.merchant || hidden != t.hidden { changed += 1 }
        }
        return changed
    }
}
