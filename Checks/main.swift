// Checks for the parts of the app that are easy to get wrong, run by "0. Check build".
// See .github/workflows/check_build.yml for the command.
import CoreData
import Foundation

var failures = 0
func expect(_ ok: Bool, _ what: String) {
    print(ok ? "ok    \(what)" : "FAIL  \(what)")
    if !ok { failures += 1 }
}
func uuid(_ n: Int) -> UUID { UUID(uuidString: String(format: "00000000-0000-0000-0000-%012d", n))! }

/// Builds the same data with objects inserted in either order, as two devices would see it.
func run(reversed: Bool) {
    print(reversed ? "-- device B" : "-- device A")
    let container = NSPersistentContainer(name: "Check", managedObjectModel: ManagedModel.shared)
    let desc = NSPersistentStoreDescription()
    desc.type = NSInMemoryStoreType
    container.persistentStoreDescriptions = [desc]
    container.loadPersistentStores { _, e in if let e { fatalError("\(e)") } }
    let ctx = container.viewContext

    let h = Household(context: ctx)
    let c = BankConnection(context: ctx)
    c.id = uuid(1); c.household = h
    let food = BudgetCategory(context: ctx)
    food.name = "Groceries"; food.household = h

    func account(_ n: Int, _ ext: String) -> Account {
        let a = Account(context: ctx)
        a.id = uuid(n); a.externalID = ext; a.source = "plaid"; a.household = h; a.connection = c
        return a
    }
    @discardableResult
    func txn(_ n: Int, _ ext: String?, _ a: Account, source: String = "plaid", amount: Double = -10) -> Txn {
        let t = Txn(context: ctx)
        t.id = uuid(n); t.externalID = ext; t.source = source; t.amount = amount; t.household = h; t.account = a
        return t
    }

    var build: [() -> Void] = []
    let checking = account(10, "acct1"), checkingCopy = account(11, "acct1"), savings = account(12, "acct2")
    build.append { txn(100, "t1", checking) }
    build.append {
        let t = txn(101, "t1", checkingCopy)
        t.category = food; t.categoryLocked = true; t.notes = "split with Sam"
    }
    build.append { txn(102, "t2", checkingCopy) }                              // only copy, on the extra account
    build.append { txn(103, "sf:1", checking, source: "simplefin") }           // same SimpleFIN ID, different
    build.append { txn(104, "sf:1", savings, source: "simplefin") }            // accounts: not duplicates
    build.append { txn(105, nil, checking) }                                   // no bank ID: never touched
    build.append { txn(106, nil, checking) }
    build.append { let t = txn(107, "t3", checking, amount: -5); t.pending = true }
    build.append { txn(108, "t3", checking, amount: -7) }
    build.append { txn(109, "t3", checkingCopy, amount: -7) }                  // three copies
    for f in reversed ? build.reversed() : build { f() }
    try! ctx.save()

    let removed = Duplicates.remove(household: h, ctx: ctx)
    try! ctx.save()
    ctx.reset()

    let txns = try! ctx.fetch(NSFetchRequest<Txn>(entityName: "Txn"))
    let ids = Set(txns.compactMap(\.id))
    func get(_ n: Int) -> Txn? { txns.first { $0.id == uuid(n) } }
    let accounts = try! ctx.fetch(NSFetchRequest<Account>(entityName: "Account"))

    expect(removed == 4, "removed 1 account and 3 transactions (got \(removed))")
    expect(ids == Set([100, 102, 103, 104, 105, 106, 107].map(uuid)), "kept exactly the right transactions")
    expect(Set(accounts.compactMap(\.id)) == [uuid(10), uuid(12)], "merged the duplicate account")
    expect(get(102)?.account?.id == uuid(10), "transaction on the extra account moved, not deleted")
    expect(get(100)?.category?.name == "Groceries" && get(100)?.categoryLocked == true, "hand-picked category kept")
    expect(get(100)?.notes == "split with Sam", "note kept")
    expect(get(107)?.pending == false && get(107)?.amount == -7, "posted amount replaced the pending one")
    let again = Duplicates.remove(household: get(100)!.household!, ctx: ctx)
    expect(again == 0, "running again removes nothing")
}

run(reversed: false)
run(reversed: true)

print("-- SimpleFIN windows")
do {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    func ago(_ d: Double) -> Date { now.addingTimeInterval(-d * 86_400) }
    func w(_ last: Date?, _ dates: [Date?]) -> [SimpleFINClient.Window] {
        SimpleFINClient.windows(lastSync: last, balanceDates: dates, now: now)
    }
    let all = [SimpleFINClient.Window(start: ago(88), end: ago(44)), .init(start: ago(44), end: nil)]
    expect(w(ago(1), [ago(1), ago(0)]) == [.init(start: ago(8), end: nil)], "healthy: last sync plus a week")
    expect(w(ago(1), []) == [.init(start: ago(8), end: nil)], "no budget accounts: same")
    expect(w(ago(1), [ago(1), ago(21)]) == [.init(start: ago(28), end: nil)], "broken 3 weeks: goes back 4")
    expect(w(ago(1), [ago(60)]) == [.init(start: ago(67), end: ago(23)), .init(start: ago(23), end: nil)],
           "broken 60 days: two requests, no gap between them")
    expect(w(ago(1), [ago(400)]) == all, "never more than 88 days")
    expect(w(ago(1), [nil]) == all, "unknown balance date: all the way back")
    expect(w(nil, []) == all, "first sync: all the way back")
}

print("-- What may go to Claude")
do {
    func personal(_ t: String..., bank: String? = nil) -> Bool { AIPolicy.mayBePersonal(t, bankCategory: bank) }
    expect(personal("John Smith", "PAYPAL *JOHNSMITH 4029357733"), "PayPal to a person")
    expect(personal("PayPal", "PAYPAL INST XFER"), "PayPal transfer")
    expect(personal("PP*JANEDOE"), "PP* short form")
    expect(personal("Zelle payment to Jane"), "Zelle")
    expect(personal("VENMO *Jane-Doe"), "Venmo")
    expect(personal("CHECK 1234"), "check with a number")
    expect(personal("Jane Doe", bank: "TRANSFER_OUT|TRANSFER_OUT_ACCOUNT_TRANSFER"), "bank calls it a transfer")
    expect(!personal("Giant Food", "GIANT 0378 WASHINGTON DC", bank: "FOOD_AND_DRINK|FOOD_AND_DRINK_GROCERIES"), "grocery store is fine")
    expect(!personal("Checkers", "CHECKERS DRIVE IN"), "Checkers isn't a check")
    expect(!personal("Apple", "APPLE.COM/BILL"), "ordinary merchant is fine")
}

print("-- Asking again")
do {
    let now = Date()
    let recent = now.addingTimeInterval(-86_400), old = now.addingTimeInterval(-31 * 86_400)
    expect(AIPolicy.shouldAsk(nil, claudeAvailable: true, now: now), "new merchant: ask")
    expect(!AIPolicy.shouldAsk(.init(at: recent, claude: true), claudeAvailable: true, now: now), "Claude unsure yesterday: don't")
    expect(!AIPolicy.shouldAsk(.init(at: recent, claude: false), claudeAvailable: false, now: now), "phone unsure, no Claude: don't")
    expect(AIPolicy.shouldAsk(.init(at: recent, claude: false), claudeAvailable: true, now: now), "phone unsure, Claude now available: ask")
    expect(AIPolicy.shouldAsk(.init(at: old, claude: true), claudeAvailable: true, now: now), "a month later: ask")
}

print("-- Investment totals")
do {
    func day(_ n: Int) -> Date { Date(timeIntervalSince1970: Double(n) * 86_400) }
    func p(_ n: Int, _ v: Double) -> BalancePoint { BalancePoint(day: day(n), value: v) }
    let a = [p(1, 100), p(3, 110), p(10, 130)], late = [p(5, 1_000), p(10, 1_050)]
    expect(BalanceHistory.total([a]) == a, "one account is unchanged")
    let both = BalanceHistory.total([a, late])
    expect(both == [p(1, 1_100), p(3, 1_110), p(5, 1_110), p(10, 1_180)], "adds up, carrying balances between days")
    expect(BalanceHistory.change(both) == 80, "linking an account later isn't a gain")
    expect(BalanceHistory.total([a], from: day(5)) == [p(5, 110), p(10, 130)], "a range starts at the balance carried into it")
    expect(BalanceHistory.total([a], from: day(3)) == [p(3, 110), p(10, 130)], "a range starting on a recorded day")
    expect(BalanceHistory.total([a], from: day(0)) == a, "a range longer than the history")
    expect(BalanceHistory.total([a.reversed()]) == a, "order doesn't matter")
    expect(BalanceHistory.total([]).isEmpty && BalanceHistory.total([[]]).isEmpty, "no data")
    expect(BalanceHistory.hasLateStart([a, late]), "notices the later account")
    expect(!BalanceHistory.hasLateStart([a, late], from: day(6)), "but not when the range starts after it")
}

print("-- Connection problems")
do {
    let auth = { (n: String) in "Connection to \(n) may need attention. Auth required" }
    let list = ConnectionProblem.parseSimpleFIN([auth("DC College Savings Plan"), auth("DC College Savings Plan") + " ",
                                                 auth("New York's 529 College Savings Plan"), "", auth("Cenlar")].joined(separator: "\n"))
    expect(list.map(\.name) == ["DC College Savings Plan", "New York's 529 College Savings Plan", "Cenlar"], "one entry per institution")
    expect(list.map(\.count) == [2, 1, 1] && list.allSatisfy(\.needsSignIn), "repeats counted, all need sign-in")
    expect(ConnectionProblem.headline(list) == "3 connections need a new sign-in", "headline for several")
    expect(ConnectionProblem.headline([list[2]]) == "Cenlar needs a new sign-in", "headline for one")
    let other = ConnectionProblem.parseSimpleFIN("SimpleFIN error 500: oops")
    expect(other == [.init(name: "SimpleFIN", detail: "SimpleFIN error 500: oops", needsSignIn: false)], "other errors kept whole")
    expect(ConnectionProblem.headline(list + other) == "4 connections need attention", "mixed headline")
}

print("-- Card payments")
do {
    let container = NSPersistentContainer(name: "Pay", managedObjectModel: ManagedModel.shared)
    let desc = NSPersistentStoreDescription()
    desc.type = NSInMemoryStoreType
    container.persistentStoreDescriptions = [desc]
    container.loadPersistentStores { _, e in if let e { fatalError("\(e)") } }
    let ctx = container.viewContext
    let h = Household(context: ctx)
    func cat(_ name: String, transfer: Bool = false) -> BudgetCategory {
        let c = BudgetCategory(context: ctx)
        c.name = name; c.isTransfer = transfer; c.household = h
        return c
    }
    let pay = cat("Credit Card Payment", transfer: true), move = cat("Transfer", transfer: true), shop = cat("Shopping")
    func account(_ kind: AccountKind) -> Account {
        let a = Account(context: ctx)
        a.id = UUID(); a.kind = kind.rawValue; a.household = h
        return a
    }
    let bank = account(.cash), card = account(.credit)
    func txn(_ day: Int, _ amount: Double, _ a: Account, _ merchant: String, _ c: BudgetCategory? = nil,
             locked: Bool = false, plaid: String? = nil) -> Txn {
        let t = Txn(context: ctx)
        t.id = UUID(); t.date = Date(timeIntervalSince1970: 1_790_000_000 + Double(day) * 86_400)
        t.amount = amount; t.account = a; t.merchant = merchant; t.category = c
        t.categoryLocked = locked; t.plaidCategory = plaid; t.household = h
        return t
    }
    let out1 = txn(0, -1200.10, bank, "American Express ACH"), in1 = txn(3, 1200.10, card, "ONLINE PAYMENT - THANK YOU")
    let early = txn(12, -80, bank, "Chase Credit Crd Autopay", shop), earlyIn = txn(10, 80, card, "CHASE", shop)
    let zelle = txn(20, -50, bank, "Zelle payment to Jane", shop), refund = txn(21, 50, card, "Target", shop)
    let late = txn(30, -300, bank, "AMEX"), lateIn = txn(45, 300, card, "Payment")
    let kept = txn(60, -90, bank, "Store card", shop, locked: true), keptIn = txn(61, 90, card, "Payment thank you")
    let ruled = txn(70, -70, bank, "RULED"), ruledIn = txn(70, 70, card, "Payment")
    let labeled = txn(80, -400, bank, "Capital One", shop, plaid: "LOAN_PAYMENTS|" + CardPayments.bankLabel)
    let two = [txn(90, -25, bank, "AMEX"), txn(91, -25, bank, "Lunch", shop)], one = txn(90, 25, card, "Payment")
    try! ctx.save()
    let n = CardPayments.file(household: h, ctx: ctx) { $0.merchant == "RULED" }

    expect(out1.category == pay && in1.category == pay, "matches a payment to the card it reached")
    expect(early.category == pay && earlyIn.category == pay, "even when the card posts first, over a guess")
    expect(zelle.category == shop && refund.category == shop, "a refund for the same amount isn't a payment")
    expect(late.category == nil && lateIn.category == nil, "two weeks apart isn't a match")
    expect(kept.category == shop && keptIn.category == nil, "a category picked by hand is kept, and so is its other side")
    expect(ruled.category == nil && ruledIn.category == nil, "rules win")
    expect(labeled.category == pay, "the bank's own label is enough")
    expect(two[0].category == pay && one.category == pay && two[1].category == shop, "one withdrawal per card payment")
    expect(n == 7, "changed 7 (got \(n))")
    expect(CardPayments.file(household: h, ctx: ctx) { $0.merchant == "RULED" } == 0, "running again changes nothing")

    let rollover = txn(100, -40_000, bank, "Check 1234")
    expect(rollover.countsInTotals, "counts before")
    rollover.markOneOffTransfer()
    expect(rollover.isOneOffTransfer && rollover.category == move && !rollover.countsInTotals, "one-time transfer left out")
    expect(!out1.countsInTotals && zelle.countsInTotals, "day totals skip payments, keep spending")
}

print("-- AI suggestions")
do {
    func k(_ n: String, _ g: String, _ t: Bool = false) -> AIPolicy.Kind { .init(name: n, group: g, isTransfer: t) }
    let transfer = k("Transfer", "Transfers", true), pay = k("Credit Card Payment", "Transfers", true)
    let shopping = k("Shopping", "Shopping"), clothing = k("Clothing", "Shopping")
    func ok(_ new: AIPolicy.Kind, _ old: AIPolicy.Kind?) -> Bool { AIPolicy.worthSuggesting(new, over: old) }
    expect(!ok(k("Internet & Cable", "Bills & Utilities"), transfer), "no transfer to Internet & Cable")
    expect(!ok(shopping, clothing) && ok(clothing, shopping), "no Clothing to Shopping, but the reverse is fine")
    expect(!ok(k("Loan Repayment", "Financial"), pay) && !ok(k("Auto Payment", "Auto & Transport"), pay),
           "no card payment to Loan Repayment or Auto Payment")
    expect(ok(shopping, nil) && ok(shopping, k("Uncategorized", "Other")), "uncategorized can become anything")
    expect(ok(pay, k("Loan Repayment", "Financial")), "a misfiled payment can become a card payment")
    expect(AIPolicy.isMoneyMovement(["Chase", "CHASE CREDIT CRD AUTOPAY"], bankCategory: nil), "card autopay isn't asked about")
    expect(!AIPolicy.isMoneyMovement(["Pepco", "PEPCO AUTOPAY"], bankCategory: "RENT_AND_UTILITIES|X"), "a utility on autopay is")
    expect(!AIPolicy.usable(category: "Gas", confidence: "medium", fromClaude: false)
           && AIPolicy.usable(category: "Gas", confidence: "medium", fromClaude: true)
           && AIPolicy.usable(category: "Gas", confidence: "high", fromClaude: false), "the phone has to be sure")
}
print("-- Whose category")
do {
    let container = NSPersistentContainer(name: "Own", managedObjectModel: ManagedModel.shared)
    let desc = NSPersistentStoreDescription()
    desc.type = NSInMemoryStoreType
    container.persistentStoreDescriptions = [desc]
    container.loadPersistentStores { _, e in if let e { fatalError("\(e)") } }
    let t = Txn(context: container.viewContext)
    t.source = "monarch"; t.categoryLocked = true
    expect(!t.isYours, "Monarch's import isn't yours")
    t.markAsYours()
    expect(t.isYours, "until you change it here")
    let p = Txn(context: container.viewContext)
    p.source = "plaid"; p.plaidCategory = "X|Y"
    expect(!p.isYours, "the bank's isn't")
    p.markAsYours()
    expect(p.isYours && p.plaidCategory == "X|Y", "your pick is, and the bank's label stays")
}

print("-- Investment accounts")
do {
    for n in ["401(K) PLAN FOR ACME AND COMPANIES - **1111 (...1111)", "Rollover IRA Brokerage Account", "Roth IRA",
              "My 401k", "NY 529", "ACME SUPPLEMENTAL RETIREMENT INVESTMENT PLAN"] {
        expect(InvestmentAccounts.looksLikeOne(n), "investment: \(n)")
    }
    for n in ["Miranda's Checking (...4010)", "Spending (...5290)", "Sapphire Preferred", "Mirage Card"] {
        expect(!InvestmentAccounts.looksLikeOne(n), "not one: \(n)")
    }
    let container = NSPersistentContainer(name: "Inv", managedObjectModel: ManagedModel.shared)
    let desc = NSPersistentStoreDescription()
    desc.type = NSInMemoryStoreType
    container.persistentStoreDescriptions = [desc]
    container.loadPersistentStores { _, e in if let e { fatalError("\(e)") } }
    let ctx = container.viewContext
    let h = Household(context: ctx)
    let buy = BudgetCategory(context: ctx)
    buy.name = "Buy"; buy.group = "Other"; buy.household = h
    func account(_ name: String, _ source: String) -> Account {
        let a = Account(context: ctx)
        a.name = name; a.source = source; a.includeInBudget = true; a.household = h
        return a
    }
    let old = account("Old 401k", "monarch"), plan = account("Company Plan", "monarch")
    let checking = account("Old Checking", "monarch"), live = account("Brokerage", "plaid")
    let t = Txn(context: ctx)
    t.category = buy; t.account = plan; t.household = h
    InvestmentAccounts.fixTradeCategories(h)
    expect(buy.isTransfer && buy.group == "Transfers", "Buy is a transfer")
    expect(InvestmentAccounts.takeOffBudget([old, plan, checking, live]) == 2 && !old.includeInBudget && !plan.includeInBudget,
           "imported investment accounts come off budget, by name or by trades")
    expect(checking.includeInBudget && live.includeInBudget, "imported checking and linked accounts are left alone")
}

print("-- Replaced cards")
do {
    let container = NSPersistentContainer(name: "Rep", managedObjectModel: ManagedModel.shared)
    let desc = NSPersistentStoreDescription()
    desc.type = NSInMemoryStoreType
    container.persistentStoreDescriptions = [desc]
    container.loadPersistentStores { _, e in if let e { fatalError("\(e)") } }
    let ctx = container.viewContext
    let h = Household(context: ctx)
    let food = BudgetCategory(context: ctx)
    food.name = "Groceries"; food.household = h
    func account(_ name: String, _ source: String, _ kind: AccountKind) -> Account {
        let a = Account(context: ctx)
        a.id = UUID(); a.name = name; a.source = source; a.kind = kind.rawValue; a.household = h
        return a
    }
    @discardableResult
    func txn(_ a: Account, _ day: Int, _ amount: Double) -> Txn {
        let t = Txn(context: ctx)
        t.id = UUID(); t.date = Date(timeIntervalSince1970: 1_770_000_000 + Double(day) * 86_400)
        t.amount = amount; t.account = a; t.source = a.source; t.household = h
        return t
    }
    let old = account("Old card", "monarch", .other), new = account("New card", "plaid", .credit)
    let spouse = account("Other card", "monarch", .other)
    let before = txn(old, 0, -11.11)                                  // before the new card's history starts
    for d in 10..<50 { txn(old, d, -Double(d) - 0.25); txn(new, d + (d % 5 == 0 ? 1 : 0), -Double(d) - 0.25) }
    let edited = txn(old, 30, -500), editedKeep = txn(new, 30, -500)
    edited.category = food; edited.markAsYours(); edited.notes = "party"
    txn(old, 31, -4.5); txn(old, 31, -4.5); txn(new, 31, -4.5)        // two coffees, one of them on the new card
    let onlyOld = txn(old, 32, -77.77)
    for d in 10..<50 { txn(spouse, d, d % 4 == 0 ? -Double(d) - 0.25 : -Double(d) - 0.6) }
    for d in 50..<60 { txn(new, d, -9) }
    try! ctx.save()
    let n = ReplacedCards.removeCopies(household: h, ctx: ctx)
    try! ctx.save()
    expect(n == 42, "removed the copies (got \(n))")
    expect(new.transactions?.count == 52, "the new card keeps everything")
    expect(old.transactions?.count == 3 && before.account == old && onlyOld.account == old, "purchases only on the old card stay")
    expect(editedKeep.category == food && editedKeep.isYours && editedKeep.notes == "party", "your category and note carry over")
    expect(spouse.transactions?.count == 40, "a different card with some equal amounts is left alone")
    expect(ReplacedCards.removeCopies(household: h, ctx: ctx) == 0, "running again removes nothing")
}
exit(failures == 0 ? 0 : 1)
