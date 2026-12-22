#if DEBUG
import CoreData
import Foundation

/// Fake data for Simulator screenshots (launch with -seedDemo YES).
enum DemoData {
    static func seed() {
        let ctx = Persistence.shared.viewContext
        let h = Household(context: ctx)
        if let store = Persistence.shared.privateStore { ctx.assign(h, to: store) }
        h.id = UUID()
        h.name = "Our budget"
        h.createdAt = Date()
        Categorizer.seedDefaults(in: h, ctx: ctx)
        let cats = Dictionary(uniqueKeysWithValues: (h.categories ?? []).compactMap { c in c.name.map { ($0, c) } })

        func account(_ name: String, _ kind: AccountKind, _ balance: Double, _ inst: String, mask: String?) -> Account {
            let a = Account(context: ctx)
            a.id = UUID()
            a.name = name
            a.kind = kind.rawValue
            a.balance = balance
            a.balanceDate = Date()
            a.institution = inst
            a.mask = mask
            a.source = kind == .property ? "manual" : "plaid"
            a.includeInBudget = kind == .cash || kind == .credit
            a.includeInNetWorth = true
            a.household = h
            return a
        }
        let checking = account("Spending", .cash, 8_420.55, "Ally Bank", mask: "9578")
        let card = account("Sapphire Preferred", .credit, -2_315.40, "Chase", mask: "7178")
        let amex = account("Blue Cash Everyday", .credit, -612.08, "American Express", mask: "1002")
        let vanguard = account("Brokerage", .investment, 412_300, "Vanguard", mask: "2995")
        let retirement = account("401(k)", .investment, 286_500, "Fidelity", mask: "3310")
        let roth = account("Roth IRA", .investment, 94_200, "Vanguard", mask: "6127")
        let college = account("529 Plan", .investment, 61_800, "State 529", mask: "8804")
        let house = account("House", .property, 1_150_000, "", mask: nil)
        let mortgage = account("Mortgage", .loan, -742_118, "Cenlar", mask: "5643")
        for a in [vanguard, retirement, roth, college] { a.source = "simplefin" }
        mortgage.source = "simplefin"

        let bridge = BankConnection(context: ctx)
        bridge.id = UUID()
        bridge.provider = "simplefin"
        bridge.institution = "SimpleFIN"
        bridge.status = "error"
        bridge.lastError = ["State College Savings Plan", "State College Savings Plan", "Cenlar", "Kia Motors Finance"]
            .map { "Connection to \($0) may need attention. Auth required" }.joined(separator: "\n")
        bridge.household = h

        var seed: UInt64 = 42
        func rand() -> Double {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Double(seed >> 11) / Double(1 << 53)
        }
        let cal = Calendar.current
        let start = Analytics.addMonths(-7, to: Analytics.monthStart(Date()))

        func txn(_ day: Date, _ merchant: String, _ amount: Double, _ cat: String, _ acct: Account) {
            guard day <= Date() else { return }
            let t = Txn(context: ctx)
            t.id = UUID()
            t.date = day
            t.amount = amount
            t.merchant = merchant
            t.merchantKey = Categorizer.merchantKey(merchant)
            t.category = cats[cat]
            t.account = acct
            t.source = "plaid"
            t.household = h
        }

        var d = start
        while d <= Date() {
            let dom = cal.component(.day, from: d)
            let month = cal.component(.month, from: d)
            if dom == 1 {
                txn(d, "Cenlar Mortgage", -4_118.22, "Mortgage", checking)
                txn(d, "Pepco", -(120 + rand() * 90), "Gas & Electric", card)
                txn(d, "Chase Credit Card Payment", -2_400, "Credit Card Payment", checking)
            }
            if dom == 15 || dom == 30 { txn(d, "New York Times Payroll", 4_850, "Paychecks", checking) }
            if dom == 5 { txn(d, "Verizon Wireless", -142.17, "Phone", card) }
            if dom == 8 { txn(d, "Netflix", -17.99, "Subscriptions", amex) }
            if dom == 12 { txn(d, "Spotify", -19.99, "Subscriptions", amex) }
            if dom == 18 { txn(d, "DC Water", -(70 + rand() * 30), "Water", checking) }
            if dom == 20 { txn(d, "Kia Finance", -489.00, "Auto Payment", checking) }
            if dom == 3 && month == 3 { txn(d, "Erie Insurance", -1_840.00, "Insurance", checking) }
            if cal.component(.weekday, from: d) == 7 {
                txn(d, "Giant Food", -(140 + rand() * 90), "Groceries", amex)
                txn(d, "Tenleytown Farmers Market", -(25 + rand() * 30), "Groceries", card)
            }
            if rand() < 0.35 {
                let places = ["Le Diplomate", "Comet Ping Pong", "Cava", "Little Sesame", "Call Your Mother", "2 Amys"]
                txn(d, places[Int(rand() * Double(places.count))], -(18 + rand() * 120), "Restaurants & Bars", card)
            }
            if rand() < 0.25 { txn(d, "Compass Coffee", -(5 + rand() * 6), "Coffee Shops", card) }
            if rand() < 0.15 { txn(d, "Amazon", -(15 + rand() * 110), "Shopping", card) }
            if rand() < 0.12 { txn(d, "WMATA", -(10 + rand() * 20), "Public Transit", card) }
            if rand() < 0.06 { txn(d, "Electrify America", -(12 + rand() * 25), "Charging", card) }
            if dom == 10 && (month == 4 || month == 8) {
                txn(d, "United Airlines", -(900 + rand() * 600), "Travel & Vacation", card)
                txn(cal.date(byAdding: .day, value: 2, to: d)!, "Marriott", -(600 + rand() * 500), "Travel & Vacation", card)
            }
            if dom == 22 && month % 3 == 0 { txn(d, "Adas Israel Congregation", -450, "Charity", checking) }
            d = cal.date(byAdding: .day, value: 1, to: d)!
        }

        // Some uncategorized and some this-month items.
        txn(Date().addingTimeInterval(-86400), "SQ *UNKNOWN VENDOR 4821", -42.10, "Uncategorized", card)

        // Balance history for the net worth chart.
        for a in [checking, card, amex, vanguard, retirement, roth, college, house, mortgage] {
            var day = start
            var i = 0.0
            while day <= Date() {
                let s = BalanceSnapshot(context: ctx)
                s.id = UUID()
                s.day = cal.startOfDay(for: day)
                // Investments climb about 8% with some wobble; the mortgage shrinks.
                let p = i / 33
                switch a.accountKind {
                case .investment: s.balance = a.balance * (0.92 + 0.08 * p + sin(i * 0.8) * 0.012 * (1 - p))
                case .loan: s.balance = a.balance - (33 - i) * 650
                default: s.balance = a.balance
                }
                s.account = a
                day = cal.date(byAdding: .day, value: 7, to: day)!
                i += 1
            }
        }

        // Budgets from the suggestions, like tapping Apply.
        for s in Analytics.suggestions(h, ctx: ctx).items {
            s.category.monthlyBudget = s.monthly
            s.category.budgetStyle = s.annual ? "annual" : "monthly"
        }
        cats["Paychecks"]?.monthlyBudget = 9_700
        try? ctx.save()
    }
}
#endif
