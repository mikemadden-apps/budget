import CoreData
import Foundation
import os

/// Pulls accounts, balances and transactions from Plaid and SimpleFIN into
/// the household. Runs on devices that have the keys in iCloud Keychain
/// (yours); Mindy's devices just see the synced results.
@MainActor
final class SyncEngine: ObservableObject {
    static let shared = SyncEngine()

    @Published private(set) var isSyncing = false
    @Published private(set) var lastMessage: String?
    @Published private(set) var lastRun: Date?

    private let log = Logger(subsystem: "budget", category: "sync")
    private let persistence = Persistence.shared

    var canSync: Bool {
        PlaidClient.fromKeychain() != nil || hasSimpleFIN
    }

    private var hasSimpleFIN: Bool {
        guard let h = persistence.currentHousehold(in: persistence.viewContext) else { return false }
        return (h.connections ?? []).contains { c in
            c.provider == "simplefin" && c.id.flatMap { Keychain.get(Keychain.simplefinAccess($0)) } != nil
        }
    }

    /// Syncs when the app comes forward, at most once an hour.
    func syncIfStale() {
        if let lastRun, Date().timeIntervalSince(lastRun) < 3600 { return }
        Task { await syncAll(force: false) }
    }

    private var cleanup: Task<Void, Never>?

    /// Merges duplicates once things settle after an iCloud download, which is
    /// when another device's copies of the same transactions show up.
    func removeDuplicatesSoon() {
        guard !persistence.inMemory, canSync else { return }
        cleanup?.cancel()
        cleanup = Task {
            repeat {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                if Task.isCancelled { return }
            } while isSyncing
            // Holds off a bank sync for the moment this takes.
            isSyncing = true
            defer { isSyncing = false }
            let ctx = persistence.newBackgroundContext()
            await ctx.perform {
                guard let h = Persistence.shared.currentHousehold(in: ctx) else { return }
                Duplicates.remove(household: h, ctx: ctx)
                Self.save(ctx)
            }
        }
    }

    func syncAll(force: Bool) async {
        guard !isSyncing, !persistence.inMemory else { return }
        isSyncing = true
        defer { isSyncing = false; lastRun = Date() }

        let ctx = persistence.newBackgroundContext()
        let connections: [(NSManagedObjectID, String, UUID?, Date?)] = await ctx.perform {
            guard let h = Persistence.shared.currentHousehold(in: ctx) else { return [] }
            return (h.connections ?? []).map { ($0.objectID, $0.provider ?? "", $0.id, $0.lastSync) }
        }
        var problems: [String] = []
        let plaid = PlaidClient.fromKeychain()

        for (objectID, provider, id, lastSync) in connections {
            guard let id else { continue }
            if provider == "plaid", let plaid, let token = Keychain.get(Keychain.plaidToken(id)) {
                if let p = await syncPlaid(objectID, token: token, client: plaid, ctx: ctx) { problems.append(p) }
            } else if provider == "simplefin", let access = Keychain.get(Keychain.simplefinAccess(id)) {
                // SimpleFIN allows about one refresh a day per account; don't hammer it.
                if !force, let lastSync, Date().timeIntervalSince(lastSync) < 6 * 3600 { continue }
                if let p = await syncSimpleFIN(objectID, client: SimpleFINClient(accessURL: access), ctx: ctx) {
                    problems.append(p)
                }
            }
        }

        await ctx.perform {
            if let h = Persistence.shared.currentHousehold(in: ctx) {
                Duplicates.remove(household: h, ctx: ctx)
                MonarchImporter.reconcile(household: h, ctx: ctx)
                ReplacedCards.removeCopies(household: h, ctx: ctx)
                InvestmentAccounts.fixOldImport(household: h)
                AICategorizer.forgetOldGuesses(household: h, ctx: ctx)
                Categorizer.fileCardPayments(household: h, ctx: ctx)
                Self.snapshotBalances(household: h, ctx: ctx)
            }
            Self.save(ctx)
        }
        lastMessage = problems.isEmpty ? nil : problems.joined(separator: "\n")
        if let h = persistence.currentHousehold(in: persistence.viewContext) {
            await HomeValue.refreshIfDue(household: h)
            await AICategorizer.categorizeNew(household: h)
        }
    }

    nonisolated static func save(_ ctx: NSManagedObjectContext) {
        guard ctx.hasChanges else { return }
        do { try ctx.save() } catch {
            Logger(subsystem: "budget", category: "sync").error("Save failed: \(error.localizedDescription)")
            ctx.rollback()
        }
    }

    // MARK: Plaid

    /// Opens Link's result: exchanges the token and starts the first sync.
    func finishPlaidLink(publicToken: String) async throws {
        guard let client = PlaidClient.fromKeychain() else { throw LinkError.noKeys }
        let (accessToken, itemID) = try await client.exchange(publicToken: publicToken)
        if client.isProduction {
            let used = Int(Keychain.get(Keychain.plaidItemsCreated) ?? "0") ?? 0
            Keychain.set(String(used + 1), for: Keychain.plaidItemsCreated)
        }
        let institution = await client.institutionName(accessToken: accessToken) ?? "Bank"
        let ctx = persistence.newBackgroundContext()
        let objectID: NSManagedObjectID? = await ctx.perform {
            guard let h = Persistence.shared.currentHousehold(in: ctx) else { return nil }
            let c = BankConnection(context: ctx)
            Persistence.shared.assign(c, to: h, in: ctx)
            let id = UUID()
            c.id = id
            c.provider = "plaid"
            c.institution = institution
            c.itemID = itemID
            c.status = "ok"
            c.household = h
            Keychain.set(accessToken, for: Keychain.plaidToken(id))
            Self.save(ctx)
            return c.objectID
        }
        guard let objectID else { throw LinkError.noHousehold }
        isSyncing = true
        defer { isSyncing = false }
        if let problem = await syncPlaid(objectID, token: accessToken, client: client, ctx: ctx) {
            lastMessage = problem
        }
        await ctx.perform {
            if let h = Persistence.shared.currentHousehold(in: ctx) {
                MonarchImporter.reconcile(household: h, ctx: ctx)
                Self.snapshotBalances(household: h, ctx: ctx)
            }
            Self.save(ctx)
        }
    }

    enum LinkError: LocalizedError {
        case noKeys, noHousehold
        var errorDescription: String? {
            switch self {
            case .noKeys: return "Add your Plaid client ID and secret in Settings first."
            case .noHousehold: return "Create your household first."
            }
        }
    }

    /// Returns a problem description, or nil on success.
    private func syncPlaid(_ objectID: NSManagedObjectID, token: String, client: PlaidClient,
                           ctx: NSManagedObjectContext) async -> String? {
        let (startCursor, name): (String?, String) = await ctx.perform {
            let c = ctx.object(with: objectID) as? BankConnection
            return (c?.cursor, c?.institution ?? "Bank")
        }

        var added: [PlaidClient.PlaidTxn] = []
        var modified: [PlaidClient.PlaidTxn] = []
        var removed: [String] = []
        var accounts: [PlaidClient.PlaidAccount] = []
        var cursor = startCursor
        var restarts = 0

        do {
            while true {
                do {
                    let page = try await client.syncPage(accessToken: token, cursor: cursor)
                    added += page.added
                    modified += page.modified
                    removed += page.removed.map(\.transactionId)
                    if let a = page.accounts, !a.isEmpty { accounts = a }
                    cursor = page.nextCursor
                    if !page.hasMore { break }
                } catch let e as PlaidClient.PlaidError where e.errorCode == "TRANSACTIONS_SYNC_MUTATION_DURING_PAGINATION" && restarts < 3 {
                    restarts += 1
                    added = []; modified = []; removed = []
                    cursor = startCursor
                }
            }
            if accounts.isEmpty { accounts = try await client.accounts(accessToken: token) }
        } catch {
            let reconnect = (error as? PlaidClient.PlaidError)?.needsReconnect ?? false
            await ctx.perform {
                if let c = ctx.object(with: objectID) as? BankConnection {
                    c.status = reconnect ? "reconnect" : "error"
                    c.lastError = error.localizedDescription
                }
                Self.save(ctx)
            }
            return "\(name): \(error.localizedDescription)"
        }

        let finalCursor = cursor
        await ctx.perform {
            guard let c = ctx.object(with: objectID) as? BankConnection, let h = c.household else { return }
            Self.applyPlaid(connection: c, household: h, accounts: accounts, added: added,
                            modified: modified, removed: removed, ctx: ctx)
            c.cursor = finalCursor
            c.lastSync = Date()
            c.status = "ok"
            c.lastError = nil
            Self.save(ctx)
        }
        return nil
    }

    nonisolated private static func applyPlaid(connection c: BankConnection, household h: Household,
                                               accounts: [PlaidClient.PlaidAccount],
                                               added: [PlaidClient.PlaidTxn], modified: [PlaidClient.PlaidTxn],
                                               removed: [String], ctx: NSManagedObjectContext) {
        var byExternal: [String: Account] = [:]
        for a in c.accounts ?? [] { if let e = a.externalID { byExternal[e] = a } }
        for pa in accounts {
            let a: Account
            if let existing = byExternal[pa.accountId] {
                a = existing
            } else {
                a = Account(context: ctx)
                Persistence.shared.assign(a, to: h, in: ctx)
                a.id = UUID()
                a.externalID = pa.accountId
                a.source = "plaid"
                a.kind = pa.kind.rawValue
                a.includeInBudget = pa.kind == .cash || pa.kind == .credit
                a.includeInNetWorth = true
                a.household = h
                a.connection = c
                byExternal[pa.accountId] = a
            }
            if a.name == nil || a.name?.isEmpty == true { a.name = pa.name }
            a.officialName = pa.officialName
            a.mask = pa.mask
            a.subtype = pa.subtype
            a.institution = c.institution
            if !a.isManualOverride {
                a.balance = pa.signedBalance
                a.balanceDate = Date()
            }
        }

        let categorizer = Categorizer(household: h, ctx: ctx)
        let allIDs = added.map(\.transactionId) + modified.map(\.transactionId) + removed
            + added.compactMap(\.pendingTransactionId)
        var existing: [String: Txn] = [:]
        let removedIDs = Set(removed)
        var toDelete: [Txn] = []
        if !allIDs.isEmpty {
            let req = NSFetchRequest<Txn>(entityName: "Txn")
            req.predicate = NSPredicate(format: "household == %@ AND externalID IN %@", h, allIDs)
            for t in (try? ctx.fetch(req)) ?? [] {
                guard let e = t.externalID else { continue }
                existing[e] = t
                // Every copy, in case another device's duplicate isn't merged yet.
                if removedIDs.contains(e) { toDelete.append(t) }
            }
        }

        func fill(_ t: Txn, _ p: PlaidClient.PlaidTxn) {
            t.date = DayParser.parse(p.authorizedDate ?? p.date) ?? DayParser.parse(p.date) ?? Date()
            t.amount = -p.amount
            t.pending = p.pending
            t.originalDescription = p.originalDescription ?? p.name
            if let pfc = p.personalFinanceCategory {
                t.plaidCategory = [pfc.primary ?? "", pfc.detailed ?? ""].joined(separator: "|")
            }
            t.account = byExternal[p.accountId]
        }

        for p in added + modified {
            if let t = existing[p.transactionId] {
                fill(t, p)
                continue
            }
            let t = Txn(context: ctx)
            Persistence.shared.assign(t, to: h, in: ctx)
            t.id = UUID()
            t.externalID = p.transactionId
            t.source = "plaid"
            t.household = h
            fill(t, p)
            t.merchant = p.merchantName ?? p.name
            t.merchantKey = Categorizer.merchantKey(t.merchant)
            // A posted transaction replacing a pending one keeps your edits.
            if let pid = p.pendingTransactionId, let old = existing[pid] {
                t.notes = old.notes
                t.hidden = old.hidden
                if old.categoryLocked {
                    t.category = old.category
                    t.categoryLocked = true
                    t.merchant = old.merchant
                    t.merchantKey = old.merchantKey
                }
            }
            if !t.categoryLocked { categorizer.categorize(t) }
            existing[p.transactionId] = t
        }

        for t in toDelete { ctx.delete(t) }
    }

    // MARK: SimpleFIN

    func addSimpleFIN(setupToken: String) async throws {
        let access = try await SimpleFINClient.claim(setupToken: setupToken)
        let ctx = persistence.newBackgroundContext()
        let objectID: NSManagedObjectID? = await ctx.perform {
            guard let h = Persistence.shared.currentHousehold(in: ctx) else { return nil }
            let c = BankConnection(context: ctx)
            Persistence.shared.assign(c, to: h, in: ctx)
            let id = UUID()
            c.id = id
            c.provider = "simplefin"
            c.institution = "SimpleFIN"
            c.status = "ok"
            c.household = h
            Keychain.set(access, for: Keychain.simplefinAccess(id))
            Self.save(ctx)
            return c.objectID
        }
        guard let objectID else { throw LinkError.noHousehold }
        isSyncing = true
        defer { isSyncing = false }
        if let problem = await syncSimpleFIN(objectID, client: SimpleFINClient(accessURL: access), ctx: ctx) {
            lastMessage = problem
        }
        await ctx.perform {
            if let h = Persistence.shared.currentHousehold(in: ctx) { Self.snapshotBalances(household: h, ctx: ctx) }
            Self.save(ctx)
        }
    }

    private func syncSimpleFIN(_ objectID: NSManagedObjectID, client: SimpleFINClient,
                               ctx: NSManagedObjectContext) async -> String? {
        let windows: [SimpleFINClient.Window] = await ctx.perform {
            let c = ctx.object(with: objectID) as? BankConnection
            // A hand-entered balance's date says nothing about the connection.
            let dates = (c?.accounts ?? []).filter(\.includeInBudget).map { $0.isManualOverride ? nil : $0.balanceDate }
            return SimpleFINClient.windows(lastSync: c?.lastSync, balanceDates: dates)
        }
        do {
            var sets: [SimpleFINClient.AccountSet] = []
            for w in windows { sets.append(try await client.accounts(since: w.start, until: w.end)) }
            let fetched = sets
            var errors: [String] = []
            for e in fetched.flatMap(\.errors) where !errors.contains(e) { errors.append(e) }
            let problems = errors
            await ctx.perform {
                guard let c = ctx.object(with: objectID) as? BankConnection, let h = c.household else { return }
                for set in fetched { Self.applySimpleFIN(connection: c, household: h, set: set, ctx: ctx) }
                c.lastSync = Date()
                c.status = problems.isEmpty ? "ok" : "error"
                c.lastError = problems.isEmpty ? nil : problems.joined(separator: "\n")
                Self.save(ctx)
            }
            return problems.isEmpty ? nil : "SimpleFIN: " + problems.joined(separator: "; ")
        } catch {
            await ctx.perform {
                if let c = ctx.object(with: objectID) as? BankConnection {
                    c.status = "error"
                    c.lastError = error.localizedDescription
                }
                Self.save(ctx)
            }
            return "SimpleFIN: \(error.localizedDescription)"
        }
    }

    nonisolated private static func applySimpleFIN(connection c: BankConnection, household h: Household,
                                                   set: SimpleFINClient.AccountSet, ctx: NSManagedObjectContext) {
        var byExternal: [String: Account] = [:]
        for a in c.accounts ?? [] { if let e = a.externalID { byExternal[e] = a } }
        let categorizer = Categorizer(household: h, ctx: ctx)

        for sa in set.accounts {
            let a: Account
            if let existing = byExternal[sa.id] {
                a = existing
            } else {
                a = Account(context: ctx)
                Persistence.shared.assign(a, to: h, in: ctx)
                a.id = UUID()
                a.externalID = sa.id
                a.source = "simplefin"
                a.name = sa.name
                a.kind = sa.guessedKind.rawValue
                // Spending accounts come from Plaid; SimpleFIN is for balances
                // unless you turn budgeting on for an account.
                a.includeInBudget = false
                a.includeInNetWorth = true
                a.household = h
                a.connection = c
                if let digits = sa.name.range(of: "\\d{4}(?=\\D*$)", options: .regularExpression) {
                    a.mask = String(sa.name[digits])
                }
            }
            a.institution = sa.org.name ?? sa.org.domain
            if !a.isManualOverride {
                let value = sa.balanceValue
                a.balance = a.accountKind.isLiability ? -abs(value) : value
                a.balanceDate = sa.balanceDate.map { Date(timeIntervalSince1970: $0) } ?? Date()
            }

            guard a.includeInBudget, let txns = sa.transactions, !txns.isEmpty else { continue }
            let ids = txns.map { "sf:" + $0.id }
            let req = NSFetchRequest<Txn>(entityName: "Txn")
            req.predicate = NSPredicate(format: "household == %@ AND externalID IN %@", h, ids)
            var existing: [String: Txn] = [:]
            for t in (try? ctx.fetch(req)) ?? [] {
                // Banks may reuse a transaction ID in a different account.
                guard let e = t.externalID, t.account == nil || t.account == a else { continue }
                existing[e] = t
            }
            for st in txns {
                let ext = "sf:" + st.id
                let t = existing[ext] ?? { () -> Txn in
                    let n = Txn(context: ctx)
                    Persistence.shared.assign(n, to: h, in: ctx)
                    n.id = UUID()
                    n.externalID = ext
                    n.source = "simplefin"
                    n.household = h
                    return n
                }()
                let isNew = existing[ext] == nil
                t.date = Date(timeIntervalSince1970: st.transactedAt ?? st.posted)
                t.amount = Double(st.amount) ?? 0
                t.pending = st.pending ?? false
                t.originalDescription = st.description
                t.account = a
                if isNew {
                    t.merchant = (st.payee?.isEmpty == false ? st.payee : st.description)
                    t.merchantKey = Categorizer.merchantKey(t.merchant)
                    categorizer.categorize(t)
                }
            }
        }
    }

    // MARK: Balances

    /// Records a hand-entered balance as of a given day (e.g. a statement
    /// date). Becomes the current balance unless a newer one is already
    /// recorded, and is kept in the history for the net worth chart.
    nonisolated static func recordBalance(_ value: Double, asOf: Date, for a: Account,
                                          ctx: NSManagedObjectContext) {
        let cal = Calendar.current
        let day = cal.startOfDay(for: asOf)
        if a.balanceDate.map({ cal.startOfDay(for: $0) <= day }) ?? true {
            a.balance = value
            a.balanceDate = asOf
        }
        guard let h = a.household else { return }
        if let snap = (a.snapshots ?? []).first(where: { $0.day == day }) {
            snap.balance = value
        } else {
            let s = BalanceSnapshot(context: ctx)
            Persistence.shared.assign(s, to: h, in: ctx)
            s.id = UUID()
            s.day = day
            s.balance = value
            s.account = a
        }
    }

    /// Records today's balance for each account (for the net worth chart).
    nonisolated static func snapshotBalances(household h: Household, ctx: NSManagedObjectContext) {
        let today = Calendar.current.startOfDay(for: Date())
        for a in h.accounts ?? [] where a.source != "monarch" {
            if let snap = (a.snapshots ?? []).first(where: { $0.day == today }) {
                snap.balance = a.balance
            } else {
                let s = BalanceSnapshot(context: ctx)
                Persistence.shared.assign(s, to: h, in: ctx)
                s.id = UUID()
                s.day = today
                s.balance = a.balance
                s.account = a
            }
        }
    }
}

/// "2026-12-13" → that day in the local time zone.
enum DayParser {
    static func parse(_ s: String?) -> Date? {
        guard let s, s.count >= 10 else { return nil }
        let parts = s.prefix(10).split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return nil }
        return Calendar.current.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
    }
}
