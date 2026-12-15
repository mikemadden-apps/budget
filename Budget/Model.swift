import CoreData
import Foundation

// The data model is built in code (no .xcdatamodeld) so it diffs cleanly.
// CloudKit rules: every attribute optional or defaulted, every relationship
// optional with an inverse, no unique constraints.
//
// Sharing: everything hangs off one Household. Sharing the Household with
// Mindy shares every object reachable from it.

@objc(Household)
final class Household: NSManagedObject, Identifiable {
    @NSManaged var id: UUID?
    @NSManaged var name: String?
    @NSManaged var createdAt: Date?
    @NSManaged var accounts: Set<Account>?
    @NSManaged var categories: Set<BudgetCategory>?
    @NSManaged var transactions: Set<Txn>?
    @NSManaged var rules: Set<Rule>?
    @NSManaged var connections: Set<BankConnection>?
    @NSManaged var recurringMarks: Set<RecurringMark>?
}

@objc(BankConnection)
final class BankConnection: NSManagedObject, Identifiable {
    @NSManaged var id: UUID?
    /// "plaid" or "simplefin"
    @NSManaged var provider: String?
    @NSManaged var institution: String?
    @NSManaged var itemID: String?
    /// Plaid /transactions/sync cursor.
    @NSManaged var cursor: String?
    @NSManaged var lastSync: Date?
    /// "ok", "reconnect", "error"
    @NSManaged var status: String?
    @NSManaged var lastError: String?
    @NSManaged var household: Household?
    @NSManaged var accounts: Set<Account>?
}

@objc(Account)
final class Account: NSManagedObject, Identifiable {
    @NSManaged var id: UUID?
    @NSManaged var externalID: String?
    @NSManaged var name: String?
    @NSManaged var officialName: String?
    @NSManaged var mask: String?
    @NSManaged var institution: String?
    /// cash, credit, investment, loan, property, other
    @NSManaged var kind: String?
    @NSManaged var subtype: String?
    /// plaid, simplefin, manual, monarch
    @NSManaged var source: String?
    /// Signed: assets positive, debts negative.
    @NSManaged var balance: Double
    @NSManaged var balanceDate: Date?
    @NSManaged var includeInBudget: Bool
    @NSManaged var includeInNetWorth: Bool
    @NSManaged var hidden: Bool
    @NSManaged var household: Household?
    @NSManaged var connection: BankConnection?
    @NSManaged var transactions: Set<Txn>?
    @NSManaged var snapshots: Set<BalanceSnapshot>?

    var displayName: String {
        let n = name ?? "Account"
        if let mask, !mask.isEmpty, !n.contains(mask) { return "\(n) ···\(mask)" }
        return n
    }

    var accountKind: AccountKind { AccountKind(rawValue: kind ?? "") ?? .other }

    /// A linked (Plaid/SimpleFIN) account whose balance you've chosen to
    /// enter by hand, e.g. because the connection is broken. It stays
    /// attached to its connection so a sync doesn't create a duplicate, but
    /// syncs leave its balance alone.
    var isManualOverride: Bool { source == "manual" && connection != nil }

    /// Linked balances should refresh daily; hand-entered ones about monthly.
    var staleAfterDays: Int { source == "manual" ? 45 : 7 }

    /// True when the balance hasn't been updated in a while, so a broken
    /// connection can't pass off an old number as current.
    var isStale: Bool {
        guard source != "monarch", let d = balanceDate else { return false }
        return Date().timeIntervalSince(d) > Double(staleAfterDays) * 86_400
    }
}

enum AccountKind: String, CaseIterable, Identifiable {
    case cash, credit, investment, loan, property, other
    var id: String { rawValue }
    var label: String {
        switch self {
        case .cash: return "Cash"
        case .credit: return "Credit cards"
        case .investment: return "Investments"
        case .loan: return "Loans"
        case .property: return "Property"
        case .other: return "Other"
        }
    }
    var isLiability: Bool { self == .credit || self == .loan }
}

@objc(BudgetCategory)
final class BudgetCategory: NSManagedObject, Identifiable {
    @NSManaged var id: UUID?
    @NSManaged var name: String?
    @NSManaged var group: String?
    @NSManaged var emoji: String?
    @NSManaged var sortOrder: Int64
    /// Income categories count as money in; transfer categories are ignored in budgets.
    @NSManaged var isIncome: Bool
    @NSManaged var isTransfer: Bool
    /// Monthly budget. For "annual" style this is the yearly amount / 12.
    @NSManaged var monthlyBudget: Double
    /// "monthly" or "annual" (lumpy spending, budgeted as a yearly total)
    @NSManaged var budgetStyle: String?
    @NSManaged var household: Household?
    @NSManaged var transactions: Set<Txn>?
    @NSManaged var rules: Set<Rule>?

    var displayName: String { [emoji, name].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ") }
    var isAnnual: Bool { budgetStyle == "annual" }
}

@objc(Txn)
final class Txn: NSManagedObject, Identifiable {
    @NSManaged var id: UUID?
    @NSManaged var externalID: String?
    /// plaid, simplefin, monarch, manual
    @NSManaged var source: String?
    @NSManaged var date: Date?
    /// Signed: money out negative, money in positive.
    @NSManaged var amount: Double
    @NSManaged var merchant: String?
    @NSManaged var merchantKey: String?
    @NSManaged var originalDescription: String?
    @NSManaged var notes: String?
    @NSManaged var plaidCategory: String?
    @NSManaged var accountName: String?
    @NSManaged var pending: Bool
    @NSManaged var hidden: Bool
    /// Set once a person (or a Monarch import) picked the category, so rules
    /// and auto-categorizing leave it alone.
    @NSManaged var categoryLocked: Bool
    @NSManaged var household: Household?
    @NSManaged var account: Account?
    @NSManaged var category: BudgetCategory?

    var displayMerchant: String {
        if let m = merchant, !m.isEmpty { return m }
        return originalDescription ?? "Transaction"
    }
}

@objc(Rule)
final class Rule: NSManagedObject, Identifiable {
    @NSManaged var id: UUID?
    @NSManaged var sortOrder: Int64
    /// What the pattern is matched against: "merchant" or "description"
    @NSManaged var field: String?
    /// "contains", "equals" or "starts"
    @NSManaged var match: String?
    @NSManaged var pattern: String?
    @NSManaged var hasMin: Bool
    @NSManaged var minAmount: Double
    @NSManaged var hasMax: Bool
    @NSManaged var maxAmount: Double
    @NSManaged var renameTo: String?
    @NSManaged var hide: Bool
    @NSManaged var createdAt: Date?
    @NSManaged var household: Household?
    @NSManaged var category: BudgetCategory?
}

@objc(BalanceSnapshot)
final class BalanceSnapshot: NSManagedObject, Identifiable {
    @NSManaged var id: UUID?
    /// Start of the day this balance is for.
    @NSManaged var day: Date?
    @NSManaged var balance: Double
    @NSManaged var account: Account?
}

@objc(RecurringMark)
final class RecurringMark: NSManagedObject, Identifiable {
    @NSManaged var id: UUID?
    @NSManaged var key: String?
    /// "dismissed"
    @NSManaged var status: String?
    @NSManaged var household: Household?
}

enum ManagedModel {
    static let shared: NSManagedObjectModel = build()

    private static func entity<T: NSManagedObject>(_ type: T.Type, _ name: String,
                                                   _ attributes: [NSAttributeDescription]) -> NSEntityDescription {
        let e = NSEntityDescription()
        e.name = name
        e.managedObjectClassName = NSStringFromClass(type)
        e.properties = attributes
        return e
    }

    private static func a(_ name: String, _ type: NSAttributeType, _ def: Any? = nil) -> NSAttributeDescription {
        let d = NSAttributeDescription()
        d.name = name
        d.attributeType = type
        d.isOptional = true
        if let def { d.defaultValue = def }
        return d
    }

    private static func uuid() -> NSAttributeDescription { a("id", .UUIDAttributeType) }

    /// Adds a relationship and its inverse.
    private static func link(_ from: NSEntityDescription, _ fromName: String, toMany: Bool, delete: NSDeleteRule,
                             _ to: NSEntityDescription, _ inverseName: String, inverseToMany: Bool,
                             inverseDelete: NSDeleteRule = .nullifyDeleteRule) {
        let r = NSRelationshipDescription()
        r.name = fromName
        r.destinationEntity = to
        r.isOptional = true
        r.minCount = 0
        r.maxCount = toMany ? 0 : 1
        r.deleteRule = delete

        let inv = NSRelationshipDescription()
        inv.name = inverseName
        inv.destinationEntity = from
        inv.isOptional = true
        inv.minCount = 0
        inv.maxCount = inverseToMany ? 0 : 1
        inv.deleteRule = inverseDelete

        r.inverseRelationship = inv
        inv.inverseRelationship = r
        from.properties.append(r)
        to.properties.append(inv)
    }

    private static func build() -> NSManagedObjectModel {
        let household = entity(Household.self, "Household", [
            uuid(), a("name", .stringAttributeType), a("createdAt", .dateAttributeType),
        ])
        let connection = entity(BankConnection.self, "BankConnection", [
            uuid(), a("provider", .stringAttributeType), a("institution", .stringAttributeType),
            a("itemID", .stringAttributeType), a("cursor", .stringAttributeType),
            a("lastSync", .dateAttributeType), a("status", .stringAttributeType),
            a("lastError", .stringAttributeType),
        ])
        let account = entity(Account.self, "Account", [
            uuid(), a("externalID", .stringAttributeType), a("name", .stringAttributeType),
            a("officialName", .stringAttributeType), a("mask", .stringAttributeType),
            a("institution", .stringAttributeType), a("kind", .stringAttributeType),
            a("subtype", .stringAttributeType), a("source", .stringAttributeType),
            a("balance", .doubleAttributeType, 0.0), a("balanceDate", .dateAttributeType),
            a("includeInBudget", .booleanAttributeType, true), a("includeInNetWorth", .booleanAttributeType, true),
            a("hidden", .booleanAttributeType, false),
        ])
        let category = entity(BudgetCategory.self, "BudgetCategory", [
            uuid(), a("name", .stringAttributeType), a("group", .stringAttributeType),
            a("emoji", .stringAttributeType), a("sortOrder", .integer64AttributeType, 0),
            a("isIncome", .booleanAttributeType, false), a("isTransfer", .booleanAttributeType, false),
            a("monthlyBudget", .doubleAttributeType, 0.0), a("budgetStyle", .stringAttributeType),
        ])
        let txn = entity(Txn.self, "Txn", [
            uuid(), a("externalID", .stringAttributeType), a("source", .stringAttributeType),
            a("date", .dateAttributeType), a("amount", .doubleAttributeType, 0.0),
            a("merchant", .stringAttributeType), a("merchantKey", .stringAttributeType),
            a("originalDescription", .stringAttributeType), a("notes", .stringAttributeType),
            a("plaidCategory", .stringAttributeType), a("accountName", .stringAttributeType),
            a("pending", .booleanAttributeType, false), a("hidden", .booleanAttributeType, false),
            a("categoryLocked", .booleanAttributeType, false),
        ])
        let rule = entity(Rule.self, "Rule", [
            uuid(), a("sortOrder", .integer64AttributeType, 0), a("field", .stringAttributeType),
            a("match", .stringAttributeType), a("pattern", .stringAttributeType),
            a("hasMin", .booleanAttributeType, false), a("minAmount", .doubleAttributeType, 0.0),
            a("hasMax", .booleanAttributeType, false), a("maxAmount", .doubleAttributeType, 0.0),
            a("renameTo", .stringAttributeType), a("hide", .booleanAttributeType, false),
            a("createdAt", .dateAttributeType),
        ])
        let snapshot = entity(BalanceSnapshot.self, "BalanceSnapshot", [
            uuid(), a("day", .dateAttributeType), a("balance", .doubleAttributeType, 0.0),
        ])
        let mark = entity(RecurringMark.self, "RecurringMark", [
            uuid(), a("key", .stringAttributeType), a("status", .stringAttributeType),
        ])

        let cascade = NSDeleteRule.cascadeDeleteRule
        let nullify = NSDeleteRule.nullifyDeleteRule
        link(household, "accounts", toMany: true, delete: cascade, account, "household", inverseToMany: false)
        link(household, "categories", toMany: true, delete: cascade, category, "household", inverseToMany: false)
        link(household, "transactions", toMany: true, delete: cascade, txn, "household", inverseToMany: false)
        link(household, "rules", toMany: true, delete: cascade, rule, "household", inverseToMany: false)
        link(household, "connections", toMany: true, delete: cascade, connection, "household", inverseToMany: false)
        link(household, "recurringMarks", toMany: true, delete: cascade, mark, "household", inverseToMany: false)
        link(connection, "accounts", toMany: true, delete: nullify, account, "connection", inverseToMany: false)
        link(account, "transactions", toMany: true, delete: cascade, txn, "account", inverseToMany: false)
        link(account, "snapshots", toMany: true, delete: cascade, snapshot, "account", inverseToMany: false)
        link(category, "transactions", toMany: true, delete: nullify, txn, "category", inverseToMany: false)
        link(category, "rules", toMany: true, delete: nullify, rule, "category", inverseToMany: false)

        let model = NSManagedObjectModel()
        model.entities = [household, connection, account, category, txn, rule, snapshot, mark]
        return model
    }
}
