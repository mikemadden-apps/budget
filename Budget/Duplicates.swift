import CoreData
import Foundation

/// Your iPhone and Mac both sync with the banks. If both fetch the same
/// transactions before iCloud has carried one device's copies to the other,
/// each saves its own, and CloudKit has no unique constraints to stop it.
/// This merges those copies.
///
/// Every device must pick the same survivor, or two devices cleaning up at
/// once could delete both copies. So the survivor is simply the lowest `id`,
/// and edits made to the other copies are carried over to it.
enum Duplicates {
    /// Returns how many extra accounts and transactions were removed. Save
    /// `ctx` before calling (unsaved transactions aren't seen) and after.
    @discardableResult
    static func remove(household h: Household, ctx: NSManagedObjectContext) -> Int {
        mergeAccounts(h, ctx: ctx) + mergeTransactions(h, ctx: ctx)
    }

    // MARK: Accounts

    private static func mergeAccounts(_ h: Household, ctx: NSManagedObjectContext) -> Int {
        var groups: [String: [Account]] = [:]
        for a in h.accounts ?? [] {
            guard let connection = a.connection?.id, let ext = a.externalID, !ext.isEmpty else { continue }
            groups["\(connection.uuidString)|\(ext)", default: []].append(a)
        }
        var removed = 0
        for list in groups.values where list.count > 1 {
            let sorted = list.sorted { order($0.id) < order($1.id) }
            let keep = sorted[0]
            for extra in sorted.dropFirst() {
                if extra.isManualOverride && !keep.isManualOverride {
                    keep.source = extra.source
                    keep.balance = extra.balance
                    keep.balanceDate = extra.balanceDate
                }
                if extra.hidden { keep.hidden = true }
                for t in extra.transactions ?? [] { t.account = keep }
                let days = Set((keep.snapshots ?? []).compactMap(\.day))
                for s in extra.snapshots ?? [] {
                    if let d = s.day, !days.contains(d) { s.account = keep }
                }
                // Deleting an account deletes its transactions, so make sure
                // the moves above have taken effect first.
                ctx.processPendingChanges()
                ctx.delete(extra)
                removed += 1
            }
        }
        return removed
    }

    // MARK: Transactions

    private static func mergeTransactions(_ h: Household, ctx: NSManagedObjectContext) -> Int {
        // Look at just the IDs first; there are usually no duplicates at all.
        let idReq = NSFetchRequest<NSDictionary>(entityName: "Txn")
        idReq.resultType = .dictionaryResultType
        idReq.propertiesToFetch = ["externalID"]
        idReq.predicate = NSPredicate(format: "household == %@ AND externalID != nil", h)
        var counts: [String: Int] = [:]
        for row in (try? ctx.fetch(idReq)) ?? [] {
            if let e = row["externalID"] as? String, !e.isEmpty { counts[e, default: 0] += 1 }
        }
        let repeated = counts.filter { $0.value > 1 }.map(\.key)

        var removed = 0
        for start in stride(from: 0, to: repeated.count, by: 500) {
            let ids = Array(repeated[start..<min(start + 500, repeated.count)])
            let req = NSFetchRequest<Txn>(entityName: "Txn")
            req.predicate = NSPredicate(format: "household == %@ AND externalID IN %@", h, ids)
            let groups = Dictionary(grouping: (try? ctx.fetch(req)) ?? [], by: key)
            for list in groups.values where list.count > 1 {
                let sorted = list.sorted { order($0.id) < order($1.id) }
                for extra in sorted.dropFirst() {
                    merge(extra, into: sorted[0])
                    ctx.delete(extra)
                    removed += 1
                }
            }
        }
        return removed
    }

    /// Plaid and Monarch IDs are unique on their own. SimpleFIN's may only be
    /// unique within an account, so those must match on the account too.
    private static func key(_ t: Txn) -> String {
        let ext = t.externalID ?? ""
        return t.source == "simplefin" ? "\(ext)|\(t.account?.externalID ?? "")" : ext
    }

    private static func merge(_ extra: Txn, into keep: Txn) {
        if extra.categoryLocked && !keep.categoryLocked {
            keep.category = extra.category
            keep.categoryLocked = true
            keep.merchant = extra.merchant
            keep.merchantKey = extra.merchantKey
        }
        if (keep.notes ?? "").isEmpty { keep.notes = extra.notes }
        if extra.hidden { keep.hidden = true }
        if keep.account == nil { keep.account = extra.account }
        if keep.pending && !extra.pending {
            keep.pending = false
            keep.amount = extra.amount
            keep.date = extra.date
        }
    }

    private static func order(_ id: UUID?) -> String { id?.uuidString ?? "~" }
}
