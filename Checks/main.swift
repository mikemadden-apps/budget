// Runs Duplicates.remove against an in-memory store. Used by "0. Check build":
//   swiftc Budget/Model.swift Budget/Duplicates.swift Checks/main.swift -o check && ./check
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
exit(failures == 0 ? 0 : 1)
