import CoreData
import Foundation

/// Keeps activity inside retirement and brokerage accounts (contributions,
/// rollovers, fund purchases) out of the budget. None of it is spending.
enum InvestmentAccounts {
    /// Monarch's transfer categories for trades.
    static let tradeCategories: Set<String> = ["buy", "sell"]

    static func looksLikeOne(_ name: String) -> Bool {
        name.range(of: #"\b(401\s?\(?k\b|403\s?\(?b\b|ira\b|roth\b|529\b|brokerage\b|retirement\b|rollover\b|utma\b|ugma\b)"#,
                   options: [.regularExpression, .caseInsensitive]) != nil
    }

    /// Takes accounts that only exist in Monarch's history off budget, if
    /// their name or their trades say they're investments. (Linked investment
    /// accounts already start off budget.) Returns how many changed.
    @discardableResult
    static func takeOffBudget(_ accounts: [Account]) -> Int {
        var changed = 0
        for a in accounts where a.source == "monarch" && a.includeInBudget {
            let trades = (a.transactions ?? []).contains { tradeCategories.contains(($0.category?.name ?? "").lowercased()) }
            guard trades || looksLikeOne(a.name ?? "") else { continue }
            a.includeInBudget = false
            changed += 1
        }
        return changed
    }

    /// Earlier imports filed Buy and Sell as spending.
    static func fixTradeCategories(_ h: Household) {
        for c in h.categories ?? [] where tradeCategories.contains((c.name ?? "").lowercased()) && !c.isTransfer {
            c.group = "Transfers"
            c.isTransfer = true
            c.isIncome = false
        }
    }

    /// Fixes what was imported before this existed. Once, so that turning an
    /// account back on sticks.
    static func fixOldImport(household h: Household) {
        let flag = "fixedInvestmentImport"
        guard !UserDefaults.standard.bool(forKey: flag), (h.accounts ?? []).contains(where: { $0.source == "monarch" })
                || (h.categories ?? []).contains(where: { tradeCategories.contains(($0.name ?? "").lowercased()) }) else { return }
        fixTradeCategories(h)
        takeOffBudget(Array(h.accounts ?? []))
        UserDefaults.standard.set(true, forKey: flag)
    }
}
