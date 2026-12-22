import CoreData
import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    @ObservedObject var household: Household
    @Environment(\.managedObjectContext) private var ctx
    @ObservedObject private var sync = SyncEngine.shared
    @FetchRequest private var connections: FetchedResults<BankConnection>

    @State private var clientID = Keychain.get(Keychain.plaidClientID) ?? ""
    @State private var secret = Keychain.get(Keychain.plaidSecret) ?? ""
    @State private var environment = Keychain.get(Keychain.plaidEnvironment) ?? "production"
    @State private var itemsUsed = Int(Keychain.get(Keychain.plaidItemsCreated) ?? "0") ?? 0
    @State private var importing = false
    @State private var importMessage: String?
    @State private var working = false
    @State private var errorText: String?
    @State private var removing: BankConnection?
    @State private var shareWorking = false
    @State private var sharedWith: String?
    @State private var anthropicKey = AICategorizer.apiKey ?? ""

    init(household: Household) {
        self.household = household
        let r = NSFetchRequest<BankConnection>(entityName: "BankConnection")
        r.predicate = NSPredicate(format: "household == %@", household)
        r.sortDescriptors = [NSSortDescriptor(key: "institution", ascending: true)]
        _connections = FetchRequest(fetchRequest: r)
    }

    private var isSharedWithMe: Bool { Persistence.shared.isInSharedStore(household) }

    var body: some View {
        NavigationStack {
            Form {
                householdSection
                connectionsSection
                plaidSection
                importSection
                aiSection
                Section("Organize") {
                    NavigationLink("Categories") { CategoriesView(household: household) }
                    NavigationLink("Rules") { RulesView(household: household) }
                }
                Section {
                    NavigationLink("iCloud sync status") { SyncStatusView() }
                    if let last = sync.lastRun {
                        LabeledContent("Last bank sync", value: last.formatted(.relative(presentation: .named)))
                    }
                    if let m = sync.lastMessage { Text(m).font(.footnote).foregroundStyle(.orange) }
                }
            }
            .navigationTitle("Settings")
            .task(id: shareWorking) {
                let id = household.objectID
                sharedWith = await Task.detached { Persistence.shared.participantSummary(id: id) }.value
            }
            .fileImporter(isPresented: $importing, allowedContentTypes: [.commaSeparatedText, .plainText, .data]) { result in
                runImport(result)
            }
            .alert("Monarch import", isPresented: Binding(get: { importMessage != nil }, set: { if !$0 { importMessage = nil } })) {
                Button("OK") { importMessage = nil }
            } message: { Text(importMessage ?? "") }
            .alert("Something went wrong", isPresented: Binding(get: { errorText != nil }, set: { if !$0 { errorText = nil } })) {
                Button("OK") { errorText = nil }
            } message: { Text(errorText ?? "") }
            .confirmationDialog("Remove \(removing?.institution ?? "this connection")?",
                                isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                                titleVisibility: .visible) {
                Button("Remove", role: .destructive) { if let c = removing { remove(c) } }
            } message: {
                Text(removing?.provider == "plaid"
                     ? "Its accounts and transactions stay, but stop updating. On Plaid's free Trial, removing a login does not free up a slot."
                     : "Its accounts and transactions stay, but stop updating.")
            }
        }
    }

    // MARK: Household

    @ViewBuilder private var householdSection: some View {
        Section {
            TextField("Household name", text: Binding(get: { household.name ?? "" }, set: { household.name = $0 }))
                .onSubmit { Persistence.shared.save() }
            if isSharedWithMe {
                Label("Shared with you", systemImage: "person.2.fill")
            } else {
                Button {
                    share()
                } label: {
                    HStack {
                        Label("Share with family", systemImage: "person.crop.circle.badge.plus")
                        Spacer()
                        if shareWorking { ProgressView() }
                    }
                }
                if let who = sharedWith {
                    LabeledContent("Shared with", value: who)
                }
            }
        } header: {
            Text("Household")
        } footer: {
            Text(isSharedWithMe
                 ? "Bank updates come from the devices that hold the Plaid and SimpleFIN keys."
                 : "Mindy gets an invitation link; once she opens it, she sees and edits the same budget from her own iCloud account.")
        }
    }

    private func share() {
        Persistence.shared.save()
        shareWorking = true
        Task {
            defer { shareWorking = false }
            do {
                let share = try await Persistence.shared.share(household)
                if share.participants.count > 1 {
                    SharingPresenter.present(share: share, container: Persistence.shared.ckContainer,
                                             title: household.name ?? "Budget")
                } else {
                    SharingPresenter.invite(share: share, title: household.name ?? "Budget")
                }
            } catch {
                SyncMonitor.shared.recordShareError(error)
                errorText = error.localizedDescription
            }
        }
    }

    // MARK: Connections

    @ViewBuilder private var connectionsSection: some View {
        Section {
            if connections.isEmpty {
                Text("None yet. Add keys below, then use + on the Accounts tab.").foregroundStyle(.secondary)
            }
            ForEach(connections) { c in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(c.institution ?? "Connection").bold()
                        Text(c.provider == "plaid" ? "Plaid" : "SimpleFIN").font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        statusBadge(c)
                    }
                    Text("\((c.accounts ?? []).count) accounts · " +
                         (c.lastSync.map { "synced \($0.formatted(.relative(presentation: .named)))" } ?? "not synced yet"))
                        .font(.caption).foregroundStyle(.secondary)
                    if let e = c.lastError, c.status != "ok" {
                        Text(e).font(.caption).foregroundStyle(.orange)
                    }
                    if c.provider == "plaid", c.status == "reconnect" {
                        Button("Reconnect") { reconnect(c) }.buttonStyle(.bordered)
                    }
                }
                .swipeActions {
                    Button("Remove", role: .destructive) { removing = c }
                }
                .contextMenu {
                    if c.provider == "plaid" { Button("Reconnect") { reconnect(c) } }
                    Button("Remove", role: .destructive) { removing = c }
                }
            }
            Button {
                Task { await sync.syncAll(force: true) }
            } label: {
                HStack {
                    Text("Sync now")
                    Spacer()
                    if sync.isSyncing { ProgressView() }
                }
            }
            .disabled(sync.isSyncing || !sync.canSync)
        } header: {
            Text("Connections")
        }
    }

    private func statusBadge(_ c: BankConnection) -> some View {
        let (text, color): (String, Color) = switch c.status ?? "ok" {
        case "reconnect": ("Reconnect", .orange)
        case "error": ("Error", .red)
        default: ("OK", .green)
        }
        return Text(text).font(.caption.bold()).foregroundStyle(color)
    }

    private func reconnect(_ c: BankConnection) {
        guard let id = c.id, let token = Keychain.get(Keychain.plaidToken(id)) else {
            errorText = "This device doesn't have the access token for \(c.institution ?? "this bank"). Reconnect from the device that linked it."
            return
        }
        working = true
        Task {
            defer { working = false }
            do {
                if try await PlaidLinkPresenter.shared.open(reconnectToken: token) != nil {
                    c.status = "ok"
                    c.lastError = nil
                    Persistence.shared.save()
                    await sync.syncAll(force: true)
                }
            } catch {
                errorText = error.localizedDescription
            }
        }
    }

    private func remove(_ c: BankConnection) {
        if let id = c.id {
            if c.provider == "plaid", let token = Keychain.get(Keychain.plaidToken(id)), let client = PlaidClient.fromKeychain() {
                Task { try? await client.removeItem(accessToken: token) }
            }
            Keychain.set(nil, for: Keychain.plaidToken(id))
            Keychain.set(nil, for: Keychain.simplefinAccess(id))
        }
        for a in c.accounts ?? [] { a.source = "manual" }
        ctx.delete(c)
        Persistence.shared.save()
        removing = nil
    }

    // MARK: Keys

    @ViewBuilder private var plaidSection: some View {
        Section {
            TextField("client_id", text: $clientID)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .font(.body.monospaced())
            SecureField("Secret", text: $secret)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            Picker("Environment", selection: $environment) {
                Text("Production (real banks)").tag("production")
                Text("Sandbox (test data)").tag("sandbox")
            }
            Button("Save keys") {
                Keychain.set(clientID.trimmingCharacters(in: .whitespacesAndNewlines), for: Keychain.plaidClientID)
                Keychain.set(secret.trimmingCharacters(in: .whitespacesAndNewlines), for: Keychain.plaidSecret)
                Keychain.set(environment, for: Keychain.plaidEnvironment)
                sync.objectWillChange.send()
            }
            .disabled(clientID.isEmpty || secret.isEmpty)
            Stepper(value: Binding(get: { itemsUsed }, set: {
                itemsUsed = max(0, $0)
                Keychain.set(String(itemsUsed), for: Keychain.plaidItemsCreated)
            }), in: 0...50) {
                LabeledContent("Free Trial logins used", value: "\(itemsUsed) of 10")
            }
        } header: {
            Text("Plaid")
        } footer: {
            Text("From dashboard.plaid.com → Developers → Keys. Use the Production secret for real accounts (Sandbox keys and data are free for testing). Keys are stored in your iCloud Keychain, never in the shared household. Adjust the count if you used logins elsewhere.")
        }
    }

    // MARK: Import

    @ViewBuilder private var aiSection: some View {
        Section {
            SecureField("Anthropic API key", text: Binding(
                get: { anthropicKey },
                set: { anthropicKey = $0; Keychain.set($0.trimmingCharacters(in: .whitespacesAndNewlines), for: AICategorizer.keyName) }))
                .textInputAutocapitalization(.never).autocorrectionDisabled()
            Text(OnDeviceCategorizer.statusText).font(.footnote).foregroundStyle(.secondary)
            NavigationLink("Review categories with AI") { AIReviewView(household: household) }
        } header: {
            Text("AI categorization")
        } footer: {
            Text("Your iPhone's on-device AI categorizes merchants the app hasn't seen before, after each sync; Review suggests fixes to categories you didn't pick yourself. The key (from console.anthropic.com) is optional: with it, merchants the phone isn't sure about or would change go to Claude as names and descriptions with numbers removed, with their current category and examples of how you file others. Income, checks and anything through PayPal, Venmo or Zelle stay on the phone. Your rules and your own choices always win.")
        }
    }

    @ViewBuilder private var importSection: some View {
        Section {
            Button {
                importing = true
            } label: {
                HStack {
                    Label("Import Monarch transactions (CSV)", systemImage: "square.and.arrow.down")
                    Spacer()
                    if working { ProgressView() }
                }
            }
            .disabled(working)
        } header: {
            Text("Monarch")
        } footer: {
            Text("In Monarch on the web: Settings → Data → Export transactions. Categories come over as-is and teach the auto-categorizer. Where an account is also linked here (matched by last 4 digits), live data takes over from the date it starts. Importing again skips rows already imported.")
        }
    }

    private func runImport(_ result: Result<URL, Error>) {
        switch result {
        case .failure(let e):
            errorText = e.localizedDescription
        case .success(let url):
            working = true
            Task {
                defer { working = false }
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                do {
                    let data = try Data(contentsOf: url)
                    let r = try await MonarchImporter.importCSV(data)
                    importMessage = "Imported \(r.imported) transactions (\(r.skipped) skipped), \(r.categoriesCreated) new categories, \(r.accounts) history-only accounts."
                } catch {
                    errorText = error.localizedDescription
                }
            }
        }
    }
}

// MARK: - Categories

struct CategoriesView: View {
    @ObservedObject var household: Household
    @Environment(\.managedObjectContext) private var ctx
    @FetchRequest private var categories: FetchedResults<BudgetCategory>
    @State private var editing: BudgetCategory?

    init(household: Household) {
        self.household = household
        let r = NSFetchRequest<BudgetCategory>(entityName: "BudgetCategory")
        r.predicate = NSPredicate(format: "household == %@", household)
        r.sortDescriptors = [NSSortDescriptor(key: "sortOrder", ascending: true)]
        _categories = FetchRequest(fetchRequest: r)
    }

    var body: some View {
        let groups = Dictionary(grouping: categories) { $0.group ?? "Other" }
            .sorted { (Categorizer.groupOrder.firstIndex(of: $0.key) ?? 99) < (Categorizer.groupOrder.firstIndex(of: $1.key) ?? 99) }
        List {
            ForEach(groups, id: \.key) { g in
                Section(g.key) {
                    ForEach(g.value) { c in
                        Button { editing = c } label: { Text(c.displayName) }
                            .foregroundStyle(.primary)
                    }
                    .onDelete { idx in
                        for i in idx { ctx.delete(g.value[i]) }
                        Persistence.shared.save()
                    }
                }
            }
        }
        .navigationTitle("Categories")
        .toolbar {
            Button {
                let c = BudgetCategory(context: ctx)
                Persistence.shared.assign(c, to: household, in: ctx)
                c.id = UUID()
                c.name = "New category"
                c.emoji = "📦"
                c.group = "Other"
                c.budgetStyle = "monthly"
                c.sortOrder = Int64((categories.map(\.sortOrder).max() ?? 0) + 1)
                c.household = household
                Persistence.shared.save()
                editing = c
            } label: { Image(systemName: "plus") }
        }
        .sheet(item: $editing) { c in CategoryEditor(category: c) }
    }
}

struct CategoryEditor: View {
    @ObservedObject var category: BudgetCategory
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                TextField("Emoji", text: Binding(get: { category.emoji ?? "" }, set: { category.emoji = String($0.prefix(2)) }))
                TextField("Name", text: Binding(get: { category.name ?? "" }, set: { category.name = $0 }))
                Picker("Group", selection: Binding(get: { category.group ?? "Other" }, set: {
                    category.group = $0
                    category.isIncome = $0 == "Income"
                    category.isTransfer = $0 == "Transfers"
                })) {
                    ForEach(Categorizer.groupOrder, id: \.self) { Text($0).tag($0) }
                }
            }
            .navigationTitle("Category")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { Persistence.shared.save(); dismiss() }
                }
            }
        }
        .presentationDetents([.medium])
    }
}

// MARK: - Rules

struct RulesView: View {
    @ObservedObject var household: Household
    @Environment(\.managedObjectContext) private var ctx
    @FetchRequest private var rules: FetchedResults<Rule>
    @State private var editing: Rule?
    @State private var message: String?

    init(household: Household) {
        self.household = household
        let r = NSFetchRequest<Rule>(entityName: "Rule")
        r.predicate = NSPredicate(format: "household == %@", household)
        r.sortDescriptors = [NSSortDescriptor(key: "sortOrder", ascending: true)]
        _rules = FetchRequest(fetchRequest: r)
    }

    var body: some View {
        List {
            Section {
                ForEach(rules) { r in
                    Button { editing = r } label: { RuleRow(rule: r) }.foregroundStyle(.primary)
                }
                .onDelete { idx in
                    for i in idx { ctx.delete(rules[i]) }
                    Persistence.shared.save()
                }
                .onMove { from, to in
                    var list = Array(rules)
                    list.move(fromOffsets: from, toOffset: to)
                    for (i, r) in list.enumerated() { r.sortOrder = Int64(i) }
                    Persistence.shared.save()
                }
            } footer: {
                Text("Rules run top to bottom on new transactions. The first rule that sets a category wins. Transactions you categorized by hand are never changed.")
            }
            Section {
                Button("Apply rules to past transactions") {
                    let n = RulesEngine.applyAll(household: household, ctx: ctx)
                    Persistence.shared.save()
                    message = "Updated \(n) transactions."
                }
            }
        }
        .navigationTitle("Rules")
        .toolbar {
            EditButton()
            Button {
                let r = Rule(context: ctx)
                Persistence.shared.assign(r, to: household, in: ctx)
                r.id = UUID()
                r.field = "merchant"
                r.match = "contains"
                r.createdAt = Date()
                r.sortOrder = Int64(rules.count)
                r.household = household
                editing = r
            } label: { Image(systemName: "plus") }
        }
        .sheet(item: $editing, onDismiss: {
            // Drop rules left empty.
            for r in rules where (r.pattern ?? "").isEmpty { ctx.delete(r) }
            Persistence.shared.save()
        }) { r in RuleEditor(rule: r, household: household) }
        .alert("Rules applied", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("OK") { message = nil }
        } message: { Text(message ?? "") }
    }
}

struct RuleRow: View {
    @ObservedObject var rule: Rule
    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(rule.field == "description" ? "Description" : "Merchant") \(rule.match ?? "contains") “\(rule.pattern ?? "")”")
            let actions = [
                rule.category.map { "→ \($0.displayName)" },
                rule.renameTo.flatMap { $0.isEmpty ? nil : "rename to \($0)" },
                rule.hide ? "hide" : nil,
            ].compactMap { $0 }
            Text(actions.joined(separator: ", ")).font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct RuleEditor: View {
    @ObservedObject var rule: Rule
    let household: Household
    @Environment(\.managedObjectContext) private var ctx
    @Environment(\.dismiss) private var dismiss

    private var categories: [BudgetCategory] {
        (household.categories ?? []).sorted { $0.sortOrder < $1.sortOrder }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("If") {
                    Picker("Field", selection: Binding(get: { rule.field ?? "merchant" }, set: { rule.field = $0 })) {
                        Text("Merchant").tag("merchant")
                        Text("Bank description").tag("description")
                    }
                    Picker("Match", selection: Binding(get: { rule.match ?? "contains" }, set: { rule.match = $0 })) {
                        Text("contains").tag("contains")
                        Text("is exactly").tag("equals")
                        Text("starts with").tag("starts")
                    }
                    TextField("Text", text: Binding(get: { rule.pattern ?? "" }, set: { rule.pattern = $0 }))
                        .autocorrectionDisabled()
                    Toggle("Minimum amount", isOn: Binding(get: { rule.hasMin }, set: { rule.hasMin = $0 }))
                    if rule.hasMin {
                        TextField("Min", value: Binding(get: { rule.minAmount }, set: { rule.minAmount = $0 }),
                                  format: .currency(code: "USD")).keyboardType(.decimalPad)
                    }
                    Toggle("Maximum amount", isOn: Binding(get: { rule.hasMax }, set: { rule.hasMax = $0 }))
                    if rule.hasMax {
                        TextField("Max", value: Binding(get: { rule.maxAmount }, set: { rule.maxAmount = $0 }),
                                  format: .currency(code: "USD")).keyboardType(.decimalPad)
                    }
                }
                Section("Then") {
                    Picker("Category", selection: Binding<NSManagedObjectID?>(
                        get: { rule.category?.objectID },
                        set: { id in rule.category = id.flatMap { try? ctx.existingObject(with: $0) as? BudgetCategory } })) {
                        Text("Don't change").tag(NSManagedObjectID?.none)
                        ForEach(categories) { c in Text(c.displayName).tag(Optional(c.objectID)) }
                    }
                    TextField("Rename merchant to", text: Binding(get: { rule.renameTo ?? "" },
                                                                  set: { rule.renameTo = $0.isEmpty ? nil : $0 }))
                    Toggle("Hide transaction", isOn: Binding(get: { rule.hide }, set: { rule.hide = $0 }))
                }
            }
            .navigationTitle("Rule")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        RulesEngine.applyToExisting(rule: rule, household: household, ctx: ctx)
                        Persistence.shared.save()
                        dismiss()
                    }
                    .disabled((rule.pattern ?? "").isEmpty)
                }
            }
        }
    }
}
