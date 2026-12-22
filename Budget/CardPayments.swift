import CoreData
import Foundation

/// Finds credit card payments and files them as transfers. The purchases on
/// the card are the spending; counting the payment too would double it.
///
/// Only touches transactions nobody categorized by hand and no rule covers.
enum CardPayments {
    static let bankLabel = "LOAN_PAYMENTS_CREDIT_CARD_PAYMENT"

    static func bankSaysPayment(_ t: Txn) -> Bool { (t.plaidCategory ?? "").contains(bankLabel) }

    /// Wording on the card's side of a payment. Refunds don't read like this.
    private static let cardWords = ["payment", "autopay", "auto pay", "epay", "e-pay", "pymt", " pmt", "thank you"]
    /// Wording on the bank's side. Stricter, since "Zelle payment to Jane"
    /// could happen to match a refund for the same amount.
    private static let bankWords = ["credit card", "credit crd", "crd epay", "crd autopay", "card pymt", "card payment",
                                    "cardmember"]

    private static func text(_ t: Txn) -> String {
        " " + [t.merchant, t.originalDescription].compactMap { $0 }.joined(separator: " ").lowercased()
    }

    /// Days from the money leaving the bank to the card showing it. Cards
    /// often post first.
    private static let gap = -4...7

    /// Returns how many transactions were changed. `ruleDecides` says whether
    /// one of your rules already sets a transaction's category.
    @discardableResult
    static func file(household h: Household, ctx: NSManagedObjectContext, ruleDecides: (Txn) -> Bool) -> Int {
        let transfers = (h.categories ?? []).filter(\.isTransfer)
        guard let category = transfers.first(where: { $0.name == "Credit Card Payment" })
                ?? transfers.first(where: { $0.name == "Transfer" }) else { return 0 }
        func isTransfer(_ t: Txn) -> Bool { t.category?.isTransfer == true }
        func canChange(_ t: Txn) -> Bool { !t.categoryLocked && !ruleDecides(t) }
        var changed = 0
        func set(_ t: Txn) {
            if !isTransfer(t), canChange(t) { t.category = category; changed += 1 }
        }
        func fetch(_ predicate: String) -> [Txn] {
            let req = NSFetchRequest<Txn>(entityName: "Txn")
            req.predicate = NSCompoundPredicate(andPredicateWithSubpredicates: [
                NSPredicate(format: "household == %@ AND hidden == NO", h), NSPredicate(format: predicate),
            ])
            req.sortDescriptors = [NSSortDescriptor(key: "date", ascending: true)]
            return (try? ctx.fetch(req)) ?? []
        }

        // 1. The bank says so.
        for t in fetch("categoryLocked == NO AND plaidCategory CONTAINS '\(bankLabel)'") { set(t) }

        // 2. The same amount leaves a bank account and reaches a card within days.
        func cents(_ t: Txn) -> Int { Int((abs(t.amount) * 100).rounded()) }
        var outgoing = Dictionary(grouping: fetch("account.kind == 'cash' AND amount <= -1"), by: cents)
        let cal = Calendar.current
        for credit in fetch("account.kind == 'credit' AND amount >= 1") {
            guard let to = credit.date, let list = outgoing[cents(credit)] else { continue }
            let cardText = text(credit)
            let cardSaysPayment = bankSaysPayment(credit) || cardWords.contains { cardText.contains($0) }
            var best: (index: Int, days: Int)?
            for (i, out) in list.enumerated() {
                guard let from = out.date else { continue }
                let days = cal.dateComponents([.day], from: cal.startOfDay(for: from), to: cal.startOfDay(for: to)).day ?? 99
                guard gap.contains(days), abs(days) < abs(best?.days ?? 99) else { continue }
                let outText = text(out)
                guard cardSaysPayment || bankSaysPayment(out) || bankWords.contains(where: { outText.contains($0) }) else { continue }
                best = (i, days)
            }
            guard let best else { continue }
            let out = list[best.index]
            outgoing[cents(credit)]?.remove(at: best.index)
            // If you chose to count one side, changing only the other would
            // throw the totals off, so leave both.
            guard isTransfer(out) || canChange(out), isTransfer(credit) || canChange(credit) else { continue }
            set(out)
            set(credit)
        }
        return changed
    }
}

extension Txn {
    /// Monarch rows have no bank category, so that field marks the ones whose
    /// category you've since picked here. (Avoids an iCloud schema change.)
    static let yoursMark = "YOURS"

    /// You picked this category in the app, as opposed to Monarch's import.
    var isYours: Bool { categoryLocked && (source != "monarch" || plaidCategory == Self.yoursMark) }

    func markAsYours() {
        categoryLocked = true
        if source == "monarch" { plaidCategory = Self.yoursMark }
    }

    /// Marked with "This is a transfer": left out of everything, and not used
    /// to learn how to categorize others like it. (Stored as a hidden
    /// transfer, so the iCloud schema doesn't have to change.)
    var isOneOffTransfer: Bool { hidden && categoryLocked && category?.isTransfer == true }

    func markOneOffTransfer() {
        let transfers = (household?.categories ?? []).filter(\.isTransfer)
        if let c = transfers.first(where: { $0.name == "Transfer" }) ?? transfers.first {
            category = c
            markAsYours()
        }
        hidden = true
    }

    /// Whether it belongs in a day's total: not hidden, not a transfer.
    var countsInTotals: Bool { !hidden && category?.isTransfer != true }
}
