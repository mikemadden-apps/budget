import CoreData
import Foundation

/// Picks a category for each new transaction, in this order:
/// 1. your rules, 2. what that merchant was categorized as before (including
/// your Monarch history), except card payments the bank labels as such, 3. Plaid's own category, 4. Uncategorized.
struct Categorizer {
    struct Default {
        let name: String
        let group: String
        let emoji: String
        var income = false
        var transfer = false
    }

    /// Monarch-style starting categories.
    static let defaults: [Default] = [
        Default(name: "Paychecks", group: "Income", emoji: "💵", income: true),
        Default(name: "Interest", group: "Income", emoji: "🏦", income: true),
        Default(name: "Other Income", group: "Income", emoji: "💰", income: true),

        Default(name: "Mortgage", group: "Housing", emoji: "🏠"),
        Default(name: "Rent", group: "Housing", emoji: "🏠"),
        Default(name: "Home Improvement", group: "Housing", emoji: "🔨"),

        Default(name: "Gas & Electric", group: "Bills & Utilities", emoji: "⚡️"),
        Default(name: "Water", group: "Bills & Utilities", emoji: "💧"),
        Default(name: "Internet & Cable", group: "Bills & Utilities", emoji: "🌐"),
        Default(name: "Phone", group: "Bills & Utilities", emoji: "📱"),
        Default(name: "Insurance", group: "Bills & Utilities", emoji: "☂️"),

        Default(name: "Groceries", group: "Food & Dining", emoji: "🍏"),
        Default(name: "Restaurants & Bars", group: "Food & Dining", emoji: "🍽️"),
        Default(name: "Coffee Shops", group: "Food & Dining", emoji: "☕️"),

        Default(name: "Auto Payment", group: "Auto & Transport", emoji: "🚗"),
        Default(name: "Public Transit", group: "Auto & Transport", emoji: "🚇"),
        Default(name: "Gas", group: "Auto & Transport", emoji: "⛽️"),
        Default(name: "Charging", group: "Auto & Transport", emoji: "🔌"),
        Default(name: "Auto Maintenance", group: "Auto & Transport", emoji: "🔧"),
        Default(name: "Parking & Tolls", group: "Auto & Transport", emoji: "🅿️"),
        Default(name: "Taxi & Ride Shares", group: "Auto & Transport", emoji: "🚕"),

        Default(name: "Shopping", group: "Shopping", emoji: "🛍️"),
        Default(name: "Clothing", group: "Shopping", emoji: "👕"),
        Default(name: "Electronics", group: "Shopping", emoji: "💻"),

        Default(name: "Medical", group: "Health & Wellness", emoji: "💊"),
        Default(name: "Dentist", group: "Health & Wellness", emoji: "🦷"),
        Default(name: "Fitness", group: "Health & Wellness", emoji: "💪"),

        Default(name: "Child Care", group: "Children", emoji: "🧸"),
        Default(name: "Child Activities", group: "Children", emoji: "⚽️"),
        Default(name: "Education", group: "Children", emoji: "🎓"),

        Default(name: "Travel & Vacation", group: "Travel & Lifestyle", emoji: "✈️"),
        Default(name: "Entertainment & Recreation", group: "Travel & Lifestyle", emoji: "🎟️"),
        Default(name: "Personal", group: "Travel & Lifestyle", emoji: "💇"),
        Default(name: "Pets", group: "Travel & Lifestyle", emoji: "🐶"),
        Default(name: "Subscriptions", group: "Travel & Lifestyle", emoji: "🔁"),

        Default(name: "Gifts", group: "Gifts & Donations", emoji: "🎁"),
        Default(name: "Charity", group: "Gifts & Donations", emoji: "❤️"),

        Default(name: "Taxes", group: "Financial", emoji: "🏛️"),
        Default(name: "Financial Fees", group: "Financial", emoji: "🏦"),
        Default(name: "Financial & Legal Services", group: "Financial", emoji: "⚖️"),
        Default(name: "Loan Repayment", group: "Financial", emoji: "💳"),

        Default(name: "Cash & ATM", group: "Other", emoji: "🏧"),
        Default(name: "Miscellaneous", group: "Other", emoji: "📦"),
        Default(name: "Uncategorized", group: "Other", emoji: "❓"),

        Default(name: "Transfer", group: "Transfers", emoji: "🔄", transfer: true),
        Default(name: "Credit Card Payment", group: "Transfers", emoji: "💳", transfer: true),
        Default(name: "Balance Adjustments", group: "Transfers", emoji: "⚖️", transfer: true),
    ]

    static let groupOrder = ["Income", "Housing", "Bills & Utilities", "Food & Dining", "Auto & Transport",
                             "Shopping", "Health & Wellness", "Children", "Travel & Lifestyle",
                             "Gifts & Donations", "Financial", "Other", "Transfers"]

    /// Group for a category name Monarch uses that isn't in the defaults.
    static func guessGroup(for name: String) -> String {
        let n = name.lowercased()
        if InvestmentAccounts.tradeCategories.contains(n) { return "Transfers" }
        let table: [(String, String)] = [
            ("income", "Income"), ("paycheck", "Income"), ("dividend", "Income"), ("interest", "Income"),
            ("transfer", "Transfers"), ("credit card payment", "Transfers"), ("balance adjust", "Transfers"),
            ("mortgage", "Housing"), ("rent", "Housing"), ("home", "Housing"),
            ("utilit", "Bills & Utilities"), ("electric", "Bills & Utilities"), ("phone", "Bills & Utilities"),
            ("internet", "Bills & Utilities"), ("insurance", "Bills & Utilities"), ("water", "Bills & Utilities"),
            ("grocer", "Food & Dining"), ("restaurant", "Food & Dining"), ("coffee", "Food & Dining"),
            ("food", "Food & Dining"), ("auto", "Auto & Transport"), ("gas", "Auto & Transport"),
            ("parking", "Auto & Transport"), ("transit", "Auto & Transport"), ("taxi", "Auto & Transport"),
            ("shop", "Shopping"), ("cloth", "Shopping"), ("electronic", "Shopping"),
            ("medical", "Health & Wellness"), ("dent", "Health & Wellness"), ("fitness", "Health & Wellness"),
            ("health", "Health & Wellness"), ("child", "Children"), ("education", "Children"),
            ("school", "Children"), ("travel", "Travel & Lifestyle"), ("entertain", "Travel & Lifestyle"),
            ("pet", "Travel & Lifestyle"), ("personal", "Travel & Lifestyle"), ("gift", "Gifts & Donations"),
            ("charit", "Gifts & Donations"), ("donat", "Gifts & Donations"), ("tax", "Financial"),
            ("fee", "Financial"), ("loan", "Financial"), ("legal", "Financial"),
        ]
        return table.first(where: { n.contains($0.0) })?.1 ?? "Other"
    }

    /// Plaid personal_finance_category → default category name.
    static func plaidCategoryName(primary: String?, detailed: String?) -> String? {
        let p = primary ?? ""
        let d = detailed ?? ""
        func has(_ s: String) -> Bool { d.hasSuffix(s) || d.contains(s) }
        switch p {
        case "INCOME":
            if has("WAGES") { return "Paychecks" }
            if has("INTEREST") || has("DIVIDENDS") { return "Interest" }
            return "Other Income"
        case "TRANSFER_IN", "TRANSFER_OUT": return "Transfer"
        case "LOAN_PAYMENTS":
            if has("CREDIT_CARD") { return "Credit Card Payment" }
            if has("MORTGAGE") { return "Mortgage" }
            if has("CAR_PAYMENT") { return "Auto Payment" }
            return "Loan Repayment"
        case "BANK_FEES": return "Financial Fees"
        case "ENTERTAINMENT": return "Entertainment & Recreation"
        case "FOOD_AND_DRINK":
            if has("GROCERIES") { return "Groceries" }
            if has("COFFEE") { return "Coffee Shops" }
            return "Restaurants & Bars"
        case "GENERAL_MERCHANDISE":
            if has("CLOTHING") { return "Clothing" }
            if has("ELECTRONICS") { return "Electronics" }
            if has("PET") { return "Pets" }
            return "Shopping"
        case "HOME_IMPROVEMENT": return "Home Improvement"
        case "MEDICAL":
            if has("DENTAL") { return "Dentist" }
            return "Medical"
        case "PERSONAL_CARE":
            if has("GYMS") { return "Fitness" }
            return "Personal"
        case "GENERAL_SERVICES":
            if has("INSURANCE") { return "Insurance" }
            if has("EDUCATION") { return "Education" }
            if has("CHILDCARE") { return "Child Care" }
            if has("AUTOMOTIVE") { return "Auto Maintenance" }
            if has("ACCOUNTING") || has("CONSULTING_AND_LEGAL") { return "Financial & Legal Services" }
            return "Miscellaneous"
        case "GOVERNMENT_AND_NON_PROFIT":
            if has("DONATIONS") { return "Charity" }
            if has("TAX") { return "Taxes" }
            return "Miscellaneous"
        case "TRANSPORTATION":
            if has("GAS") { return "Gas" }
            if has("PUBLIC_TRANSIT") { return "Public Transit" }
            if has("TAXIS") { return "Taxi & Ride Shares" }
            if has("PARKING") || has("TOLLS") { return "Parking & Tolls" }
            return "Taxi & Ride Shares"
        case "TRAVEL": return "Travel & Vacation"
        case "RENT_AND_UTILITIES":
            if has("RENT") { return "Rent" }
            if has("INTERNET") { return "Internet & Cable" }
            if has("TELEPHONE") { return "Phone" }
            if has("WATER") { return "Water" }
            return "Gas & Electric"
        default: return nil
        }
    }

    /// Lowercased merchant with store numbers, card-processor prefixes and
    /// punctuation stripped, so "SQ *JOE'S COFFEE #123" and "Joe's Coffee" match.
    static func merchantKey(_ raw: String?) -> String {
        guard var s = raw?.lowercased(), !s.isEmpty else { return "" }
        for prefix in ["sq *", "sq*", "tst* ", "tst*", "pp*", "paypal *", "sp * ", "sp *", "dd *", "py *", "in *"] {
            if s.hasPrefix(prefix) { s.removeFirst(prefix.count) }
        }
        s = s.replacingOccurrences(of: "[#*]?\\d{3,}", with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: "[^a-z0-9& ]", with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        let words = s.split(separator: " ").prefix(3)
        return words.joined(separator: " ")
    }

    // MARK: Instance (one per sync / import run)

    let household: Household
    private(set) var byName: [String: BudgetCategory] = [:]
    private var learned: [String: BudgetCategory] = [:]
    /// Claude's answers for merchants (see AICategorizer), keyed by merchant + direction.
    private var aiCache: [String: String] = [:]
    private var rules: [Rule] = []
    /// Merchants with a category you picked in the app.
    private(set) var yours: Set<String> = []

    /// A merchant and how you file it, to show the AI your habits. Your own
    /// picks come first, then the most frequent.
    struct Example {
        let key: String
        let merchant: String
        let category: String
        let count: Int
        let yours: Bool
    }
    private(set) var examples: [Example] = []

    init(household: Household, ctx: NSManagedObjectContext) {
        self.household = household
        let cats = Array(household.categories ?? [])
        for c in cats { if let n = c.name { byName[n.lowercased()] = c } }
        rules = (household.rules ?? []).sorted { $0.sortOrder < $1.sortOrder }

        // Learn merchant → category from transactions a person (or Monarch) categorized.
        let req = NSFetchRequest<Txn>(entityName: "Txn")
        req.predicate = NSPredicate(format: "household == %@ AND categoryLocked == YES AND category != nil AND NOT (hidden == YES AND category.isTransfer == YES)",
                                    household)
        req.sortDescriptors = [NSSortDescriptor(key: "date", ascending: false)]
        req.fetchLimit = 20000
        // Your own picks decide a merchant if there are any; Monarch's only if not.
        var counts: [String: [NSManagedObjectID: (Int, BudgetCategory)]] = [:]
        var names: [String: String] = [:]
        for t in (try? ctx.fetch(req)) ?? [] {
            guard let key = t.merchantKey, !key.isEmpty, let c = t.category else { continue }
            if t.isYours, !yours.contains(key) {
                yours.insert(key)
                counts[key] = nil
            } else if !t.isYours, yours.contains(key) { continue }
            if names[key] == nil, t.amount < 0,
               !AIPolicy.mayBePersonal([t.merchant, t.originalDescription].compactMap { $0 }, bankCategory: t.plaidCategory) {
                names[key] = t.displayMerchant
            }
            var m = counts[key, default: [:]]
            let prev = m[c.objectID]?.0 ?? 0
            m[c.objectID] = (prev + 1, c)
            counts[key] = m
        }
        for (key, m) in counts {
            guard let best = m.values.max(by: { $0.0 < $1.0 }) else { continue }
            learned[key] = best.1
            if let name = names[key], let c = best.1.name, !best.1.isTransfer, !best.1.isIncome, c != "Uncategorized" {
                examples.append(Example(key: key, merchant: name, category: c, count: best.0, yours: yours.contains(key)))
            }
        }
        examples.sort { a, b in
            if a.yours != b.yours { return a.yours }
            return a.count != b.count ? a.count > b.count : a.key < b.key
        }
        aiCache = AICategorizer.cache()
    }

    func category(named name: String) -> BudgetCategory? { byName[name.lowercased()] }

    /// Creates the default categories in a new household.
    static func seedDefaults(in household: Household, ctx: NSManagedObjectContext) {
        for (i, d) in defaults.enumerated() {
            let c = BudgetCategory(context: ctx)
            Persistence.shared.assign(c, to: household, in: ctx)
            c.id = UUID()
            c.name = d.name
            c.group = d.group
            c.emoji = d.emoji
            c.isIncome = d.income
            c.isTransfer = d.transfer
            c.sortOrder = Int64(i)
            c.budgetStyle = "monthly"
            c.household = household
        }
    }

    /// Finds or creates a category by name (used by the Monarch import).
    mutating func ensureCategory(named name: String, ctx: NSManagedObjectContext) -> BudgetCategory {
        if let c = byName[name.lowercased()] { return c }
        let c = BudgetCategory(context: ctx)
        Persistence.shared.assign(c, to: household, in: ctx)
        c.id = UUID()
        c.name = name
        let group = Self.guessGroup(for: name)
        c.group = group
        c.emoji = Self.defaults.first(where: { $0.group == group })?.emoji ?? "📦"
        c.isIncome = group == "Income"
        c.isTransfer = group == "Transfers"
        c.sortOrder = Int64(1000 + byName.count)
        c.budgetStyle = "monthly"
        c.household = household
        byName[name.lowercased()] = c
        return c
    }

    static func ruleMatches(_ rule: Rule, _ t: Txn) -> Bool {
        guard let pattern = rule.pattern?.lowercased(), !pattern.isEmpty else { return false }
        let haystack = ((rule.field == "description" ? t.originalDescription : t.merchant) ?? "").lowercased()
        let hit: Bool
        switch rule.match {
        case "equals": hit = haystack == pattern
        case "starts": hit = haystack.hasPrefix(pattern)
        default: hit = haystack.contains(pattern)
        }
        guard hit else { return false }
        let magnitude = abs(t.amount)
        if rule.hasMin && magnitude < rule.minAmount { return false }
        if rule.hasMax && magnitude > rule.maxAmount { return false }
        return true
    }

    /// Files card payments as transfers, except where a rule sets the category.
    static func fileCardPayments(household h: Household, ctx: NSManagedObjectContext) {
        let rules = (h.rules ?? []).filter { $0.category != nil }
        CardPayments.file(household: h, ctx: ctx) { t in rules.contains { ruleMatches($0, t) } }
    }

    /// Applies rules; returns true if a rule set the category.
    @discardableResult
    func applyRules(to t: Txn) -> Bool {
        var setCategory = false
        for rule in rules where Self.ruleMatches(rule, t) {
            if let name = rule.renameTo, !name.isEmpty {
                t.merchant = name
                t.merchantKey = Self.merchantKey(name)
            }
            if rule.hide { t.hidden = true }
            if let c = rule.category, !t.categoryLocked, !setCategory {
                t.category = c
                setCategory = true
            }
        }
        return setCategory
    }

    /// Categorizes a transaction that nobody has categorized by hand.
    func categorize(_ t: Txn) {
        if t.merchantKey == nil { t.merchantKey = Self.merchantKey(t.merchant ?? t.originalDescription) }
        if applyRules(to: t) || t.categoryLocked { return }
        // A card payment isn't spending, whatever the merchant was filed as before.
        if CardPayments.bankSaysPayment(t), let c = category(named: "Credit Card Payment"), c.isTransfer {
            t.category = c
            return
        }
        if let key = t.merchantKey, let c = learned[key] {
            t.category = c
            return
        }
        let texts = [t.merchant, t.originalDescription].compactMap { $0 }
        if !AIPolicy.isMoneyMovement(texts, bankCategory: t.plaidCategory),
           let key = AICategorizer.groupKey(t), let name = aiCache[key], let c = category(named: name) {
            t.category = c
            return
        }
        let parts = (t.plaidCategory ?? "").split(separator: "|").map(String.init)
        if let name = Self.plaidCategoryName(primary: parts.first, detailed: parts.count > 1 ? parts[1] : nil),
           let c = category(named: name) {
            t.category = c
            return
        }
        if t.category == nil { t.category = category(named: "Uncategorized") }
    }

    /// True when a rule or a category you picked in the app settles this
    /// merchant. Monarch's categories don't count.
    func decidedByYou(_ t: Txn) -> Bool {
        if rules.contains(where: { $0.category != nil && Self.ruleMatches($0, t) }) { return true }
        return t.merchantKey.map(yours.contains) ?? false
    }

    /// True when a rule or your past choices already settle this merchant.
    func decidesWithoutAI(_ t: Txn) -> Bool {
        if rules.contains(where: { $0.category != nil && Self.ruleMatches($0, t) }) { return true }
        if let key = t.merchantKey, learned[key] != nil { return true }
        return false
    }
}
