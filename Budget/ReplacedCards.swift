import CoreData
import Foundation

/// When a bank replaces a card it often copies the old card's history onto
/// the new one. The numbers differ, so Monarch's history for the old card
/// would count every purchase a second time.
///
/// Finds a Monarch-only account whose purchases nearly all appear on another
/// account too, and deletes its copies. Purchases found only there stay.
enum ReplacedCards {
    private static let daysApart = 3
    /// Two cards that just happen to share some amounts don't get near these.
    private static let minMatches = 20
    private static let minShare = 0.6

    /// Returns how many copies were deleted.
    @discardableResult
    static func removeCopies(household h: Household, ctx: NSManagedObjectContext) -> Int {
        struct Side {
            let account: Account
            let txns: [Txn]
            let first: Date
            let last: Date
        }
        let sides: [Side] = (h.accounts ?? []).compactMap { a in
            guard a.source == "monarch" || a.accountKind == .credit else { return nil }
            let txns = (a.transactions ?? []).filter { $0.date != nil && !$0.isDeleted }.sorted { l, r in
                l.date! != r.date! ? l.date! < r.date! : (l.id?.uuidString ?? "") < (r.id?.uuidString ?? "")
            }
            guard txns.count >= minMatches, let first = txns.first?.date, let last = txns.last?.date else { return nil }
            return Side(account: a, txns: txns, first: first, last: last)
        }
        let slack = Double(daysApart) * 86_400
        var removed = 0
        for old in sides where old.account.source == "monarch" {
            for new in sides where new.account != old.account && new.last > old.last {
                // The two cards can date a purchase a few days apart, so look
                // slightly past where the histories overlap.
                let from = max(old.first, new.first) - slack, to = min(old.last, new.last)
                let mine = old.txns.filter { !$0.isDeleted && $0.date! >= from && $0.date! <= to }
                guard mine.count >= minMatches else { continue }
                var theirs = Dictionary(grouping: new.txns.filter {
                    !$0.isDeleted && $0.date! >= from - slack && $0.date! <= to + slack
                }, by: cents)
                var pairs: [(copy: Txn, keep: Txn)] = []
                // Same-day matches first, so a repeat purchase isn't paired wrongly.
                var left = mine
                for gap in 0...daysApart {
                    left = left.filter { t in
                        guard let list = theirs[cents(t)],
                              let i = list.firstIndex(where: { abs(days($0.date!, t.date!)) == gap }) else { return true }
                        pairs.append((t, list[i]))
                        theirs[cents(t)]?.remove(at: i)
                        return false
                    }
                }
                guard pairs.count >= minMatches, Double(pairs.count) >= Double(mine.count) * minShare else { continue }
                for p in pairs {
                    carryOver(p.copy, to: p.keep)
                    ctx.delete(p.copy)
                }
                removed += pairs.count
                break
            }
        }
        return removed
    }

    /// Keeps what you did to the copy.
    private static func carryOver(_ copy: Txn, to keep: Txn) {
        if copy.isYours && !keep.isYours {
            keep.category = copy.category
            keep.markAsYours()
        } else if !keep.categoryLocked, keep.category == nil || keep.category?.name == "Uncategorized", let c = copy.category {
            keep.category = c
        }
        if (keep.notes ?? "").isEmpty { keep.notes = copy.notes }
        if copy.hidden { keep.hidden = true }
    }

    private static func cents(_ t: Txn) -> Int { Int((t.amount * 100).rounded()) }

    private static func days(_ a: Date, _ b: Date) -> Int {
        let cal = Calendar.current
        return cal.dateComponents([.day], from: cal.startOfDay(for: a), to: cal.startOfDay(for: b)).day ?? 99
    }
}
