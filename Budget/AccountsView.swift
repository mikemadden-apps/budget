import Charts
import CoreData
import SwiftUI

struct AccountsView: View {
    @ObservedObject var household: Household
    @Environment(\.managedObjectContext) private var ctx
    @ObservedObject private var sync = SyncEngine.shared
    @FetchRequest private var accounts: FetchedResults<Account>
    @AppStorage("showMonarchAccounts") private var showArchive = false
    @State private var confirmPlaid = false
    @State private var showSimpleFIN = false
    @State private var showManual = false
    @State private var errorText: String?
    @State private var working = false
    @State private var showHidden = false

    init(household: Household) {
        self.household = household
        let r = NSFetchRequest<Account>(entityName: "Account")
        r.predicate = NSPredicate(format: "household == %@", household)
        r.sortDescriptors = [NSSortDescriptor(key: "institution", ascending: true),
                             NSSortDescriptor(key: "name", ascending: true)]
        _accounts = FetchRequest(fetchRequest: r)
    }

    private var visible: [Account] {
        accounts.filter { showArchive || $0.source != "monarch" }
    }

    private var itemsUsed: Int { Int(Keychain.get(Keychain.plaidItemsCreated) ?? "0") ?? 0 }

    var body: some View {
        NavigationStack {
            List {
                netWorthHeader
                ForEach(AccountKind.allCases) { kind in
                    let list = visible.filter { $0.accountKind == kind && !$0.hidden }
                    if !list.isEmpty {
                        Section {
                            ForEach(list) { a in
                                NavigationLink { AccountDetailView(account: a) } label: { AccountRow(account: a) }
                            }
                        } header: {
                            HStack {
                                Text(kind.label)
                                Spacer()
                                Text(Money.format(list.filter(\.includeInNetWorth).map(\.balance).reduce(0, +), cents: false))
                                    .monospacedDigit()
                            }
                        }
                    }
                }
                let hidden = accounts.filter(\.hidden)
                if !hidden.isEmpty {
                    Section {
                        Button {
                            withAnimation { showHidden.toggle() }
                        } label: {
                            Label(showHidden ? "Hide \(hidden.count) hidden account\(hidden.count == 1 ? "" : "s")"
                                             : "Show \(hidden.count) hidden account\(hidden.count == 1 ? "" : "s")",
                                  systemImage: showHidden ? "eye.slash" : "eye")
                        }
                        if showHidden {
                            ForEach(hidden) { a in
                                NavigationLink { AccountDetailView(account: a) } label: { AccountRow(account: a) }
                            }
                        }
                    } footer: {
                        if showHidden {
                            Text("Hidden accounts and their transactions are left out of everything else. Open one and turn off Hide to bring it back.")
                        }
                    }
                }
                if accounts.contains(where: { $0.source == "monarch" }) {
                    Section {
                        Toggle("Show Monarch history accounts", isOn: $showArchive)
                    } footer: {
                        Text("Accounts that only exist in your imported Monarch history (closed cards, old checking). Their past transactions still count in reports.")
                    }
                }
            }
            .navigationTitle("Accounts")
            .refreshable { await sync.syncAll(force: true) }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button { confirmPlaid = true } label: {
                            Label("Link a bank or card (Plaid)", systemImage: "link")
                        }
                        Button { showSimpleFIN = true } label: {
                            Label("Connect SimpleFIN", systemImage: "chart.line.uptrend.xyaxis")
                        }
                        Button { showManual = true } label: {
                            Label("Add a manual account", systemImage: "square.and.pencil")
                        }
                    } label: {
                        if working || sync.isSyncing { ProgressView() } else { Image(systemName: "plus") }
                    }
                }
            }
            .alert("Link with Plaid?", isPresented: $confirmPlaid) {
                Button("Continue") { linkPlaid() }
                Button("Cancel", role: .cancel) {}
            } message: {
                if PlaidClient.fromKeychain()?.isProduction == false {
                    Text("Sandbox mode: use the test login user_good / pass_good.")
                } else {
                    Text("Each bank login uses one of Plaid's 10 free Trial slots for good, even if you remove it later. You've used \(itemsUsed) of 10. To fix a broken login, use Reconnect in Settings instead.")
                }
            }
            .alert("Something went wrong", isPresented: Binding(get: { errorText != nil }, set: { if !$0 { errorText = nil } })) {
                Button("OK") { errorText = nil }
            } message: {
                Text(errorText ?? "")
            }
            .sheet(isPresented: $showSimpleFIN) { SimpleFINSheet() }
            .sheet(isPresented: $showManual) { ManualAccountSheet(household: household) }
        }
    }

    @ViewBuilder private var netWorthHeader: some View {
        let live = accounts.filter { $0.includeInNetWorth && !$0.hidden && $0.source != "monarch" }
        let assets = live.map(\.balance).filter { $0 > 0 }.reduce(0, +)
        let debts = live.map(\.balance).filter { $0 < 0 }.reduce(0, +)
        let points = Analytics.netWorthSeries(household)
        Section {
            VStack(alignment: .leading, spacing: 8) {
                Text("Net worth").font(.subheadline).foregroundStyle(.secondary)
                Text(Money.format(assets + debts, cents: false)).font(.largeTitle.bold()).monospacedDigit()
                HStack {
                    Text("Assets \(Money.format(assets, cents: false))").foregroundStyle(.green)
                    Spacer()
                    Text("Debts \(Money.format(-debts, cents: false))").foregroundStyle(.red)
                }
                .font(.footnote)
                if points.count > 1 {
                    Chart(points) {
                        LineMark(x: .value("Day", $0.day), y: .value("Net worth", $0.net))
                    }
                    .chartYScale(domain: .automatic(includesZero: false))
                    .frame(height: 160)
                } else {
                    Text("The chart fills in as balances are recorded each day.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 4)
        }
    }

    private func linkPlaid() {
        working = true
        Task {
            defer { working = false }
            do {
                guard let client = PlaidClient.fromKeychain() else { throw SyncEngine.LinkError.noKeys }
                let publicToken: String?
                if !client.isProduction, UserDefaults.standard.bool(forKey: "sandboxSkipLink") {
                    publicToken = try await client.sandboxPublicToken()
                } else {
                    publicToken = try await PlaidLinkPresenter.shared.open()
                }
                guard let publicToken else { return }
                try await sync.finishPlaidLink(publicToken: publicToken)
            } catch {
                errorText = error.localizedDescription
            }
        }
    }
}

struct AccountRow: View {
    @ObservedObject var account: Account

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(account.displayName).lineLimit(1)
                HStack(spacing: 4) {
                    Text(account.institution ?? sourceLabel)
                    if account.isManualOverride {
                        Image(systemName: "pencil")
                    }
                    if let status = account.connection?.status, status != "ok" {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    }
                }
                .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                Text(Money.format(account.balance)).monospacedDigit()
                    .foregroundStyle(account.balance < 0 ? .red : .primary)
                if let d = account.balanceDate {
                    HStack(spacing: 2) {
                        if account.isStale { Image(systemName: "clock.badge.exclamationmark") }
                        Text(d.formatted(.relative(presentation: .named)))
                    }
                    .font(.caption2)
                    .foregroundStyle(account.isStale ? .orange : .secondary)
                }
            }
        }
        .opacity(account.includeInNetWorth ? 1 : 0.6)
    }

    private var sourceLabel: String {
        switch account.source {
        case "manual": return "Manual"
        case "monarch": return "Monarch history"
        default: return ""
        }
    }
}

struct AccountDetailView: View {
    @ObservedObject var account: Account
    @Environment(\.managedObjectContext) private var ctx
    @Environment(\.dismiss) private var dismiss
    @State private var confirmDelete = false
    @State private var showUpdate = false

    var body: some View {
        Form {
            Section {
                TextField("Name", text: Binding(get: { account.name ?? "" }, set: { account.name = $0 }))
                Picker("Type", selection: Binding(get: { account.accountKind }, set: { new in
                    let wasLiability = account.accountKind.isLiability
                    account.kind = new.rawValue
                    if wasLiability != new.isLiability { account.balance = -account.balance }
                })) {
                    ForEach(AccountKind.allCases) { Text($0.label).tag($0) }
                }
                LabeledContent("Balance", value: Money.format(account.balance))
                if let d = account.balanceDate {
                    LabeledContent("As of") {
                        Text(d.formatted(date: .abbreviated, time: .omitted))
                            .foregroundStyle(account.isStale ? .orange : .secondary)
                    }
                }
                if account.source == "manual" {
                    Button("Update balance") { showUpdate = true }
                }
            } footer: {
                if account.source == "manual" {
                    Text("Update the balance now and then, for example from a monthly statement or your home's estimated value.")
                } else if account.isStale {
                    Text("This balance hasn't updated in over \(account.staleAfterDays) days. The connection may be broken; reconnect it in Settings or enter the balance yourself below.")
                }
            }
            if account.accountKind == .property && account.source == "manual" && account.connection == nil {
                HomeValueSection(account: account)
            }
            if account.connection != nil {
                Section {
                    Toggle("Enter balance myself", isOn: Binding(get: { account.isManualOverride }, set: { on in
                        account.source = on ? "manual" : (account.connection?.provider ?? account.source)
                        if on { showUpdate = true }
                    }))
                } footer: {
                    Text(account.isManualOverride
                         ? "Syncing won't change this balance. Transactions still come in if the connection works. Turn this off to go back to the synced balance at the next sync."
                         : "Use this if the connection breaks (for example a 529 plan the provider can't reach). The account and its history stay as they are.")
                }
            }
            Section {
                Toggle("Include in budgets", isOn: Binding(get: { account.includeInBudget }, set: { account.includeInBudget = $0 }))
                Toggle("Include in net worth", isOn: Binding(get: { account.includeInNetWorth }, set: { account.includeInNetWorth = $0 }))
                Toggle("Hide", isOn: Binding(get: { account.hidden }, set: {
                    account.hidden = $0
                    Persistence.shared.save()
                    // Lists filter on the account's hidden flag; this makes them refetch.
                    UserDefaults.standard.set(UserDefaults.standard.integer(forKey: "hiddenVersion") + 1,
                                              forKey: "hiddenVersion")
                }))
            } footer: {
                Text(account.source == "simplefin"
                     ? "SimpleFIN accounts bring in transactions only when Include in budgets is on (from the next sync)."
                     : "Turn budgets off for accounts whose spending you don't want counted.")
            }
            Section {
                if let h = account.household {
                    NavigationLink("Transactions") {
                        TransactionsView(household: h, initialFilter: .account(account.objectID), month: nil)
                    }
                }
                if let mask = account.mask, !mask.isEmpty { LabeledContent("Last 4", value: mask) }
                if let inst = account.institution { LabeledContent("Institution", value: inst) }
                if let official = account.officialName { LabeledContent("Bank's name", value: official) }
            }
            if (account.source == "manual" && account.connection == nil) || account.source == "monarch" {
                Section {
                    Button("Delete account", role: .destructive) { confirmDelete = true }
                }
            }
        }
        .navigationTitle(account.displayName)
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showUpdate) { UpdateBalanceSheet(account: account) }
        .onDisappear { Persistence.shared.save() }
        .confirmationDialog("Delete \(account.displayName) and its transactions?", isPresented: $confirmDelete,
                            titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                ctx.delete(account)
                Persistence.shared.save()
                dismiss()
            }
        }
    }
}

struct UpdateBalanceSheet: View {
    @ObservedObject var account: Account
    @Environment(\.managedObjectContext) private var ctx
    @Environment(\.dismiss) private var dismiss
    @State private var amount: Double
    @State private var asOf = Date()

    init(account: Account) {
        self.account = account
        _amount = State(initialValue: account.accountKind.isLiability ? abs(account.balance) : account.balance)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent(account.accountKind.isLiability ? "Amount owed" : "Balance") {
                        TextField("0", value: $amount, format: .currency(code: "USD"))
                            .keyboardType(.numbersAndPunctuation)
                            .multilineTextAlignment(.trailing)
                    }
                    DatePicker("As of", selection: $asOf, in: ...Date(), displayedComponents: .date)
                } footer: {
                    Text("Use your statement's date so the net worth chart lines up. An older date is saved to the history without replacing a newer balance.")
                }
            }
            .navigationTitle("Update balance")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        let value = account.accountKind.isLiability ? -abs(amount) : amount
                        SyncEngine.recordBalance(value, asOf: asOf, for: account, ctx: ctx)
                        Persistence.shared.save()
                        dismiss()
                    }
                }
            }
        }
    }
}

struct ManualAccountSheet: View {
    let household: Household
    @Environment(\.managedObjectContext) private var ctx
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var kind = AccountKind.property
    @State private var balance: Double = 0

    var body: some View {
        NavigationStack {
            Form {
                TextField("Name (e.g. House)", text: $name)
                Picker("Type", selection: $kind) {
                    ForEach(AccountKind.allCases) { Text($0.label).tag($0) }
                }
                LabeledContent(kind.isLiability ? "Amount owed" : "Value") {
                    TextField("0", value: $balance, format: .currency(code: "USD"))
                        .keyboardType(.decimalPad).multilineTextAlignment(.trailing)
                }
            }
            .navigationTitle("Manual account")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") {
                        let a = Account(context: ctx)
                        Persistence.shared.assign(a, to: household, in: ctx)
                        a.id = UUID()
                        a.name = name
                        a.kind = kind.rawValue
                        a.source = "manual"
                        a.balance = kind.isLiability ? -abs(balance) : balance
                        a.balanceDate = Date()
                        a.includeInBudget = false
                        a.includeInNetWorth = true
                        a.household = household
                        SyncEngine.snapshotBalances(household: household, ctx: ctx)
                        Persistence.shared.save()
                        dismiss()
                    }
                    .disabled(name.isEmpty)
                }
            }
        }
    }
}

struct SimpleFINSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var token = ""
    @State private var working = false
    @State private var errorText: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Paste your Setup Token", text: $token, axis: .vertical)
                        .lineLimit(3...6)
                        .font(.footnote.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } footer: {
                    Text("At bridge.simplefin.org: connect your institutions, then choose “New app connection” to get a Setup Token. It works once; the app stores the resulting access in your iCloud Keychain.")
                }
                if let errorText {
                    Section { Text(errorText).foregroundStyle(.red) }
                }
            }
            .navigationTitle("Connect SimpleFIN")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if working { ProgressView() } else {
                        Button("Connect") {
                            working = true
                            errorText = nil
                            Task {
                                defer { working = false }
                                do {
                                    try await SyncEngine.shared.addSimpleFIN(setupToken: token)
                                    dismiss()
                                } catch {
                                    errorText = error.localizedDescription
                                }
                            }
                        }
                        .disabled(token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
        }
    }
}
